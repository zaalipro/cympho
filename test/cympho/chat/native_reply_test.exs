defmodule Cympho.Chat.NativeReplyTest do
  # The Native one-shot chat reply (R-B29, R-B77, R-B82, R-B83). Provider HTTP
  # is answered by a Req.Test stub passed through :native_req_options.
  use Cympho.DataCase, async: false

  alias Cympho.{AdapterSessions, Companies, RuntimeProfiles, Secrets}
  alias Cympho.Chat.NativeReply

  @moduletag :capture_log

  @stub Cympho.NativeChatReplyStub
  @key "sk-ant-CHAT-REPLY-0123456789"
  @prompt %{system: "You are CEO. Answer only from the records.", user: "How is LLM-7 going?"}

  setup do
    n = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{name: "Native Chat #{n}", slug: "native-chat-#{n}"})

    previous = Application.fetch_env(:cympho, :native_req_options)
    Application.put_env(:cympho, :native_req_options, plug: {Req.Test, @stub})
    Req.Test.set_req_test_to_shared()

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:cympho, :native_req_options, value)
        :error -> Application.delete_env(:cympho, :native_req_options)
      end
    end)

    %{
      company: company,
      owner: %{company_id: company.id, agent_id: Ecto.UUID.generate()},
      config: RuntimeProfiles.get("native-claude-sonnet").config
    }
  end

  test "anthropic one-shot returns text and usage in the adapter protocol", ctx do
    put_key(ctx.company, "ANTHROPIC_API_KEY", @key)

    stub!(fn _body ->
      anthropic(
        [%{"type" => "text", "text" => "LLM-7 is in review."}],
        %{
          "input_tokens" => 100,
          "output_tokens" => 20,
          "cache_creation_input_tokens" => 10,
          "cache_read_input_tokens" => 50
        }
      )
    end)

    sid = NativeReply.run(ctx.owner, ctx.config, @prompt, self())

    assert_receive {:session_started, ^sid}

    assert_receive {:turn_completed, ^sid,
                    %{
                      "result" => "LLM-7 is in review.",
                      "usage" => %{
                        "input_tokens" => 100,
                        "output_tokens" => 20,
                        "cache_creation_input_tokens" => 10,
                        "cache_read_input_tokens" => 50
                      }
                    }},
                   5_000

    assert_receive {:stub_call, body, api_key}
    assert api_key == @key
    assert body["model"] == "claude-sonnet-5-5"
    assert inspect(body["system"]) =~ @prompt.system
    assert [%{"role" => "user"} = user] = body["messages"]
    assert inspect(user["content"]) =~ @prompt.user

    assert :ok = AdapterSessions.wait_for_exit(sid, 1_000)
    assert AdapterSessions.owner(sid) == {:error, :not_found}
  end

  test "no tools are sent", ctx do
    put_key(ctx.company, "ANTHROPIC_API_KEY", @key)
    stub!(fn _body -> anthropic([%{"type" => "text", "text" => "ok"}], usage()) end)

    sid = NativeReply.run(ctx.owner, ctx.config, @prompt, self())

    assert_receive {:turn_completed, ^sid, _result}, 5_000
    assert_receive {:stub_call, body, _api_key}
    refute Map.has_key?(body, "tools")
    refute_received {:stub_call, _, _}
  end

  test "a provider error ends the turn with an error", ctx do
    put_key(ctx.company, "ANTHROPIC_API_KEY", @key)

    stub!(fn _body ->
      {400,
       %{
         "type" => "error",
         "error" => %{"type" => "invalid_request_error", "message" => "bad request #{@key}"}
       }}
    end)

    sid = NativeReply.run(ctx.owner, ctx.config, @prompt, self())

    assert_receive {:turn_ended_with_error, ^sid, :native_error}, 5_000
    refute_received {:turn_completed, ^sid, _}
    assert_receive {:stub_call, _body, _api_key}
    refute_received {:stub_call, _, _}
  end

  test "a missing company key ends the turn before any request", ctx do
    stub!(fn _body -> anthropic([%{"type" => "text", "text" => "ok"}], usage()) end)

    sid = NativeReply.run(ctx.owner, Map.put(ctx.config, "api_key", @key), @prompt, self())

    assert_receive {:session_started, ^sid}
    assert_receive {:turn_ended_with_error, ^sid, {:native_key_missing, msg}}, 5_000
    assert msg =~ "ANTHROPIC_API_KEY"
    refute_received {:stub_call, _, _}
  end

  test "a reply echoing the key is redacted", ctx do
    # The company key reaches NativeReply only from the Secrets store; the
    # config credential is a different value, so each source is checked.
    put_key(ctx.company, "ANTHROPIC_API_KEY", @key)
    cfg_secret = "cfg-secret-0123456789"

    stub!(fn _body ->
      anthropic(
        [%{"type" => "text", "text" => "My key is #{@key}, config #{cfg_secret}."}],
        usage()
      )
    end)

    sid = NativeReply.run(ctx.owner, Map.put(ctx.config, "api_key", cfg_secret), @prompt, self())

    assert_receive {:turn_completed, ^sid, %{"result" => text}}, 5_000
    assert text == "My key is [REDACTED], config [REDACTED]."
    assert_receive {:stub_call, _body, @key}
  end

  test "a prompt of the wrong shape fails in the caller before any worker starts", ctx do
    put_key(ctx.company, "ANTHROPIC_API_KEY", @key)

    assert_raise FunctionClauseError, fn ->
      NativeReply.run(ctx.owner, ctx.config, %{"system" => "s", "user" => "u"}, self())
    end

    refute_received {:session_started, _}
  end

  test "google thinking tokens count as output", ctx do
    put_key(ctx.company, "GOOGLE_API_KEY", "google-chat-key-0123456789")

    stub!(fn _body ->
      google("On track.", %{
        "promptTokenCount" => 10,
        "candidatesTokenCount" => 5,
        "thoughtsTokenCount" => 40,
        "cachedContentTokenCount" => 4,
        "totalTokenCount" => 55
      })
    end)

    sid = NativeReply.run(ctx.owner, google_config(), @prompt, self())

    assert_receive {:turn_completed, ^sid,
                    %{
                      "result" => "On track.",
                      "usage" => %{
                        "input_tokens" => 6,
                        "output_tokens" => 45,
                        "cache_creation_input_tokens" => 0,
                        "cache_read_input_tokens" => 4
                      }
                    }},
                   5_000
  end

  test "a reply with no usage reports zero tokens", ctx do
    put_key(ctx.company, "GOOGLE_API_KEY", "google-chat-key-0123456789")
    stub!(fn _body -> google("On track.", nil) end)

    sid = NativeReply.run(ctx.owner, google_config(), @prompt, self())

    assert_receive {:turn_completed, ^sid, %{"result" => "On track.", "usage" => usage}}, 5_000

    assert usage == %{
             "input_tokens" => 0,
             "output_tokens" => 0,
             "cache_creation_input_tokens" => 0,
             "cache_read_input_tokens" => 0
           }
  end

  test "a blocked request is cancelled with no reply and the worker exits", ctx do
    put_key(ctx.company, "ANTHROPIC_API_KEY", @key)
    test = self()

    stub!(fn _body ->
      send(test, {:stub_proc, self()})

      receive do
        :release -> anthropic([%{"type" => "text", "text" => "late"}], usage())
      end
    end)

    sid = NativeReply.run(ctx.owner, ctx.config, @prompt, self())
    assert_receive {:stub_proc, request}, 5_000

    assert :ok = AdapterSessions.cancel_and_wait(sid, :chat_timeout, 10_000)

    assert_receive {:turn_ended_with_error, ^sid, {:cancelled, :chat_timeout}}
    refute_received {:turn_completed, ^sid, _}
    refute Process.alive?(request)
    assert AdapterSessions.owner(sid) == {:error, :not_found}
  end

  test "a reply answered before the cancel is handled keeps its usage", ctx do
    put_key(ctx.company, "ANTHROPIC_API_KEY", @key)
    test = self()

    stub!(fn _body ->
      send(test, {:stub_proc, self()})

      receive do
        :release -> anthropic([%{"type" => "text", "text" => "billed"}], usage())
      end
    end)

    sid = NativeReply.run(ctx.owner, ctx.config, @prompt, self())
    assert_receive {:stub_proc, request}, 5_000
    {:ok, worker} = AdapterSessions.owner(sid)

    # The worker sees the cancel first and the finished request right behind it.
    :erlang.suspend_process(worker)

    try do
      assert :ok = AdapterSessions.cancel(sid, :chat_timeout)
      ref = Process.monitor(request)
      send(request, :release)
      assert_receive {:DOWN, ^ref, :process, ^request, _}, 5_000
    after
      :erlang.resume_process(worker)
    end

    assert_receive {:turn_ended_with_error, ^sid, {:cancelled, :chat_timeout},
                    %{"usage" => %{"input_tokens" => 7, "output_tokens" => 3}} = billed},
                   5_000

    assert Map.keys(billed) == ["usage"]
    refute_received {:turn_completed, ^sid, _}
  end

  # --- helpers ---

  defp put_key(company, key, value) do
    {:ok, _secret} =
      Secrets.create_secret(%{company_id: company.id, scope: "company", key: key, value: value})
  end

  defp google_config, do: %{"provider" => "google", "model" => "gemini-3-pro-preview"}

  # `responder` gets the decoded request body and returns `{status, body}`.
  # Each request is announced to the test as `{:stub_call, body, api_key}`.
  defp stub!(responder) do
    test = self()

    Req.Test.stub(@stub, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 100_000_000)
      body = Jason.decode!(raw)

      send(
        test,
        {:stub_call, body, conn |> Plug.Conn.get_req_header("x-api-key") |> List.first()}
      )

      {status, resp} = responder.(body)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(resp))
    end)
  end

  defp usage, do: %{"input_tokens" => 7, "output_tokens" => 3}

  defp anthropic(content, usage) do
    {200,
     %{
       "id" => "msg_#{System.unique_integer([:positive])}",
       "type" => "message",
       "role" => "assistant",
       "model" => "claude-sonnet-5-5",
       "content" => content,
       "stop_reason" => "end_turn",
       "usage" => usage
     }}
  end

  defp google(text, usage) do
    body = %{
      "candidates" => [
        %{
          "content" => %{"role" => "model", "parts" => [%{"text" => text}]},
          "finishReason" => "STOP",
          "index" => 0
        }
      ]
    }

    {200, if(usage, do: Map.put(body, "usageMetadata", usage), else: body)}
  end
end
