defmodule Cympho.Adapters.ProviderFailureTest do
  use ExUnit.Case, async: true

  alias Cympho.Adapters.ProviderFailure

  test "detects raw quota failures" do
    assert {:error, {:provider_failure, :quota_exceeded, snippet}} =
             ProviderFailure.detect("Error: insufficient_quota: You exceeded your current quota")

    assert snippet =~ "insufficient_quota"
  end

  test "detects raw rate-limit failures" do
    assert {:error, {:provider_failure, :rate_limited, snippet}} =
             ProviderFailure.detect("HTTP 429 Too Many Requests: rate limit exceeded")

    assert snippet =~ "429"
  end

  test "ignores Codex token-count telemetry in otherwise successful process output" do
    output = """
    Reading prompt from stdin...
    {"type":"event_msg","payload":{"type":"token_count","info":{"rate_limits":{"primary":{"limit":"250000 tokens per minute"}}}}}
    {"type":"response_item","payload":{"type":"message","content":[{"type":"output_text","text":"Work complete.\\n```cympho-actions\\n{\\"actions\\":[{\\"type\\":\\"comment\\",\\"body\\":\\"Verified\\"}]}\\n```"}]}}
    """

    assert :ok = ProviderFailure.detect(output)
  end

  test "detects raw transient provider outages" do
    assert {:error, {:provider_failure, :provider_unavailable, snippet}} =
             ProviderFailure.detect("HTTP 529: provider overloaded, please retry later")

    assert snippet =~ "529"
  end

  test "detects runtime permission blockers in otherwise successful output" do
    assert {:error, {:runtime_failure, :permission_blocked, snippet}} =
             ProviderFailure.detect(%{
               "content" => [
                 %{
                   "type" => "text",
                   "text" => "I'm unable to proceed because bash commands require user approval."
                 }
               ]
             })

    assert snippet =~ "unable to proceed"
  end

  test "redacts run secrets before cutting the snippet" do
    secret = "plain-deploy-sentinel-" <> String.duplicate("Q", 20)
    output = "rate limit exceeded " <> String.duplicate("x", 470) <> " " <> secret <> " done"

    assert {:error, {:provider_failure, :rate_limited, snippet}} =
             ProviderFailure.detect(output, [secret])

    refute snippet =~ "plain-dep"
    assert snippet =~ "[REDACTE"
    assert String.length(snippet) == 500
  end

  test "detects parsed error-shaped maps" do
    assert {:error, {:provider_failure, :rate_limited, _snippet}} =
             ProviderFailure.detect(%{
               "error" => %{"message" => "status code 429: too many requests"}
             })
  end

  test "does not scan ordinary successful maps" do
    assert :ok =
             ProviderFailure.detect(%{
               "content" => [
                 %{"type" => "text", "text" => "Add rate limit handling to this feature."}
               ]
             })
  end

  test "does not flag ordinary permission-related planning text" do
    assert :ok =
             ProviderFailure.detect(%{
               "content" => [
                 %{
                   "type" => "text",
                   "text" => "Add a permission review checklist before launch."
                 }
               ]
             })
  end

  test "detects provider text in a result marked is_error" do
    assert {:error, {:provider_failure, :rate_limited, snippet}} =
             ProviderFailure.detect(%{
               "type" => "result",
               "subtype" => "success",
               "is_error" => true,
               "result" => "rate limit exceeded"
             })

    assert snippet =~ "rate limit exceeded"

    assert {:error, {:provider_failure, :rate_limited, _snippet}} =
             ProviderFailure.detect(%{
               type: "result",
               subtype: "success",
               is_error: true,
               result: "rate limit exceeded"
             })
  end

  test "does not scan a result whose is_error is false" do
    assert :ok =
             ProviderFailure.detect(%{
               "type" => "result",
               "subtype" => "success",
               "is_error" => false,
               "result" => "rate limit exceeded"
             })

    assert :ok =
             ProviderFailure.detect(%{
               type: "result",
               subtype: "success",
               is_error: false,
               result: "rate limit exceeded"
             })
  end

  test "does not read a provider status from a Claude result's usage" do
    result = %{
      "type" => "result",
      "result" => "Anthropic CLI reached the turn cap",
      "usage" => %{"input_tokens" => 503}
    }

    markers = [%{"error" => "failed"}, %{"is_error" => true}, %{"subtype" => "error_max_turns"}]

    for marker <- markers do
      marked = Map.merge(result, marker)
      assert :ok = ProviderFailure.detect(marked)

      assert {:error, {:provider_failure, :provider_unavailable, _snippet}} =
               ProviderFailure.detect(%{marked | "result" => "Anthropic returned 503"})
    end
  end

  test "keeps a telemetry-looking line whose payload is not a map in the scan" do
    output = ~s({"type":"event_msg","payload":"rate limit exceeded"})

    assert {:error, {:provider_failure, :rate_limited, _snippet}} = ProviderFailure.detect(output)
  end
end
