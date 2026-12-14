defmodule Cympho.Native.UsageTest do
  use ExUnit.Case, async: true

  alias Cympho.Native.Usage
  alias LangChain.TokenUsage

  test "anthropic usage adds cache creation and cache read to input" do
    ref = Usage.new()

    usage = %TokenUsage{
      input: 100,
      output: 20,
      raw: %{"cache_creation_input_tokens" => 10, "cache_read_input_tokens" => 50}
    }

    assert Usage.add(ref, "anthropic", usage) == :ok
    assert Usage.add(ref, "anthropic", usage) == :ok

    assert Usage.to_map(ref) == %{
             "input_tokens" => 200,
             "output_tokens" => 40,
             "cache_creation_input_tokens" => 20,
             "cache_read_input_tokens" => 100
           }

    assert Usage.reports(ref) == 2

    assert Usage.run_attrs(ref) == %{
             input_tokens: 320,
             output_tokens: 40,
             cached_input_tokens: 100,
             cost_usd: nil
           }

    refute Map.has_key?(Usage.to_map(ref), "cached_input_tokens")
  end

  test "openai cached tokens come out of input" do
    ref = Usage.new()

    Usage.add(ref, "openai", %TokenUsage{
      input: 100,
      output: 0,
      raw: %{"input_tokens_details" => %{"cached_tokens" => 30}}
    })

    assert %{"input_tokens" => 70, "cache_read_input_tokens" => 30} = Usage.to_map(ref)
  end

  test "openai compatible prompt_tokens_details cached tokens come out of input" do
    ref = Usage.new()

    Usage.add(ref, "openai_compatible", %TokenUsage{
      input: 100,
      output: 0,
      raw: %{"prompt_tokens_details" => %{"cached_tokens" => 30}}
    })

    assert %{"input_tokens" => 70, "cache_read_input_tokens" => 30} = Usage.to_map(ref)
  end

  test "google cachedContentTokenCount comes out of input" do
    ref = Usage.new()

    Usage.add(ref, "google", %TokenUsage{
      input: 100,
      output: 0,
      raw: %{"cachedContentTokenCount" => 40}
    })

    assert %{"input_tokens" => 60, "cache_read_input_tokens" => 40} = Usage.to_map(ref)
  end

  test "google thoughtsTokenCount counts as output" do
    ref = Usage.new()

    Usage.add(ref, "google", %TokenUsage{
      input: 10,
      output: 100,
      raw: %{"thoughtsTokenCount" => 900}
    })

    assert %{"output_tokens" => 1000} = Usage.to_map(ref)
    assert %{output_tokens: 1000} = Usage.run_attrs(ref)
  end

  test "a non-usage value changes nothing" do
    ref = Usage.new()
    Usage.add(ref, "anthropic", %TokenUsage{input: 5, output: 1, raw: %{}})
    before = Usage.to_map(ref)

    assert Usage.add(ref, "anthropic", :not_usage) == :ok
    assert Usage.to_map(ref) == before
    assert Usage.reports(ref) == 1
  end

  test "a new counter is all zero" do
    map = Usage.to_map(Usage.new())

    assert map == %{
             "input_tokens" => 0,
             "output_tokens" => 0,
             "cache_creation_input_tokens" => 0,
             "cache_read_input_tokens" => 0
           }

    refute Map.has_key?(map, "cached_input_tokens")
    assert Usage.reports(Usage.new()) == 0
  end
end
