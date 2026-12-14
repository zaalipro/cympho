defmodule Cympho.Native.ProviderWireTest do
  # Offline wire test (Task 1b): every request goes to a Req.Test plug passed
  # through the model's req_opts/req_config; nothing reaches the network.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  require Logger

  alias LangChain.Chains.LLMChain
  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.ChatModels.ChatGoogleAI
  alias LangChain.ChatModels.ChatOpenAICompatible
  alias LangChain.ChatModels.ChatOpenAIResponses
  alias LangChain.Function
  alias LangChain.LangChainError
  alias LangChain.Message
  alias LangChain.NativeTool
  alias LangChain.TokenUsage

  @moduletag :capture_log

  @providers ["anthropic", "openai", "openai_compatible", "google"]
  @retry_statuses [408, 429, 500, 502, 503, 504, 529]
  @retry_transport [:timeout, :econnrefused, :closed]
  @google_key "test-google-key-0123456789"

  # --- model builders (the attrs of the Design for Cympho.Native.Models.build/3) ---

  defp build(provider, opts) do
    retries = Keyword.get(opts, :retries, 0)
    thinking = Keyword.get(opts, :thinking, "medium")
    rec = Keyword.fetch!(opts, :rec)
    stub = Keyword.fetch!(opts, :stub)
    req = retry_opts(retries, rec, stub)

    case provider do
      "anthropic" ->
        model = Keyword.get(opts, :model, "claude-opus-5-5")

        ChatAnthropic.new!(
          Map.merge(
            %{
              model: model,
              api_key: "test-anthropic-key",
              max_tokens: 32_000,
              receive_timeout: 600_000,
              stream: false,
              retry_count: 0,
              cache_control: %{"type" => "ephemeral"},
              req_opts: req
            },
            anthropic_thinking(model, thinking)
          )
        )

      "openai" ->
        ChatOpenAIResponses.new!(
          Map.merge(
            %{
              model: "gpt-5.4-mini",
              api_key: "test-openai-key",
              max_output_tokens: 32_000,
              receive_timeout: 600_000,
              stream: false,
              retry_count: 0,
              include: ["reasoning.encrypted_content"],
              prompt_cache_key: "native:c:a:i",
              req_config: Map.new(req)
            },
            openai_reasoning(thinking)
          )
        )

      "openai_compatible" ->
        ChatOpenAICompatible.new!(%{
          endpoint: "https://compat.invalid/v1/chat/completions",
          model: "compat-model",
          api_key: "test-compat-key",
          receive_timeout: 600_000,
          stream: false,
          retry_count: 0,
          req_config: Map.new(req)
        })

      "google" ->
        ChatGoogleAI.new!(%{
          model: "gemini-3.5-flash-lite",
          api_key: @google_key,
          receive_timeout: 600_000,
          stream: false,
          req_config: Map.new(req)
        })
    end
  end

  defp anthropic_thinking(_model, level) when level in ["low", "medium", "high"],
    do: %{thinking: %{"type" => "adaptive"}, output_config: %{"effort" => level}}

  defp anthropic_thinking("claude-opus-5-5", "off"),
    do: %{thinking: %{"type" => "adaptive"}, output_config: %{"effort" => "low"}}

  defp anthropic_thinking("claude-sonnet-5-5", "off"),
    do: %{thinking: %{"type" => "between_tools"}, output_config: %{"effort" => "low"}}

  defp anthropic_thinking(_model, "off"), do: %{thinking: %{"type" => "disabled"}}

  defp openai_reasoning("off"), do: %{}

  defp openai_reasoning("low"), do: %{reasoning: %{effort: :low}}
  defp openai_reasoning("medium"), do: %{reasoning: %{effort: :medium}}
  defp openai_reasoning("high"), do: %{reasoning: %{effort: :high}}

  # retry_opts/2 of the Design, recording into an Agent instead of the Broker
  # and with a zero delay so no test sleeps.
  defp retry_opts(n, rec, stub) do
    [
      retry: fn _req, resp -> retry?(rec, resp) end,
      retry_delay: fn _n -> 0 end,
      max_retries: n,
      retry_log_level: false,
      redirect: false,
      plug: {Req.Test, stub}
    ]
  end

  defp retry?(rec, %Req.Response{status: s}) do
    Agent.update(rec, &Map.put(&1, :last, {:status, s}))
    s in @retry_statuses
  end

  defp retry?(rec, %Req.TransportError{reason: r}) do
    Agent.update(rec, &Map.put(&1, :last, {:transport, r}))
    r in @retry_transport
  end

  defp retry?(_rec, _other), do: false

  # --- stubs ---

  defp setup_stub(responder) do
    {:ok, rec} = Agent.start_link(fn -> %{last: nil, requests: []} end)
    stub = {__MODULE__, make_ref()}

    Req.Test.stub(stub, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      request = %{
        body: Jason.decode!(body),
        query: conn.query_string,
        headers: conn.req_headers
      }

      Agent.update(rec, &Map.update!(&1, :requests, fn rs -> rs ++ [request] end))
      responder.(conn)
    end)

    {rec, stub}
  end

  defp json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  defp requests(rec), do: Agent.get(rec, & &1.requests)
  defp last_response(rec), do: Agent.get(rec, & &1.last)

  defp call(provider, model, tools \\ []) do
    messages = [Message.new_user!("hi")]

    case provider do
      "anthropic" -> ChatAnthropic.call(model, messages, tools)
      "openai" -> ChatOpenAIResponses.call(model, messages, tools)
      "openai_compatible" -> ChatOpenAICompatible.call(model, messages, tools)
      "google" -> ChatGoogleAI.call(model, messages, tools)
    end
  end

  # --- provider responses ---

  defp ok_body("anthropic") do
    %{
      "id" => "msg_1",
      "type" => "message",
      "role" => "assistant",
      "model" => "claude-opus-5-5",
      "content" => [%{"type" => "text", "text" => "ok"}],
      "stop_reason" => "end_turn",
      "usage" => %{
        "input_tokens" => 10,
        "output_tokens" => 5,
        "cache_creation_input_tokens" => 3,
        "cache_read_input_tokens" => 2
      }
    }
  end

  defp ok_body("openai") do
    %{
      "id" => "resp_1",
      "object" => "response",
      "status" => "completed",
      "model" => "gpt-5.4-mini",
      "output" => [
        %{
          "type" => "message",
          "id" => "msg_1",
          "status" => "completed",
          "role" => "assistant",
          "content" => [%{"type" => "output_text", "text" => "ok", "annotations" => []}]
        }
      ],
      "usage" => %{
        "input_tokens" => 10,
        "input_tokens_details" => %{"cached_tokens" => 4},
        "output_tokens" => 5,
        "output_tokens_details" => %{"reasoning_tokens" => 0},
        "total_tokens" => 15
      }
    }
  end

  defp ok_body("openai_compatible") do
    %{
      "id" => "chatcmpl-1",
      "object" => "chat.completion",
      "model" => "compat-model",
      "choices" => [
        %{
          "index" => 0,
          "message" => %{"role" => "assistant", "content" => "ok"},
          "finish_reason" => "stop"
        }
      ],
      "usage" => %{
        "prompt_tokens" => 10,
        "completion_tokens" => 5,
        "total_tokens" => 15,
        "prompt_tokens_details" => %{"cached_tokens" => 4}
      }
    }
  end

  defp ok_body("google") do
    %{
      "candidates" => [
        %{
          "content" => %{"role" => "model", "parts" => [%{"text" => "ok"}]},
          "finishReason" => "STOP",
          "index" => 0
        }
      ],
      "usageMetadata" => %{
        "promptTokenCount" => 10,
        "candidatesTokenCount" => 5,
        "totalTokenCount" => 15,
        "cachedContentTokenCount" => 4
      }
    }
  end

  @context_message "prompt is too long: 250000 tokens > 200000 maximum"

  # Provider-shaped error bodies for each status (and :context, a 400 whose
  # message is a context-length phrase of 6.3).
  defp error_body("anthropic", status) do
    {type, message} =
      case status do
        400 -> {"invalid_request_error", "bad request"}
        401 -> {"authentication_error", "invalid x-api-key"}
        403 -> {"permission_error", "not allowed"}
        429 -> {"rate_limit_error", "rate limited"}
        500 -> {"api_error", "internal error"}
        529 -> {"overloaded_error", "Overloaded"}
        :context -> {"invalid_request_error", @context_message}
      end

    %{"type" => "error", "error" => %{"type" => type, "message" => message}}
  end

  defp error_body(provider, status) when provider in ["openai", "openai_compatible"] do
    {type, code, message} =
      case status do
        400 -> {"invalid_request_error", nil, "bad request"}
        401 -> {"invalid_request_error", "invalid_api_key", "Incorrect API key provided"}
        403 -> {"invalid_request_error", "unsupported_country_region_territory", "forbidden"}
        429 -> {"requests", "rate_limit_exceeded", "Rate limit reached"}
        500 -> {"server_error", nil, "The server had an error"}
        529 -> {"server_error", nil, "overloaded"}
        :context -> {"invalid_request_error", "context_length_exceeded", @context_message}
      end

    %{"error" => %{"message" => message, "type" => type, "param" => nil, "code" => code}}
  end

  defp error_body("google", status) do
    {code, gstatus, message} =
      case status do
        400 -> {400, "INVALID_ARGUMENT", "bad request"}
        401 -> {401, "UNAUTHENTICATED", "Request had invalid authentication credentials."}
        403 -> {403, "PERMISSION_DENIED", "Permission denied"}
        429 -> {429, "RESOURCE_EXHAUSTED", "Resource has been exhausted"}
        500 -> {500, "INTERNAL", "Internal error"}
        529 -> {529, "UNAVAILABLE", "The model is overloaded"}
        :context -> {400, "INVALID_ARGUMENT", @context_message}
      end

    %{"error" => %{"code" => code, "message" => message, "status" => gstatus}}
  end

  # --- rules (a)-(g) of 6.2 / 6.3, the outcome Failures.classify/2 will give ---

  @context_phrases [
    "prompt is too long",
    "context_length_exceeded",
    "maximum context length",
    "exceeds the maximum number of tokens",
    "too many tokens"
  ]

  defp outcome(%LangChainError{type: type, message: message}, last) do
    text = String.downcase(message || "")

    cond do
      Enum.any?(@context_phrases, &String.contains?(text, &1)) ->
        :context_too_large

      type in ["authentication_error", "permission_error", "unauthenticated", "permission_denied"] ->
        :http_401

      type == "insufficient_quota" ->
        :quota_exceeded

      type in [
        "rate_limit_exceeded",
        "rate_limit_error",
        "rate_limited",
        "too_many_requests",
        "resource_exhausted"
      ] ->
        :rate_limited

      type in [
        "overloaded",
        "overloaded_error",
        "api_error",
        "server_error",
        "timeout",
        "internal",
        "unavailable",
        "deadline_exceeded"
      ] ->
        :provider_unavailable

      type in [nil, "unhandled_error", "unexpected_response", "retries_exceeded", "unknown_error"] ->
        by_response(last)

      true ->
        :unexpected
    end
  end

  defp outcome(_other, _last), do: :unexpected

  defp by_response({:status, 429}), do: :rate_limited

  defp by_response({:status, s}) when s in [408, 500, 502, 503, 504, 529],
    do: :provider_unavailable

  defp by_response({:transport, r}) when r in @retry_transport, do: :provider_unavailable
  defp by_response({:status, s}) when s in [401, 403], do: :http_401
  defp by_response(_last), do: :unexpected

  # The expected table of 6.2 (outcome after Failures.classify/2).
  @expected_outcome %{
    400 => :unexpected,
    401 => :http_401,
    403 => :http_401,
    429 => :rate_limited,
    500 => :provider_unavailable,
    529 => :provider_unavailable,
    :context => :context_too_large
  }

  # The LangChain error type each model returns (langchain 0.17.0 source).
  @expected_type %{
    "anthropic" => %{
      400 => "invalid_request_error",
      401 => "authentication_error",
      403 => "permission_error",
      429 => "rate_limit_exceeded",
      500 => "api_error",
      529 => "overloaded",
      :context => "invalid_request_error"
    },
    "openai" => %{
      400 => nil,
      401 => nil,
      403 => nil,
      429 => nil,
      500 => nil,
      529 => nil,
      :context => nil
    },
    "openai_compatible" => %{
      400 => nil,
      401 => nil,
      403 => nil,
      429 => "rate_limit_exceeded",
      500 => nil,
      529 => "overloaded",
      :context => nil
    },
    "google" => %{
      400 => "invalid_argument",
      401 => "unauthenticated",
      403 => "permission_denied",
      429 => "resource_exhausted",
      500 => "internal",
      529 => "unavailable",
      :context => "invalid_argument"
    }
  }

  # --- request bodies ---

  describe "request bodies" do
    test "anthropic thinking rows of 6.4, cache_control and the temperature default" do
      rows = [
        {"claude-opus-5-5", "medium", %{"type" => "adaptive"}, %{"effort" => "medium"}},
        {"claude-opus-5-5", "low", %{"type" => "adaptive"}, %{"effort" => "low"}},
        {"claude-opus-5-5", "high", %{"type" => "adaptive"}, %{"effort" => "high"}},
        {"claude-opus-5-5", "off", %{"type" => "adaptive"}, %{"effort" => "low"}},
        {"claude-sonnet-5-5", "off", %{"type" => "between_tools"}, %{"effort" => "low"}},
        {"claude-haiku-5-5", "off", %{"type" => "disabled"}, nil}
      ]

      for {model_name, thinking, expected_thinking, expected_output_config} <- rows do
        {rec, stub} = setup_stub(&json(&1, 200, ok_body("anthropic")))
        model = build("anthropic", model: model_name, thinking: thinking, rec: rec, stub: stub)

        assert {:ok, _} = call("anthropic", model)
        assert [%{body: body}] = requests(rec)
        assert body["thinking"] == expected_thinking

        if expected_output_config do
          assert body["output_config"] == expected_output_config
        else
          refute Map.has_key?(body, "output_config")
        end

        assert body["cache_control"] == %{"type" => "ephemeral"}
        assert body["temperature"] == 1.0
        refute Map.has_key?(body, "top_p")
        refute Map.has_key?(body, "top_k")
        assert body["max_tokens"] == 32_000
      end
    end

    test "openai reasoning rows of 6.4 and include" do
      for thinking <- ["off", "low", "medium", "high"] do
        {rec, stub} = setup_stub(&json(&1, 200, ok_body("openai")))
        model = build("openai", thinking: thinking, rec: rec, stub: stub)

        assert {:ok, _} = call("openai", model)
        assert [%{body: body}] = requests(rec)
        assert body["include"] == ["reasoning.encrypted_content"]

        if thinking == "off" do
          refute Map.has_key?(body, "reasoning")
        else
          assert body["reasoning"]["effort"] == thinking
        end
      end
    end

    test "openai_compatible and google send no thinking settings" do
      for provider <- ["openai_compatible", "google"] do
        {rec, stub} = setup_stub(&json(&1, 200, ok_body(provider)))
        model = build(provider, rec: rec, stub: stub)

        assert {:ok, _} = call(provider, model)
        assert [%{body: body}] = requests(rec)

        for key <- ["thinking", "reasoning", "output_config", "thinkingConfig"] do
          refute Map.has_key?(body, key)
        end

        refute Map.has_key?(body["generationConfig"] || %{}, "thinkingConfig")
      end
    end
  end

  # --- retries ---

  describe "request counts" do
    for provider <- @providers, retries <- [0, 1, 5] do
      @provider provider
      @retries retries

      test "#{provider} retries #{retries}: retryable statuses and transport errors make n + 1 requests" do
        for status <- @retry_statuses do
          {rec, stub} = setup_stub(&json(&1, status, error_body(@provider, 500)))
          model = build(@provider, retries: @retries, rec: rec, stub: stub)

          assert {:error, _} = call(@provider, model)

          assert length(requests(rec)) == @retries + 1,
                 "status #{status}: #{length(requests(rec))} requests"

          assert last_response(rec) == {:status, status}
        end

        for reason <- @retry_transport do
          {rec, stub} = setup_stub(&Req.Test.transport_error(&1, reason))
          model = build(@provider, retries: @retries, rec: rec, stub: stub)

          assert {:error, _} = call(@provider, model)

          assert length(requests(rec)) == @retries + 1,
                 "transport #{reason}: #{length(requests(rec))} requests"

          assert last_response(rec) == {:transport, reason}
        end
      end

      test "#{provider} retries #{retries}: 400, 401, 403, 404 and 302 make one request" do
        for status <- [400, 401, 403, 404] do
          body = error_body(@provider, if(status == 404, do: 400, else: status))
          {rec, stub} = setup_stub(&json(&1, status, body))
          model = build(@provider, retries: @retries, rec: rec, stub: stub)

          assert {:error, _} = call(@provider, model)
          assert length(requests(rec)) == 1, "status #{status}"
          assert last_response(rec) == {:status, status}
        end

        {rec, stub} =
          setup_stub(fn conn ->
            conn
            |> Plug.Conn.put_resp_header("location", "https://elsewhere.invalid/")
            |> Plug.Conn.send_resp(302, "")
          end)

        model = build(@provider, retries: @retries, rec: rec, stub: stub)
        assert {:error, _} = call(@provider, model)
        assert length(requests(rec)) == 1
        assert last_response(rec) == {:status, 302}
      end
    end
  end

  describe "last response" do
    for provider <- @providers do
      @provider provider

      test "#{provider} retries 1: the last response is the latest attempt" do
        for {first, second, expected} <- [{429, 200, :ok}, {503, 401, :error}] do
          n = :counters.new(1, [])

          {rec, stub} =
            setup_stub(fn conn ->
              :counters.add(n, 1, 1)
              status = if :counters.get(n, 1) == 1, do: first, else: second
              body = if status == 200, do: ok_body(@provider), else: error_body(@provider, 500)
              json(conn, status, body)
            end)

          model = build(@provider, retries: 1, rec: rec, stub: stub)

          assert elem(call(@provider, model), 0) == expected
          assert length(requests(rec)) == 2
          assert last_response(rec) == {:status, second}
        end
      end
    end
  end

  # --- returned errors and the 6.2 table ---

  describe "returned errors" do
    for provider <- @providers do
      @provider provider

      test "#{provider}: error types classify per the table of 6.2" do
        mismatches =
          for {status, expected} <- @expected_outcome,
              http = if(status == :context, do: 400, else: status),
              {rec, stub} = setup_stub(&json(&1, http, error_body(@provider, status))),
              result = call(@provider, build(@provider, rec: rec, stub: stub)),
              mismatch = table_mismatch(@provider, status, expected, result, last_response(rec)),
              do: mismatch

        assert mismatches == []
      end

      test "#{provider}: transport failures after retries classify as provider_unavailable" do
        mismatches =
          for reason <- @retry_transport,
              {rec, stub} = setup_stub(&Req.Test.transport_error(&1, reason)),
              result = run_chain(build(@provider, retries: 1, rec: rec, stub: stub)),
              {:error, _chain, error} = result,
              outcome(error, last_response(rec)) != :provider_unavailable,
              do: {reason, error}

        assert mismatches == []
      end
    end
  end

  defp run_chain(model, callbacks \\ %{}) do
    LLMChain.new!(%{llm: model})
    |> LLMChain.add_callback(callbacks)
    |> LLMChain.add_message(Message.new_user!("hi"))
    |> LLMChain.run()
  end

  defp table_mismatch(provider, status, expected, {:error, %LangChainError{} = error}, last) do
    type_ok = error.type == @expected_type |> Map.fetch!(provider) |> Map.fetch!(status)

    got = outcome(error, last)

    if type_ok and got == expected,
      do: nil,
      else: {status, [type: error.type, message: error.message, outcome: got, expected: expected]}
  end

  defp table_mismatch(_provider, status, expected, result, _last),
    do: {status, [returned: result, expected: expected]}

  # --- usage ---

  describe "usage" do
    test "raw keys of 5.2 arrive in TokenUsage.raw" do
      for provider <- @providers do
        {rec, stub} = setup_stub(&json(&1, 200, ok_body(provider)))
        model = build(provider, rec: rec, stub: stub)

        assert {:ok, result} = call(provider, model)
        [%Message{metadata: %{usage: %TokenUsage{} = usage}} | _] = List.wrap(result)

        case provider do
          "anthropic" ->
            assert usage.input == 10
            assert usage.raw["cache_creation_input_tokens"] == 3
            assert usage.raw["cache_read_input_tokens"] == 2

          "openai" ->
            assert usage.input == 10
            assert get_in(usage.raw, ["input_tokens_details", "cached_tokens"]) == 4

          "openai_compatible" ->
            assert usage.input == 10
            assert get_in(usage.raw, ["prompt_tokens_details", "cached_tokens"]) == 4

          "google" ->
            assert usage.input == 10
            assert usage.raw["cachedContentTokenCount"] == 4
        end

        assert usage.output == 5
      end
    end

    test "the chain's on_message_processed carries usage exactly once per response" do
      test_pid = self()

      callbacks = %{
        on_message_processed: fn _chain, message ->
          with %Message{role: :assistant, metadata: %{usage: %TokenUsage{} = usage}} <- message,
               do: send(test_pid, {:usage, usage})
        end
      }

      for provider <- @providers do
        {rec, stub} = setup_stub(&json(&1, 200, ok_body(provider)))
        model = build(provider, rec: rec, stub: stub)

        assert {:ok, _chain} = run_chain(model, callbacks)

        assert_received {:usage, %TokenUsage{}}, provider
        refute_received {:usage, _}, "#{provider} fired usage twice"
      end
    end
  end

  # --- Google key ---

  describe "google api key" do
    setup do
      :ok = Cympho.Native.LogFilter.install()
    end

    test "the key travels as a ?key= query parameter, not a header" do
      {rec, stub} = setup_stub(&json(&1, 200, ok_body("google")))
      model = build("google", rec: rec, stub: stub)

      assert {:ok, _} = call("google", model)
      assert [%{query: query, headers: headers}] = requests(rec)
      assert URI.decode_query(query)["key"] == @google_key
      refute List.keymember?(headers, "x-goog-api-key", 0)
      refute Enum.any?(headers, fn {_name, value} -> String.contains?(value, @google_key) end)
    end

    test "no captured log line contains the key" do
      {rec, stub} = setup_stub(&Req.Test.transport_error(&1, :econnrefused))
      model = build("google", rec: rec, stub: stub)

      log =
        capture_log(fn ->
          call("google", model)
          Logger.warning("provider request failed: " <> ChatGoogleAI.build_url(model))
        end)

      refute log =~ @google_key
    end
  end

  # --- log filter ---

  describe "native log filter" do
    setup do
      :ok = Cympho.Native.LogFilter.install()
      secret = "native-log-secret-" <> Integer.to_string(System.unique_integer([:positive]))

      run = %Cympho.Native.Run{
        company_id: Ecto.UUID.generate(),
        agent_id: Ecto.UUID.generate(),
        issue_id: Ecto.UUID.generate(),
        secrets: [secret],
        usage: Cympho.Native.Usage.new()
      }

      {:ok, owner} = Cympho.Native.Broker.open(run, self())
      on_exit(fn -> Cympho.Native.Broker.close(Cympho.Native.Run.server_id(run), owner) end)
      %{secret: secret}
    end

    test "string, format and report events never show an open run's secret", %{secret: secret} do
      log =
        capture_log(fn ->
          for _ <- 1..3 do
            Logger.error("k=" <> secret)
            :logger.error(~c"~s", [secret])
            Logger.error(%{key: secret})
          end
        end)

      refute log =~ secret
      assert log =~ "[REDACTED]"

      assert Enum.any?(:logger.get_primary_config().filters, fn {id, _} ->
               id == :cympho_native_redaction
             end)
    end
  end

  # --- search tools ---

  describe "search tools" do
    setup do
      function =
        Function.new!(%{
          name: "lookup",
          description: "Look something up",
          function: fn _args, _context -> {:ok, "x"} end
        })

      %{function: function}
    end

    test "openai accepts web_search_preview next to a function tool", %{function: function} do
      {rec, stub} = setup_stub(&json(&1, 200, ok_body("openai")))
      model = build("openai", rec: rec, stub: stub)
      search = NativeTool.new!(%{name: "web_search_preview", configuration: %{}})

      assert {:ok, _} = call("openai", model, [function, search])
      assert [%{body: %{"tools" => tools}}] = requests(rec)
      assert Enum.any?(tools, &(&1["type"] == "web_search_preview"))
      assert Enum.any?(tools, &(&1["name"] == "lookup"))
    end

    test "google accepts google_search next to a function tool", %{function: function} do
      {rec, stub} = setup_stub(&json(&1, 200, ok_body("google")))
      model = build("google", rec: rec, stub: stub)
      search = NativeTool.new!(%{name: "google_search", configuration: %{}})

      assert {:ok, _} = call("google", model, [function, search])
      assert [%{body: %{"tools" => tools}}] = requests(rec)
      assert Enum.any?(tools, &Map.has_key?(&1, "google_search"))

      assert Enum.any?(tools, fn tool ->
               Enum.any?(tool["functionDeclarations"] || [], &(&1["name"] == "lookup"))
             end)
    end
  end
end
