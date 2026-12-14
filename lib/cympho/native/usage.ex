defmodule Cympho.Native.Usage do
  @moduledoc """
  Counts tokens across all processes of one native run.

  Counters: 1 input, 2 output, 3 cache creation, 4 cache read, 5 usage reports.
  """

  alias LangChain.TokenUsage

  @spec new() :: :counters.counters_ref()
  def new, do: :counters.new(5, [:write_concurrency])

  @spec add(:counters.counters_ref(), String.t(), TokenUsage.t() | term()) :: :ok
  def add(ref, provider, %TokenUsage{} = usage) do
    raw = usage.raw || %{}
    input = usage.input || 0
    output = usage.output || 0

    case provider do
      "anthropic" ->
        :counters.add(ref, 1, input)
        :counters.add(ref, 3, raw_int(raw, ["cache_creation_input_tokens"]))
        :counters.add(ref, 4, raw_int(raw, ["cache_read_input_tokens"]))

      p when p in ["openai", "openai_compatible"] ->
        cached =
          max(
            raw_int(raw, ["input_tokens_details", "cached_tokens"]),
            raw_int(raw, ["prompt_tokens_details", "cached_tokens"])
          )

        :counters.add(ref, 1, max(input - cached, 0))
        :counters.add(ref, 4, cached)

      "google" ->
        cached = raw_int(raw, ["cachedContentTokenCount"])
        :counters.add(ref, 1, max(input - cached, 0))
        :counters.add(ref, 4, cached)
        :counters.add(ref, 2, raw_int(raw, ["thoughtsTokenCount"]))

      _ ->
        :counters.add(ref, 1, input)
    end

    :counters.add(ref, 2, output)
    :counters.add(ref, 5, 1)
    :ok
  end

  def add(_ref, _provider, _other), do: :ok

  @spec to_map(:counters.counters_ref()) :: %{String.t() => non_neg_integer()}
  def to_map(ref) do
    %{
      "input_tokens" => :counters.get(ref, 1),
      "output_tokens" => :counters.get(ref, 2),
      "cache_creation_input_tokens" => :counters.get(ref, 3),
      "cache_read_input_tokens" => :counters.get(ref, 4)
    }
  end

  @spec reports(:counters.counters_ref()) :: non_neg_integer()
  def reports(ref), do: :counters.get(ref, 5)

  @spec run_attrs(:counters.counters_ref()) :: %{
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cached_input_tokens: non_neg_integer(),
          cost_usd: nil
        }
  def run_attrs(ref) do
    cache_read = :counters.get(ref, 4)

    %{
      input_tokens: :counters.get(ref, 1) + :counters.get(ref, 3) + cache_read,
      output_tokens: :counters.get(ref, 2),
      cached_input_tokens: cache_read,
      cost_usd: nil
    }
  end

  defp raw_int(n, []) when is_integer(n) and n >= 0, do: n
  defp raw_int(raw, [key | rest]) when is_map(raw), do: raw_int(Map.get(raw, key), rest)
  defp raw_int(_raw, _path), do: 0
end
