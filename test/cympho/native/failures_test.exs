defmodule Cympho.Native.FailuresTest do
  use ExUnit.Case, async: true

  alias Cympho.Native.Failures
  alias LangChain.LangChainError

  @auth {:http_error, 401, "The provider rejected the Native agent's API key."}

  defp err(type, message \\ "provider said secret things"),
    do: %LangChainError{type: type, message: message}

  defp provider(kind, last_error),
    do:
      {:provider_failure, kind,
       "The Native agent stopped after repeated provider failures. Last error: #{last_error}."}

  defp unexpected(detail),
    do: {:native_failure, :unknown, "The Native agent stopped unexpectedly: #{detail}."}

  test "types map to the right tuples" do
    assert Failures.classify(err("rate_limit_exceeded", "x"), nil) ==
             provider(:rate_limited, "rate_limit_exceeded")

    assert Failures.classify(err("overloaded"), nil) ==
             provider(:provider_unavailable, "overloaded")

    assert Failures.classify(err("insufficient_quota"), nil) ==
             provider(:quota_exceeded, "insufficient_quota")

    for t <- ["rate_limited", "too_many_requests", "resource_exhausted"] do
      assert Failures.classify(err(t), nil) == provider(:rate_limited, t)
    end

    for t <- ["internal", "unavailable", "deadline_exceeded"] do
      assert Failures.classify(err(t), nil) == provider(:provider_unavailable, t)
    end

    for t <- ["unauthenticated", "permission_denied", "authentication_error"] do
      assert Failures.classify(err(t), nil) == @auth
    end

    assert Failures.classify(err("authentication_error"), nil) ==
             {:http_error, 401, "The provider rejected the Native agent's API key."}
  end

  test "context too large" do
    assert Failures.classify(
             err("invalid_request_error", "prompt is too long: 1200000 tokens"),
             nil
           ) ==
             Failures.context_too_large()
  end

  test "unmapped types use the last main provider response" do
    assert Failures.classify(err(nil), {:status, 500}) ==
             provider(:provider_unavailable, "HTTP 500")

    assert Failures.classify(err("unexpected_response"), {:transport, :closed}) ==
             provider(:provider_unavailable, "closed")

    assert Failures.classify(err("retries_exceeded"), {:status, 429}) ==
             provider(:rate_limited, "HTTP 429")

    assert Failures.classify(err("unknown_error"), {:transport, :econnrefused}) ==
             provider(:provider_unavailable, "econnrefused")

    assert Failures.classify(err(nil), {:status, 403}) == @auth
  end

  test "other types and terms are unexpected" do
    assert Failures.classify(err("weird"), {:status, 500}) == unexpected("weird")
    assert Failures.classify(err("weird"), {:transport, :timeout}) == unexpected("weird")
    assert Failures.classify(:boom, {:status, 529}) == unexpected("error")
    assert Failures.classify(err(nil), {:status, 200}) == unexpected("error")
  end

  test "no reason contains the provider message text" do
    for t <- [nil, "overloaded", "authentication_error", "weird", "retries_exceeded"],
        last <- [nil, {:status, 500}, {:status, 200}] do
      {_, _, reason} = Failures.classify(err(t), last)
      refute reason =~ "secret things"
    end
  end

  test "step limit comment" do
    assert Cympho.Adapters.Error.comment(Failures.step_limit()) ==
             "Run timed out: Native agent reached its step limit before producing a final answer. Run it again to continue from the saved conversation."
  end
end
