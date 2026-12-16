defmodule Cympho.Native.ModelsTest do
  use ExUnit.Case, async: false

  alias Cympho.Native.{Broker, Defaults, Models, Options, Run}

  defp run(provider, model, thinking \\ "medium") do
    %Run{
      company_id: Ecto.UUID.generate(),
      agent_id: Ecto.UUID.generate(),
      issue_id: Ecto.UUID.generate(),
      provider: provider,
      model: model,
      endpoint:
        if(provider == "openai_compatible", do: "https://api.llmotions.com/v1/chat/completions"),
      options: %{Options.defaults() | thinking: thinking},
      defaults: Defaults.effective(nil),
      deadline_at: System.monotonic_time(:millisecond) + 60_000,
      usage: Cympho.Native.Usage.new()
    }
  end

  test "anthropic model" do
    model = Models.build(run("anthropic", "claude-opus-5-5"), "k")

    assert model.max_tokens == 32_000
    assert model.cache_control == %{"type" => "ephemeral"}
    assert model.thinking == %{"type" => "adaptive"}
    assert model.output_config == %{"effort" => "medium"}
    assert model.stream == false
    assert model.receive_timeout == 600_000
    assert model.retry_count == 0
    assert model.api_key == "k"
  end

  test "anthropic thinking off and the off note" do
    assert Models.anthropic_thinking("claude-opus-5-5", "off") ==
             %{thinking: %{"type" => "adaptive"}, output_config: %{"effort" => "low"}}

    assert Models.anthropic_thinking("claude-sonnet-5-5", "off") ==
             %{thinking: %{"type" => "between_tools"}, output_config: %{"effort" => "low"}}

    assert Models.anthropic_thinking("claude-haiku-5-5", "off") ==
             %{thinking: %{"type" => "disabled"}}

    assert Models.off_note("anthropic", "claude-opus-5-5") ==
             "This model cannot turn thinking off; Off uses its lowest setting."

    assert Models.off_note("anthropic", "claude-haiku-5-5") == nil
  end

  test "openai, compatible and google models" do
    r = run("openai", "gpt-5.4-mini")
    model = Models.build(r, "k")
    assert model.include == ["reasoning.encrypted_content"]
    assert model.prompt_cache_key == Run.server_id(r)
    assert Models.build(run("openai", "gpt-5.4-mini", "off"), "k").reasoning == nil

    assert Models.build(run("openai_compatible", "m"), "k").api_key == "k"
    assert Models.build(run("google", "gemini-3-pro"), "k").api_key == "k"
    assert Models.build(run("anthropic", "claude-opus-5-5"), nil).api_key == nil
  end

  test "auto sends no thinking keys on anthropic and openai" do
    assert Models.anthropic_thinking("claude-opus-5-5", "auto") == %{}
    assert Models.openai_reasoning("auto") == %{}

    model = Models.build(run("anthropic", "claude-opus-5-5", "auto"), "k")
    assert model.thinking == nil
    assert model.output_config == nil
    assert Models.build(run("openai", "gpt-5.4-mini", "auto"), "k").reasoning == nil
  end

  test "compatible and google send the level for low, medium and high only" do
    for level <- ["low", "medium", "high"] do
      assert Models.build(run("openai_compatible", "m", level), "k").reasoning_effort == level

      assert Models.build(run("google", "gemini-3-pro", level), "k").thinking_config ==
               %{"thinkingLevel" => level}
    end

    for level <- ["auto", "off"] do
      assert Models.build(run("openai_compatible", "m", level), "k").reasoning_effort == nil
      assert Models.build(run("google", "gemini-3-pro", level), "k").thinking_config == nil
    end
  end

  test "search tools" do
    assert Models.search_tools("anthropic") == []
    assert Models.search_tools("openai_compatible") == []
    assert [%{name: "web_search_preview"}] = Models.search_tools("openai")
  end

  test "retry options record the main provider response" do
    r = run("anthropic", "claude-opus-5-5")
    id = Run.server_id(r)
    {:ok, owner} = Broker.open(r, self())
    on_exit(fn -> Broker.close(id, owner) end)

    opts = Models.retry_opts(5, {id, :main})
    retry = Keyword.get(opts, :retry)
    req = Req.new()

    assert Keyword.get(opts, :max_retries) == 5
    assert Keyword.get(opts, :redirect) == false
    assert Keyword.get(opts, :retry_delay).(3) == 8_000
    assert Models.retry_delay(0) == 1_000
    assert Models.retry_delay(10) == 60_000

    assert retry.(req, %Req.Response{status: 529})
    assert Broker.last_provider_response(id) == {:status, 529}
    refute retry.(req, %Req.Response{status: 400})
    refute retry.(req, %Req.Response{status: 401})
    assert retry.(req, %Req.TransportError{reason: :closed})

    retry.(req, %Req.Response{status: 529})
    helper = Keyword.get(Models.retry_opts(5, {id, :helper}), :retry)
    refute helper.(req, %Req.Response{status: 200})
    assert Broker.last_provider_response(id) == {:status, 529}

    refute retry.(req, %Req.Response{status: 200})
    assert Broker.last_provider_response(id) == {:status, 200}

    :ok = Broker.revoke(id, owner)
    refute retry.(req, %Req.Response{status: 529})
  end
end
