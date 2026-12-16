defmodule Cympho.Adapters.OpenAIChatAdapterTest do
  use ExUnit.Case, async: false

  import Mock
  import Cympho.WaitHelpers

  alias Cympho.Adapters.OpenAIChatAdapter

  describe "normalize_chat_url/1" do
    test "accepts base endpoints and full chat completions endpoints" do
      assert OpenAIChatAdapter.normalize_chat_url(
               "https://dashscope.example.com/compatible-mode/v1"
             ) ==
               "https://dashscope.example.com/compatible-mode/v1/chat/completions"

      assert OpenAIChatAdapter.normalize_chat_url(
               "https://dashscope.example.com/compatible-mode/v1/"
             ) ==
               "https://dashscope.example.com/compatible-mode/v1/chat/completions"

      assert OpenAIChatAdapter.normalize_chat_url(
               "https://dashscope.example.com/compatible-mode/v1/chat/completions/"
             ) ==
               "https://dashscope.example.com/compatible-mode/v1/chat/completions"
    end

    test "preserves query parameters while normalizing the path" do
      assert OpenAIChatAdapter.normalize_chat_url("https://example.com/v1?region=intl") ==
               "https://example.com/v1/chat/completions?region=intl"

      assert OpenAIChatAdapter.normalize_chat_url(
               "https://example.com/v1/chat/completions?region=intl"
             ) ==
               "https://example.com/v1/chat/completions?region=intl"
    end
  end

  describe "parse_chat_response/1" do
    test "returns orchestrator text content from chat completions response" do
      body =
        Jason.encode!(%{
          "choices" => [
            %{"message" => %{"content" => " [owner_update] CEO reviewed the flow. "}}
          ]
        })

      assert {:ok, %{"content" => [%{"type" => "text", "text" => text}]}} =
               OpenAIChatAdapter.parse_chat_response(body)

      assert text == "[owner_update] CEO reviewed the flow."
    end

    test "joins provider text content arrays" do
      body =
        Jason.encode!(%{
          "choices" => [
            %{
              "message" => %{
                "content" => [
                  %{"type" => "text", "text" => "First"},
                  %{"type" => "text", "text" => "Second"}
                ]
              }
            }
          ]
        })

      assert {:ok, %{"content" => [%{"text" => "First\nSecond"}]}} =
               OpenAIChatAdapter.parse_chat_response(body)
    end

    test "preserves allowlisted chat usage and adds canonical accounting fields" do
      body =
        Jason.encode!(%{
          "choices" => [%{"message" => %{"content" => "Done"}}],
          "usage" => %{
            "prompt_tokens" => 1_234,
            "completion_tokens" => 56,
            "total_tokens" => 1_290,
            "api_key" => "must-not-propagate"
          },
          "cost_usd" => "0.0125"
        })

      assert {:ok, result} = OpenAIChatAdapter.parse_chat_response(body)

      assert result["usage"] == %{
               "prompt_tokens" => 1_234,
               "completion_tokens" => 56,
               "total_tokens" => 1_290,
               "input_tokens" => 1_234,
               "output_tokens" => 56
             }

      assert result["cost_usd"] == "0.0125"
      refute Map.has_key?(result["usage"], "api_key")
    end

    test "keeps the cached prompt-token category the provider reports" do
      body =
        Jason.encode!(%{
          "choices" => [%{"message" => %{"content" => "Done"}}],
          "usage" => %{
            "prompt_tokens" => 2_006,
            "completion_tokens" => 300,
            "prompt_tokens_details" => %{"cached_tokens" => 1_920}
          }
        })

      assert {:ok, %{"usage" => usage}} = OpenAIChatAdapter.parse_chat_response(body)
      assert usage["input_tokens"] == 2_006
      assert usage["cached_input_tokens"] == 1_920
    end

    test "rejects responses without text content" do
      body = Jason.encode!(%{"choices" => [%{"message" => %{"content" => ""}}]})
      assert {:error, :no_output} = OpenAIChatAdapter.parse_chat_response(body)
    end

    test "falls back to reasoning_content when content is null" do
      body =
        Jason.encode!(%{
          "choices" => [
            %{
              "message" => %{
                "content" => nil,
                "reasoning_content" => " [owner_update] GLM reasoned the plan. "
              }
            }
          ]
        })

      assert {:ok, %{"content" => [%{"type" => "text", "text" => text}]}} =
               OpenAIChatAdapter.parse_chat_response(body)

      assert text == "[owner_update] GLM reasoned the plan."
    end

    test "falls back to reasoning_content when content is blank" do
      body =
        Jason.encode!(%{
          "choices" => [
            %{
              "message" => %{
                "content" => "",
                "reasoning_content" => "  usable reasoning  "
              }
            }
          ]
        })

      assert {:ok, %{"content" => [%{"type" => "text", "text" => "usable reasoning"}]}} =
               OpenAIChatAdapter.parse_chat_response(body)
    end

    test "falls back to reasoning_content when content key is missing" do
      body =
        Jason.encode!(%{
          "choices" => [
            %{
              "message" => %{
                "reasoning_content" => "reasoning only turn"
              }
            }
          ]
        })

      assert {:ok, %{"content" => [%{"type" => "text", "text" => "reasoning only turn"}]}} =
               OpenAIChatAdapter.parse_chat_response(body)
    end

    test "prefers non-empty content over reasoning_content" do
      body =
        Jason.encode!(%{
          "choices" => [
            %{
              "message" => %{
                "content" => "primary content",
                "reasoning_content" => "secondary reasoning"
              }
            }
          ]
        })

      assert {:ok, %{"content" => [%{"type" => "text", "text" => "primary content"}]}} =
               OpenAIChatAdapter.parse_chat_response(body)
    end

    test "accepts thinking alias when content is empty" do
      body =
        Jason.encode!(%{
          "choices" => [
            %{
              "message" => %{
                "content" => "",
                "thinking" => "thought text"
              }
            }
          ]
        })

      assert {:ok, %{"content" => [%{"type" => "text", "text" => "thought text"}]}} =
               OpenAIChatAdapter.parse_chat_response(body)
    end

    test "returns no_output when content is null and reasoning aliases are empty" do
      body =
        Jason.encode!(%{
          "choices" => [
            %{
              "message" => %{
                "content" => nil,
                "reasoning_content" => "   "
              }
            }
          ]
        })

      assert {:error, :no_output} = OpenAIChatAdapter.parse_chat_response(body)
    end
  end

  describe "validate_config/1" do
    test "rejects metadata and loopback endpoints" do
      assert OpenAIChatAdapter.validate_config(%{
               "endpoint" => "http://169.254.169.254/",
               "api_key" => "sk-test",
               "model" => "gpt-4"
             }) == {:error, "url host is not allowed"}

      assert OpenAIChatAdapter.validate_config(%{
               "endpoint" => "http://127.0.0.1/v1",
               "api_key" => "sk-test",
               "model" => "gpt-4"
             }) == {:error, "url host is not allowed"}
    end

    test "accepts valid chat completions config" do
      assert :ok =
               OpenAIChatAdapter.validate_config(%{
                 "endpoint" => "https://dashscope.example.com/v1/chat/completions",
                 "api_key" => "test-key",
                 "model" => "qwen3.7-plus"
               })
    end

    test "requires endpoint, api key, and model" do
      assert {:error, error} = OpenAIChatAdapter.validate_config(%{})
      assert error =~ "endpoint"

      assert {:error, error} =
               OpenAIChatAdapter.validate_config(%{
                 "endpoint" => "https://example.com/v1/chat/completions",
                 "model" => "qwen3.7-plus"
               })

      assert error =~ "api_key"

      assert {:error, error} =
               OpenAIChatAdapter.validate_config(%{
                 "endpoint" => "https://example.com/v1/chat/completions",
                 "api_key" => "test-key",
                 "model" => ""
               })

      assert error =~ "model"
    end

    test "rejects invalid endpoint and timeout values" do
      assert {:error, error} =
               OpenAIChatAdapter.validate_config(%{
                 "endpoint" => "not-a-url",
                 "api_key" => "test-key",
                 "model" => "qwen3.7-plus"
               })

      assert error =~ "HTTP/HTTPS"

      assert {:error, error} =
               OpenAIChatAdapter.validate_config(%{
                 "endpoint" => "https://example.com/v1/chat/completions",
                 "api_key" => "test-key",
                 "model" => "qwen3.7-plus",
                 "timeout" => "0"
               })

      assert error =~ "timeout"

      assert :ok =
               OpenAIChatAdapter.validate_config(%{
                 "endpoint" => "https://example.com/v1/chat/completions",
                 "api_key" => "test-key",
                 "model" => "qwen3.7-plus",
                 "timeout_sec" => 60
               })

      assert {:error, error} =
               OpenAIChatAdapter.validate_config(%{
                 "endpoint" => "https://example.com/v1/chat/completions",
                 "api_key" => "test-key",
                 "model" => "qwen3.7-plus",
                 "timeout" => 30_000,
                 "timeout_sec" => 60
               })

      assert error =~ "disagree"
    end
  end

  describe "run/4" do
    test "forwards the configured deadline as Finch request_timeout" do
      test_pid = self()

      with_mock Finch, [:passthrough],
        stream_while: fn %Finch.Request{}, Cympho.Finch, initial, reducer, options ->
          send(test_pid, {:finch_options, options})
          {:cont, acc} = reducer.({:status, 200}, initial)
          {:ok, acc}
        end do
        session_id =
          OpenAIChatAdapter.run(
            %{id: "issue-timeout", title: "Timeout", description: "deadline"},
            "agent-1",
            self(),
            config: %{
              "endpoint" => "https://example.com/v1",
              "api_key" => "test-key",
              "timeout" => 12_345
            }
          )

        assert_receive {:session_started, ^session_id}, 500
        assert_receive {:finch_options, options}, 1_000
        assert options[:request_timeout] == 12_345
        assert options[:receive_timeout] == 12_345
      end
    end

    test "halts Finch streaming when the response exceeds the safety cap" do
      test_pid = self()
      oversized_chunk = String.duplicate("x", 2 * 1024 * 1024 + 1)

      with_mock Finch, [:passthrough],
        stream_while: fn %Finch.Request{}, Cympho.Finch, initial, reducer, _options ->
          {:cont, acc} = reducer.({:status, 200}, initial)
          result = reducer.({:data, oversized_chunk}, acc)
          send(test_pid, {:overflow_reducer_result, result})

          case result do
            {:halt, halted_acc} -> {:ok, halted_acc}
            {:cont, continued_acc} -> {:ok, continued_acc}
          end
        end do
        session_id =
          OpenAIChatAdapter.run(
            %{id: "issue-overflow", title: "Overflow", description: "response"},
            "agent-1",
            self(),
            config: %{
              "endpoint" => "https://example.com/v1",
              "api_key" => "test-key",
              "timeout" => 10
            }
          )

        assert_receive {:session_started, ^session_id}, 500
        assert_receive {:overflow_reducer_result, {:halt, %{overflow: true}}}, 1_000
        assert_receive {:turn_ended_with_error, ^session_id, :response_too_large}, 1_000
      end
    end

    test "ignores response trailers while preserving the provider response" do
      body =
        Jason.encode!(%{
          "choices" => [%{"message" => %{"content" => "trailer-safe"}}]
        })

      with_mock Finch, [:passthrough],
        build: fn _, _, _, _ -> :request end,
        stream_while: fn :request, Cympho.Finch, initial, reducer, _options ->
          {:cont, acc} = reducer.({:status, 200}, initial)
          {:cont, acc} = reducer.({:trailers, [{"x-checksum", "ok"}]}, acc)
          {:cont, acc} = reducer.({:data, body}, acc)
          {:ok, acc}
        end do
        session_id =
          OpenAIChatAdapter.run(
            %{id: "issue-trailers", title: "Trailers", description: "response"},
            "agent-1",
            self(),
            config: %{
              "endpoint" => "https://example.com/v1",
              "api_key" => "test-key",
              "timeout" => 10
            }
          )

        assert_receive {:session_started, ^session_id}, 500

        assert_receive {:turn_completed, ^session_id,
                        %{"content" => [%{"text" => "trailer-safe"}]}},
                       1_000
      end
    end

    test "a response without usable text still reports the usage it billed" do
      body =
        Jason.encode!(%{
          "choices" => [%{"message" => %{"content" => nil}}],
          "usage" => %{"prompt_tokens" => 900, "completion_tokens" => 40}
        })

      with_mock Finch, [:passthrough],
        build: fn _, _, _, _ -> :request end,
        stream_while: fn :request, Cympho.Finch, initial, reducer, _options ->
          {:cont, acc} = reducer.({:status, 200}, initial)
          {:cont, acc} = reducer.({:data, body}, acc)
          {:ok, acc}
        end do
        session_id =
          OpenAIChatAdapter.run(
            %{id: "issue-no-output", title: "No output", description: "usage"},
            "agent-1",
            self(),
            config: %{
              "endpoint" => "https://example.com/v1",
              "api_key" => "test-key",
              "timeout" => 10
            }
          )

        assert_receive {:turn_ended_with_error, ^session_id, :no_output, %{"usage" => usage}},
                       1_000

        assert usage["input_tokens"] == 900
        assert usage["output_tokens"] == 40
      end
    end

    test "uses an evidence-oriented default system prompt" do
      test_pid = self()

      with_mock Finch,
        build: fn :post, url, headers, body ->
          send(test_pid, {:chat_request, url, headers, Jason.decode!(body)})
          :request
        end,
        stream_while: fn :request, Cympho.Finch, init, fun, _options ->
          body =
            Jason.encode!(%{
              "choices" => [
                %{"message" => %{"content" => "[owner_update] Evidence recorded."}}
              ]
            })

          {:cont, acc} = fun.({:status, 200}, init)
          {:cont, acc} = fun.({:data, body}, acc)
          {:ok, acc}
        end do
        session_id =
          OpenAIChatAdapter.run(
            %{id: "issue-1", title: "Test issue", description: "Test description"},
            "agent-1",
            self(),
            config: %{
              "endpoint" => "https://dashscope.example.com/compatible-mode/v1",
              "api_key" => "test-key",
              "model" => "qwen3.7-plus",
              "timeout" => 10
            }
          )

        assert_receive {:session_started, ^session_id}, 500

        assert_receive {:chat_request, url, headers, payload}, 1_000
        assert url == "https://dashscope.example.com/compatible-mode/v1/chat/completions"
        assert {"authorization", "Bearer test-key"} in headers

        system_prompt = payload["messages"] |> hd() |> Map.fetch!("content")
        assert system_prompt =~ "Evidence produced"
        assert system_prompt =~ "Evidence inspected"
        assert system_prompt =~ "Restart packet"
        assert system_prompt =~ "do not expose secrets"
        assert system_prompt =~ "cympho-actions JSON only"

        assert_receive {:turn_completed, ^session_id,
                        %{"content" => [%{"text" => "[owner_update] Evidence recorded."}]}},
                       1_000
      end
    end

    test "sends reasoning_effort only for low, medium or high" do
      test_pid = self()

      with_mock Finch,
        build: fn :post, _url, _headers, body ->
          send(test_pid, {:chat_payload, Jason.decode!(body)})
          :request
        end,
        stream_while: fn :request, Cympho.Finch, init, fun, _options ->
          body = Jason.encode!(%{"choices" => [%{"message" => %{"content" => "ok"}}]})
          {:cont, acc} = fun.({:status, 200}, init)
          {:cont, acc} = fun.({:data, body}, acc)
          {:ok, acc}
        end do
        for {extra, expected} <- [
              {%{"reasoning_effort" => "high"}, "high"},
              {%{}, nil},
              {%{"reasoning_effort" => "auto"}, nil},
              {%{"reasoning_effort" => "ultra"}, nil}
            ] do
          session_id =
            OpenAIChatAdapter.run(
              %{id: "issue-effort", title: "Effort", description: "level"},
              "agent-1",
              self(),
              config:
                Map.merge(
                  %{
                    "endpoint" => "https://example.com/v1",
                    "api_key" => "test-key",
                    "timeout" => 10
                  },
                  extra
                )
            )

          assert_receive {:chat_payload, payload}, 1_000
          assert payload["reasoning_effort"] == expected
          assert Map.has_key?(payload, "reasoning_effort") == (expected != nil)
          assert_receive {:turn_completed, ^session_id, _}, 1_000
        end
      end
    end

    test "reports Finch stream transport errors instead of crashing" do
      with_mock Finch,
        build: fn _, _, _, _ -> :request end,
        stream_while: fn :request, Cympho.Finch, init, _fun, _options ->
          {:error, %Mint.TransportError{reason: :timeout}, init}
        end do
        session_id =
          OpenAIChatAdapter.run(
            %{id: "issue-1", title: "Test issue", description: "Test description"},
            "agent-1",
            self(),
            config: %{
              "endpoint" => "https://dashscope.example.com/compatible-mode/v1",
              "api_key" => "test-key",
              "model" => "qwen3.7-plus",
              "timeout" => 10
            }
          )

        assert_receive {:session_started, ^session_id}, 500
        assert_receive {:turn_ended_with_error, ^session_id, {:request_error, "timeout"}}, 1_000
      end
    end

    test "redacts credentials and never returns raw provider error bodies" do
      secret = "sk-provider-secret"

      with_mock Finch,
        build: fn _, _, _, _ -> :request end,
        stream_while: fn :request, Cympho.Finch, init, fun, _options ->
          body =
            Jason.encode!(%{
              "error" => %{"message" => "Credential #{secret} was rejected"},
              "debug_body" => "raw-provider-body"
            })

          {:cont, acc} = fun.({:status, 401}, init)
          {:cont, acc} = fun.({:data, body}, acc)
          {:ok, acc}
        end do
        session_id =
          OpenAIChatAdapter.run(
            %{id: "issue-1", title: "Test issue", description: "Test description"},
            "agent-1",
            self(),
            config: %{
              "endpoint" => "https://cli.llmotions.com/v1",
              "api_key" => secret,
              "model" => "gpt-5.6-terra",
              "timeout" => 10
            }
          )

        assert_receive {:session_started, ^session_id}, 500

        assert_receive {:turn_ended_with_error, ^session_id,
                        {:http_error, 401, "Credential [REDACTED] was rejected"}},
                       1_000
      end
    end

    test "redacts run secrets and credentials before cutting a provider error message" do
      secret = "plain-deploy-sentinel-" <> String.duplicate("Q", 20)
      padding = String.duplicate("x", 990)

      context = %Cympho.RuntimeContext{
        issue_id: "issue-1",
        agent_id: "agent-1",
        adapter: :openai_chat,
        adapter_config: %{},
        cwd: System.tmp_dir!(),
        env: %{"DEPLOY_VALUE" => secret},
        secret_keys: ["DEPLOY_VALUE"]
      }

      # Each value starts 991 bytes in, so the 1_000-byte cut splits it.
      for value <- [secret, "sk-cred" <> String.duplicate("C", 30)] do
        body = Jason.encode!(%{"error" => %{"message" => "#{padding} #{value} rejected"}})

        with_mock Finch,
          build: fn _, _, _, _ -> :request end,
          stream_while: fn :request, Cympho.Finch, init, fun, _options ->
            {:cont, acc} = fun.({:status, 401}, init)
            {:cont, acc} = fun.({:data, body}, acc)
            {:ok, acc}
          end do
          session_id =
            OpenAIChatAdapter.run(
              %{id: "issue-1", title: "Test issue", description: "Test description"},
              "agent-1",
              self(),
              config: %{
                "endpoint" => "https://cli.llmotions.com/v1",
                "api_key" => "test-key",
                "model" => "gpt-5.6-terra",
                "timeout" => 10
              },
              runtime_context: context
            )

          assert_receive {:turn_ended_with_error, ^session_id, {:http_error, 401, message}},
                         1_000

          assert message =~ "[REDACTE"
          refute message =~ "plain-dep"
          refute message =~ "sk-cred"
        end
      end
    end

    test "cancels an in-flight provider request through adapter sessions" do
      test_pid = self()

      with_mock Finch,
        build: fn _, _, _, _ -> :request end,
        stream_while: fn :request, Cympho.Finch, _init, _fun, _options ->
          send(test_pid, {:provider_request_started, self()})

          receive do
            :finish -> {:ok, %{status: 200, body: []}}
          end
        end do
        session_id =
          OpenAIChatAdapter.run(
            %{id: "issue-1", title: "Test issue", description: "Test description"},
            "agent-1",
            self(),
            config: %{
              "endpoint" => "https://dashscope.example.com/compatible-mode/v1",
              "api_key" => "test-key",
              "model" => "qwen3.7-plus",
              "timeout" => 30_000
            }
          )

        assert_receive {:session_started, ^session_id}, 500
        assert_receive {:provider_request_started, request_pid}, 1_000
        assert Cympho.AdapterSessions.registered?(session_id)

        assert :ok = Cympho.AdapterSessions.cancel(session_id, :operator_stop)

        assert_receive {:turn_ended_with_error, ^session_id, {:cancelled, :operator_stop}},
                       1_000

        refute Process.alive?(request_pid)
        refute_receive {:turn_completed, ^session_id, _result}, 100
      end
    end

    test "a response that completed before the cancel was handled still reports its usage" do
      test_pid = self()

      body =
        Jason.encode!(%{
          "choices" => [%{"message" => %{"content" => "Done."}}],
          "usage" => %{"prompt_tokens" => 900, "completion_tokens" => 40},
          "cost_usd" => "0.05"
        })

      with_mock Finch,
        build: fn _, _, _, _ -> :request end,
        stream_while: fn :request, Cympho.Finch, init, fun, _options ->
          send(test_pid, {:provider_request_started, self()})

          # Queue the cancel on the worker ahead of this billed response.
          receive do
            {:cancel_first, worker, session_id} ->
              send(worker, {:cancel_session, session_id, :operator_stop})
          end

          {:cont, acc} = fun.({:status, 200}, init)
          {:cont, acc} = fun.({:data, body}, acc)
          {:ok, acc}
        end do
        session_id =
          OpenAIChatAdapter.run(
            %{id: "issue-1", title: "Test issue", description: "Test description"},
            "agent-1",
            self(),
            config: %{
              "endpoint" => "https://dashscope.example.com/compatible-mode/v1",
              "api_key" => "test-key",
              "model" => "qwen3.7-plus",
              "timeout" => 30_000
            }
          )

        assert_receive {:provider_request_started, request_pid}, 1_000
        assert {:ok, worker} = Cympho.AdapterSessions.owner(session_id)

        # Hold the worker until the cancel and the billed response are both
        # queued, so it cannot handle the cancel before the response arrives.
        true = :erlang.suspend_process(worker)
        send(request_pid, {:cancel_first, worker, session_id})

        wait_until(fn ->
          {:messages, queued} = Process.info(worker, :messages)
          assert Enum.any?(queued, &match?({:cancel_session, ^session_id, _reason}, &1))

          assert Enum.any?(
                   queued,
                   &match?({Cympho.AdapterSessions, :cancellable_result, _pid, _result}, &1)
                 )
        end)

        true = :erlang.resume_process(worker)

        assert_receive {:turn_ended_with_error, ^session_id, {:cancelled, :operator_stop},
                        %{"usage" => usage, "cost_usd" => "0.05"} = billed},
                       1_000

        assert usage["input_tokens"] == 900
        refute Map.has_key?(billed, "content")
        refute_received {:turn_completed, ^session_id, _result}
      end
    end

    test "adapter_additions_bytes/1 accounts for default and configured system prompts" do
      default_size = OpenAIChatAdapter.adapter_additions_bytes()
      assert default_size > 400
      assert default_size == byte_size(OpenAIChatAdapter.default_system_prompt())

      custom_prompt = "You are a custom assistant for testing."
      custom_size = OpenAIChatAdapter.adapter_additions_bytes(%{"system_prompt" => custom_prompt})
      assert custom_size == byte_size(custom_prompt)
    end

    test "protected prompt input budget overflow prevents chat completion request" do
      test_pid = self()

      with_mock Finch,
        build: fn _, _, _, _ -> :request end,
        stream_while: fn :request, Cympho.Finch, _init, _fun, _options ->
          send(test_pid, :provider_called)
          {:ok, :done}
        end do
        session_id =
          OpenAIChatAdapter.run(
            %{id: "issue-1", title: "Test issue", description: "Test description"},
            "agent-1",
            self(),
            config: %{
              "endpoint" => "https://dashscope.example.com/compatible-mode/v1",
              "api_key" => "test-key",
              "model" => "qwen3.7-plus",
              "input_budget_bytes" => 100
            }
          )

        assert_receive {:turn_ended_with_error, ^session_id,
                        {:prompt_input_budget_exceeded, details}},
                       5_000

        assert details.budget_bytes == 100
        refute_received :provider_called
        refute_receive {:turn_completed, ^session_id, _result}, 100
      end
    end
  end
end
