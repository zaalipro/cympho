defmodule Cympho.Native.WebFetch do
  @moduledoc """
  The `fetch_url` tool: reads a public HTTPS page without SSRF risk. Only
  public addresses, DNS-pinned, no redirects, one deadline (Requirement 9).
  """

  alias Cympho.Native.{Broker, Run}
  alias Cympho.Notifications.WebhookURL
  alias Cympho.Secrets.Redaction
  alias LangChain.Function

  @blocked "Web fetch blocked: only public HTTPS URLs are allowed."
  @redirect "Redirects are not followed; call fetch_url with the destination URL."
  @max_body 1_000_000
  @deadline_ms 15_000
  @max_headers 100
  @max_header_bytes 65_536
  @no_response_in_time "Fetch failed: no response within 15 seconds."

  @spec tool(String.t()) :: Function.t()
  def tool(server_id) do
    Function.new!(%{
      name: "fetch_url",
      description: "Fetch a public HTTPS page and return its text. Redirects are not followed.",
      parameters_schema: %{
        "type" => "object",
        "properties" => %{
          "url" => %{"type" => "string"},
          "max_chars" => %{"type" => "integer", "default" => 20_000, "maximum" => 100_000}
        },
        "required" => ["url"]
      },
      async: true,
      function: fn args, _context ->
        Broker.with_run(server_id, fn run ->
          Run.result(run, fetch(args["url"], args["max_chars"], secrets: run.secrets))
        end)
      end
    })
  end

  @spec fetch(String.t(), integer() | nil, keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def fetch(url, max_chars, opts \\ [])

  def fetch(url, _max_chars, _opts) when not is_binary(url),
    do: {:error, "url must be a string."}

  def fetch(_url, max_chars, _opts)
      when not is_nil(max_chars) and (not is_integer(max_chars) or max_chars < 1),
      do: {:error, "max_chars must be a positive integer."}

  def fetch(url, max_chars, opts) do
    max_chars = min(max_chars || 20_000, 100_000)
    secrets = Keyword.get(opts, :secrets, [])
    deadline_ms = Keyword.get(opts, :deadline_ms, @deadline_ms)
    caller = self()

    requester =
      Keyword.get(opts, :requester, &pinned_get(&1, &2, fn -> Process.alive?(caller) end))

    deadline_at = System.monotonic_time(:millisecond) + deadline_ms

    # The task outlives a killed caller, so it checks the caller before requesting.
    task =
      Task.Supervisor.async_nolink(Cympho.TaskSupervisor, fn ->
        with {:ok, target} <- WebhookURL.resolve(url, Keyword.take(opts, [:resolver])),
             true <- Process.alive?(caller) || {:error, :caller_gone} do
          {:requested, requester.(target, deadline_at)}
        end
      end)

    wait_ms = max(deadline_at - System.monotonic_time(:millisecond), 0)

    case Task.yield(task, wait_ms) || Task.shutdown(task, :brutal_kill) do
      nil -> {:error, @no_response_in_time}
      {:ok, {:requested, response}} -> respond(response, max_chars, secrets)
      {:ok, {:error, _reason}} -> {:error, @blocked}
      {:exit, _reason} -> {:error, "Fetch failed: no response from the server."}
    end
  end

  defp respond({:error, :headers_too_large}, _max_chars, _secrets),
    do: {:error, "Fetch failed: response headers too large."}

  # Deadline expiry, whether seen by the receive loop or by the transport.
  defp respond({:error, :timeout}, _max_chars, _secrets), do: {:error, @no_response_in_time}

  defp respond({:error, %Mint.TransportError{reason: :timeout}}, _max_chars, _secrets),
    do: {:error, @no_response_in_time}

  defp respond({:error, _reason}, _max_chars, _secrets),
    do: {:error, "Fetch failed: no response from the server."}

  defp respond({:ok, status, _headers, _body, _cut?}, _max_chars, _secrets)
       when status in 300..399,
       do: {:error, @redirect}

  defp respond({:ok, status, _headers, _body, _cut?}, _max_chars, _secrets)
       when status not in 200..299,
       do: {:error, "Fetch failed: HTTP #{status}."}

  defp respond({:ok, _status, headers, body, cut?}, max_chars, secrets) do
    body =
      if cut?,
        do: binary_part(body, 0, max(byte_size(body) - max(1, Run.max_secret_bytes(secrets)), 0)),
        else: body

    text = String.replace_invalid(body)

    text =
      case List.keyfind(headers, "content-type", 0) do
        {_, type} ->
          if String.contains?(String.downcase(type), "html"), do: html_to_text(text), else: text

        nil ->
          text
      end

    text = Redaction.redact_term(text, secrets)

    if String.length(text) > max_chars,
      do: {:ok, String.slice(text, 0, max_chars) <> "\n[truncated at #{max_chars} characters]"},
      else: {:ok, text}
  end

  @spec html_to_text(String.t()) :: String.t()
  def html_to_text(html) do
    html
    |> String.replace(~r/<(script|style)\b[^>]*>.*?<\/\1>/is, "")
    |> String.replace(~r/<br\s*\/?>|<\/(p|div|li|h[1-6]|tr)>/i, "\n")
    |> String.replace(~r/<[^>]+>/, " ")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&nbsp;", " ")
    |> String.replace("&amp;", "&")
    |> String.replace(~r/[ \t]+/, " ")
    |> String.replace(~r/\n\s*\n+/, "\n\n")
    |> String.trim()
  end

  @spec pinned_get(WebhookURL.Target.t(), integer(), (-> boolean())) ::
          {:ok, non_neg_integer(), [{String.t(), String.t()}], binary(), boolean()}
          | {:error, term()}
  def pinned_get(%WebhookURL.Target{} = target, deadline_at, alive? \\ fn -> true end) do
    uri = target.uri
    family = if tuple_size(target.address) == 8, do: [inet6: true, inet4: false], else: []

    connect_opts = [
      hostname: uri.host,
      mode: :passive,
      protocols: [:http1],
      max_header_list_size: @max_header_bytes,
      transport_opts: [timeout: remaining(deadline_at)] ++ family
    ]

    headers = [
      {"host", host_header(uri)},
      {"user-agent", "Cympho-Native-Agent/1.0"},
      {"accept", "text/html, text/plain, application/json;q=0.9, */*;q=0.5"}
    ]

    case Mint.HTTP.connect(:https, target.address, uri.port, connect_opts) do
      # The caller can be cancelled during the TLS handshake; send nothing then.
      {:ok, conn} ->
        if alive?.() do
          {response, conn} =
            case Mint.HTTP.request(conn, "GET", request_path(uri), headers, nil) do
              {:ok, conn, ref} ->
                acc = %{status: nil, headers: [], count: 0, bytes: 0, body: ""}
                recv_loop(conn, ref, acc, deadline_at)

              {:error, conn, reason} ->
                {{:error, reason}, conn}
            end

          _ = Mint.HTTP.close(conn)
          response
        else
          _ = Mint.HTTP.close(conn)
          {:error, :caller_gone}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp remaining(deadline_at), do: max(deadline_at - System.monotonic_time(:millisecond), 0)

  defp recv_loop(conn, ref, acc, deadline_at) do
    case remaining(deadline_at) do
      0 ->
        {{:error, :timeout}, conn}

      timeout ->
        case Mint.HTTP.recv(conn, 0, timeout) do
          {:ok, conn, responses} ->
            case consume(responses, ref, acc) do
              {:cont, acc} -> recv_loop(conn, ref, acc, deadline_at)
              {:done, result} -> {result, conn}
            end

          {:error, conn, %Mint.HTTPError{reason: {:max_header_list_size_exceeded, _, _}}, _} ->
            {{:error, :headers_too_large}, conn}

          {:error, conn, reason, _responses} ->
            {{:error, reason}, conn}
        end
    end
  end

  defp consume(responses, ref, acc) do
    Enum.reduce_while(responses, {:cont, acc}, fn
      {:status, ^ref, status}, {:cont, acc} when status in 100..199 ->
        {:cont, {:cont, acc}}

      {:status, ^ref, status}, {:cont, acc} ->
        {:cont, {:cont, %{acc | status: status}}}

      {:headers, ^ref, headers}, {:cont, acc} ->
        count = acc.count + length(headers)
        bytes = acc.bytes + header_bytes(headers)

        if count > @max_headers or bytes > @max_header_bytes,
          do: {:halt, {:done, {:error, :headers_too_large}}},
          else:
            {:cont, {:cont, %{acc | headers: acc.headers ++ headers, count: count, bytes: bytes}}}

      {:data, ^ref, data}, {:cont, acc} ->
        body = acc.body <> data

        if byte_size(body) >= @max_body,
          do: {:halt, {:done, finish(acc, binary_part(body, 0, @max_body), true)}},
          else: {:cont, {:cont, %{acc | body: body}}}

      {:done, ^ref}, {:cont, acc} ->
        {:halt, {:done, finish(acc, acc.body, false)}}

      {:error, ^ref, reason}, _acc ->
        {:halt, {:done, {:error, reason}}}

      _response, result ->
        {:cont, result}
    end)
  end

  defp finish(%{status: nil}, _body, _cut?), do: {:error, :invalid_response}
  defp finish(acc, body, cut?), do: {:ok, acc.status, acc.headers, body, cut?}

  defp header_bytes(headers) do
    Enum.reduce(headers, 0, fn {name, value}, total ->
      total + IO.iodata_length(name) + IO.iodata_length(value) + 4
    end)
  end

  defp request_path(%URI{path: path, query: query}) when query in [nil, ""], do: path || "/"
  defp request_path(%URI{path: path, query: query}), do: "#{path || "/"}?#{query}"

  defp host_header(%URI{host: host, port: 443}), do: bracket_ipv6(host)
  defp host_header(%URI{host: host, port: port}), do: "#{bracket_ipv6(host)}:#{port}"

  defp bracket_ipv6(host) do
    if String.contains?(host, ":"), do: "[#{host}]", else: host
  end
end
