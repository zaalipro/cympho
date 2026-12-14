defmodule Cympho.Native.Failures do
  @moduledoc """
  Exact failure reasons for Native agent runs, and the mapping from
  LangChain/sagents errors to the reason tuples the orchestrator understands.
  """

  alias LangChain.LangChainError

  @context_phrases [
    "prompt is too long",
    "context_length_exceeded",
    "maximum context length",
    "exceeds the maximum number of tokens",
    "too many tokens"
  ]
  @auth_types ["authentication_error", "permission_error", "unauthenticated", "permission_denied"]
  @rate_limited_types [
    "rate_limit_exceeded",
    "rate_limit_error",
    "rate_limited",
    "too_many_requests",
    "resource_exhausted"
  ]
  @unavailable_types [
    "overloaded",
    "overloaded_error",
    "api_error",
    "server_error",
    "timeout",
    "internal",
    "unavailable",
    "deadline_exceeded"
  ]
  @unmapped_types [
    nil,
    "unhandled_error",
    "unexpected_response",
    "retries_exceeded",
    "unknown_error"
  ]
  @auth_failure {:http_error, 401, "The provider rejected the Native agent's API key."}

  def step_limit do
    {:native_failure, :timeout,
     "Native agent reached its step limit before producing a final answer. Run it again to continue from the saved conversation."}
  end

  def no_output,
    do: {:native_failure, :no_output, "The Native agent finished without a final answer."}

  def timeout(seconds),
    do: {:native_failure, :timeout, "Native agent did not finish within #{seconds} seconds."}

  def unexpected(detail),
    do: {:native_failure, :unknown, "The Native agent stopped unexpectedly: #{detail}."}

  def no_runtime,
    do:
      {:native_failure, :unknown, "Native agent needs a prepared runtime; run it from an issue."}

  def context_too_large do
    {:native_failure, :unknown,
     "The conversation is larger than this model accepts. Lower \"Summarise at\" in How it runs."}
  end

  def classify(%LangChainError{type: type, message: message}, last) do
    text = if is_binary(message), do: String.downcase(message), else: ""

    cond do
      Enum.any?(@context_phrases, &String.contains?(text, &1)) -> context_too_large()
      type in @auth_types -> @auth_failure
      type == "insufficient_quota" -> {:provider_failure, :quota_exceeded, msg(type)}
      type in @rate_limited_types -> {:provider_failure, :rate_limited, msg(type)}
      type in @unavailable_types -> {:provider_failure, :provider_unavailable, msg(type)}
      type in @unmapped_types -> by_response(last) || unexpected(type || "error")
      is_binary(type) -> unexpected(type)
      true -> unexpected("error")
    end
  end

  def classify(_other, _last), do: unexpected("error")

  defp by_response({:status, 429}), do: {:provider_failure, :rate_limited, msg("HTTP 429")}

  defp by_response({:status, s}) when s in [408, 500, 502, 503, 504, 529],
    do: {:provider_failure, :provider_unavailable, msg("HTTP #{s}")}

  defp by_response({:transport, r}) when r in [:timeout, :econnrefused, :closed],
    do: {:provider_failure, :provider_unavailable, msg(Atom.to_string(r))}

  defp by_response({:status, s}) when s in [401, 403], do: @auth_failure
  defp by_response(_last), do: nil

  defp msg(kind),
    do: "The Native agent stopped after repeated provider failures. Last error: #{kind}."
end
