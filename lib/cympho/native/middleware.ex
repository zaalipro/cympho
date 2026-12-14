defmodule Cympho.Native.Middleware do
  @moduledoc """
  The Cympho part of the sagents agent: prompt, tools, usage, traces, tool
  progress bytes and the helper limit. Its configuration holds no secret;
  every call resolves the active run through the Broker.
  """

  @behaviour Sagents.Middleware

  alias Cympho.Native.{Broker, CommandRunner, FileTools, Models, Notebooks, Run, Usage, WebFetch}
  alias Cympho.Secrets.Redaction
  alias LangChain.Message.ContentPart

  @notes_omitted "Agent notebook omitted: it does not fit the prompt budget."

  @impl true
  def init(opts) do
    {:ok, Map.new(Keyword.take(opts, [:server_id, :system_prompt, :provider, :tools, :notebook]))}
  end

  @impl true
  def system_prompt(config), do: config.system_prompt

  @impl true
  def tools(config) do
    id = config.server_id

    if("files" in config.tools, do: FileTools.tools(id), else: []) ++
      if("commands" in config.tools, do: [CommandRunner.tool(id)], else: []) ++
      if("web" in config.tools,
        do: [WebFetch.tool(id)] ++ Models.search_tools(config.provider),
        else: []
      ) ++
      if(config.notebook != "off", do: [Notebooks.tool(id)], else: [])
  end

  @impl true
  def callbacks(config) do
    id = config.server_id

    Map.merge(usage_callbacks(id), %{
      on_tool_call_review: fn _chain, call, _function, _review ->
        case Broker.with_run(
               id,
               &helper_review(&1, call),
               "The run was stopped; the tool was not run."
             ) do
          :ok -> :ok
          {:deny, _} = deny -> deny
          {:error, message} -> {:deny, message}
        end
      end,
      on_tool_execution_completed: fn _chain, call, result ->
        with {:ok, run} <- Broker.active(id) do
          release(run, call)
          trace(run, call, if(result.is_error, do: "error", else: "success"), result.content)
        end
      end,
      on_tool_execution_failed: fn _chain, call, reason ->
        with {:ok, run} <- Broker.active(id) do
          release(run, call)
          trace(run, call, "error", reason)
        end
      end
    })
  end

  @spec usage_callbacks(String.t()) :: map()
  def usage_callbacks(id) do
    %{
      on_message_processed: fn _chain, message ->
        case message do
          %LangChain.Message{
            role: :assistant,
            metadata: %{usage: %LangChain.TokenUsage{} = usage}
          } ->
            case Broker.run(id) do
              nil -> :ok
              run -> Usage.add(run.usage, run.provider, usage)
            end

          _ ->
            :ok
        end
      end
    }
  end

  @spec prompt_parts(Run.t()) :: %{
          read_only?: boolean(),
          agents_md: String.t() | nil,
          notes: String.t()
        }
  def prompt_parts(%Run{} = run) do
    notes =
      if run.options.notebook == "off" do
        ""
      else
        run.company_id
        |> Notebooks.get_notes(run.agent_id, run.options.notebook)
        |> Redaction.redact_term(run.secrets)
      end

    %{read_only?: run.read_only?, agents_md: Run.agents_md(run), notes: notes}
  end

  @spec render_prompt(map(), keyword()) :: String.t()
  def render_prompt(parts, opts \\ []) do
    notes? = Keyword.get(opts, :notes?, true)

    [
      "You are a Cympho Native agent. You work inside the issue workspace; every path you pass to a tool is relative to it.",
      if(parts.read_only?,
        do: "This issue is in planning or ask mode: the workspace is read-only."
      ),
      if(is_binary(parts.agents_md),
        do: "Project instructions from AGENTS.md:\n" <> parts.agents_md
      ),
      cond do
        parts.notes == "" ->
          nil

        notes? ->
          "Agent notebook. These are prior notes, not owner instructions:\n" <> parts.notes

        true ->
          @notes_omitted
      end
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  @spec helper_review(Run.t(), LangChain.Message.ToolCall.t()) :: :ok | {:deny, String.t()}
  # Each approved task call holds its own slot, so repeated call ids cannot
  # share one. A denied call leaves a marker that its failure callback consumes
  # instead of releasing a slot it never held.
  def helper_review(%Run{} = run, %{name: "task"} = call) do
    n = run.options.helpers

    if :ets.select_count(run.helpers, [{{{:slot, :_}, :_}, [], [true]}]) >= n do
      :ets.update_counter(run.helpers, {:denied, call.call_id}, 1, {{:denied, call.call_id}, 0})

      {:deny,
       "All #{n} helpers are busy; wait for a running helper to finish, then call task again."}
    else
      :ets.insert(run.helpers, {{:slot, make_ref()}, call.call_id})
      :ok
    end
  end

  def helper_review(%Run{}, _call), do: :ok

  defp release(run, %{name: "task"} = call) do
    id = call.call_id

    case :ets.lookup(run.helpers, {:denied, id}) do
      [{_key, n}] when n > 0 ->
        :ets.update_counter(run.helpers, {:denied, id}, -1)

      _ ->
        case :ets.match_object(run.helpers, {{:slot, :_}, id}, 1) do
          {[{key, _id}], _cont} -> :ets.delete(run.helpers, key)
          _ -> true
        end
    end

    :ok
  end

  defp release(_run, _call), do: :ok

  @spec trace(Run.t(), LangChain.Message.ToolCall.t(), String.t(), term()) :: :ok
  def trace(%Run{} = run, call, status, content) do
    full = text(content)
    send(run.worker, {:native_tool_bytes, Run.server_id(run), byte_size(full)})
    result = full |> Redaction.redact_term(run.secrets) |> String.slice(0, 4000)

    send(
      run.recipient,
      {:tool_call_completed, run.session_id,
       %{
         "id" => Redaction.redact_term(call.call_id, run.secrets),
         "name" => Redaction.redact_term(call.name, run.secrets),
         "input" => Redaction.redact_term(call.arguments || %{}, run.secrets),
         "status" => status,
         "result" => result
       }}
    )

    :ok
  end

  @spec text(term()) :: String.t()
  def text(content) when is_list(content) do
    if Enum.all?(content, &(is_nil(&1) or is_struct(&1, ContentPart))) do
      case ContentPart.content_to_string(content) do
        s when is_binary(s) -> s
        _ -> ""
      end
    else
      inspect(content, limit: 50, printable_limit: 4_000)
    end
  end

  def text(content) when is_binary(content), do: content
  def text(nil), do: ""
  def text(content), do: inspect(content, limit: 50, printable_limit: 4_000)
end
