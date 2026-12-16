defmodule Cympho.Native.OptionsTest do
  use ExUnit.Case, async: true

  import Cympho.Native.Options

  describe "defaults and parsing" do
    test "from_config(nil) returns the defaults of 16.1" do
      assert from_config(nil) == defaults()

      assert defaults() == %{
               preset: "recommended",
               thinking: "medium",
               tools: ["files", "commands", "web"],
               summarize_at: 170_000,
               notebook: "agent",
               resume: true,
               todos: true,
               helpers: 3,
               max_steps: 200
             }
    end

    test "picking a preset applies its values" do
      options = from_params(%{"preset" => "max_quality"}, defaults())
      assert options.preset == "max_quality"
      assert options.thinking == "high"
      assert options.summarize_at == 300_000
      assert options.helpers == 4
      assert options.max_steps == 300
    end

    test "an unchanged preset keeps the edited values" do
      options = from_params(%{"preset" => "recommended", "helpers" => "1"}, defaults())
      assert options.preset == "recommended"
      assert options.helpers == 1
    end

    test "tools, resume and invalid steps are parsed" do
      assert from_params(%{"tools" => ["", "web"]}, defaults()).tools == ["web"]
      assert from_params(%{"resume" => "false"}, defaults()).resume == false
      assert from_params(%{"max_steps" => "25"}, defaults()).max_steps == 200
      assert from_params(%{"tools" => ["files", "mcp"]}, defaults()).tools == ["files"]
    end
  end

  describe "validate/1" do
    test "returns the message of 16.3 for each bad value" do
      cases = [
        {%{"thinking" => "max"},
         "Native option thinking must be one of auto, off, low, medium, high."},
        {%{"tools" => ["shell"]}, "Native option tools may contain only files, commands, web."},
        {%{"tools" => ["mcp"]}, "Native option tools may contain only files, commands, web."},
        {%{"summarize_at" => 10},
         "Native option summarize_at must be a multiple of 10000 between 50000 and 1000000."},
        {%{"summarize_at" => 55_000},
         "Native option summarize_at must be a multiple of 10000 between 50000 and 1000000."},
        {%{"summarize_at" => 1_010_000},
         "Native option summarize_at must be a multiple of 10000 between 50000 and 1000000."},
        {%{"notebook" => "team"}, "Native option notebook must be one of agent, company, off."},
        {%{"helpers" => 9}, "Native option helpers must be between 0 and 8."},
        {%{"max_steps" => 25},
         "Native option max_steps must be a multiple of 10 between 20 and 500."},
        {%{"preset" => "custom"},
         "Native option preset must be one of recommended, low_cost, max_quality."},
        {%{"resume" => "yes"}, "Native option resume must be true or false."},
        {%{"todos" => 1}, "Native option todos must be true or false."}
      ]

      for {native, message} <- cases do
        assert validate(native) == {:error, message}, inspect(native)
      end
    end

    test "boundary values and nil are valid" do
      for value <- [50_000, 170_000, 1_000_000] do
        assert validate(%{"summarize_at" => value}) == :ok
      end

      for value <- [0, 5, 8] do
        assert validate(%{"helpers" => value}) == :ok
      end

      assert validate(nil) == :ok
    end
  end

  describe "config and summary helpers" do
    test "reset_to_preset returns the preset values" do
      options = %{defaults() | preset: "low_cost", helpers: 2, tools: ["web"]}

      assert reset_to_preset(options) ==
               defaults() |> Map.merge(preset_values("low_cost")) |> Map.put(:preset, "low_cost")
    end

    test "labels, limits, changes and memory estimate" do
      assert preset_label("max_quality") == "Max quality"
      assert summarize_max(%{"context_window" => 400_000}) == 400_000

      assert summarize_limit(%{defaults() | summarize_at: 300_000}, %{
               "context_window" => 200_000
             }) == 200_000

      assert changes(defaults()) == []

      assert changes(%{defaults() | helpers: 1, notebook: "off"}) == [
               "Helpers at once: 1 (preset: 3)",
               "Notebook: off"
             ]

      assert memory_estimate_mb(defaults()) == 8
    end

    test "no stored window caps Summarise at to 256k's 250k (D9, R4, R5)" do
      assert default_context_window() == 256_000
      assert summarize_max(%{}) == 250_000
      assert summarize_max(%{"context_window" => nil}) == 250_000
      assert summarize_max(%{"context_window" => 256_000}) == 250_000
      assert summarize_limit(%{defaults() | summarize_at: 300_000}, %{}) == 250_000
      assert summarize_max(%{"context_window" => 2_000_000}) == 1_000_000
    end
  end

  describe "thinking levels (R27, R29)" do
    test "Provider default on every provider, Off only on Anthropic" do
      assert thinking_levels("anthropic") == ~w(auto off low medium high)

      for provider <- ["openai", "openai_compatible", "google", "", nil] do
        assert thinking_levels(provider) == ~w(auto low medium high), inspect(provider)
      end

      assert Enum.map(thinking_levels("anthropic"), &thinking_label/1) ==
               ["Provider default", "Off", "Low", "Medium", "High"]
    end

    test "auto is a stored value and shows as one change from the preset" do
      assert validate(%{"thinking" => "auto"}) == :ok
      assert from_config(%{"native" => %{"thinking" => "auto"}}).thinking == "auto"
      assert from_params(%{"thinking" => "auto"}, defaults()).thinking == "auto"

      assert changes(%{defaults() | thinking: "auto"}) == [
               "Thinking: Provider default (preset: Medium)"
             ]

      assert changes(%{defaults() | thinking: "high"}) == ["Thinking: High (preset: Medium)"]
    end
  end
end
