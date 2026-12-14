defmodule Cympho.Native.Options do
  @moduledoc "Per-agent Native options: defaults, presets, parsing, validation and summary lines."

  @type t :: %{
          preset: String.t(),
          thinking: String.t(),
          tools: [String.t()],
          summarize_at: pos_integer(),
          notebook: String.t(),
          resume: boolean(),
          todos: boolean(),
          helpers: 0..8,
          max_steps: pos_integer()
        }

  @tools ["files", "commands", "web"]
  @thinking ["off", "low", "medium", "high"]
  @notebook ["agent", "company", "off"]
  @presets %{
    "recommended" => %{thinking: "medium", summarize_at: 170_000, helpers: 3, max_steps: 200},
    "low_cost" => %{thinking: "low", summarize_at: 100_000, helpers: 1, max_steps: 120},
    "max_quality" => %{thinking: "high", summarize_at: 300_000, helpers: 4, max_steps: 300}
  }

  @keys [
    :preset,
    :thinking,
    :tools,
    :summarize_at,
    :notebook,
    :resume,
    :todos,
    :helpers,
    :max_steps
  ]

  @messages %{
    preset: "Native option preset must be one of recommended, low_cost, max_quality.",
    thinking: "Native option thinking must be one of off, low, medium, high.",
    tools: "Native option tools may contain only files, commands, web.",
    summarize_at:
      "Native option summarize_at must be a multiple of 10000 between 50000 and 1000000.",
    notebook: "Native option notebook must be one of agent, company, off.",
    resume: "Native option resume must be true or false.",
    todos: "Native option todos must be true or false.",
    helpers: "Native option helpers must be between 0 and 8.",
    max_steps: "Native option max_steps must be a multiple of 10 between 20 and 500."
  }

  @spec defaults() :: t()
  def defaults do
    %{
      preset: "recommended",
      thinking: "medium",
      tools: @tools,
      summarize_at: 170_000,
      notebook: "agent",
      resume: true,
      todos: true,
      helpers: 3,
      max_steps: 200
    }
  end

  @spec presets() :: [%{id: String.t(), label: String.t(), sub: String.t()}]
  def presets do
    [
      %{id: "recommended", label: "Recommended", sub: "The best result for the cost"},
      %{id: "low_cost", label: "Low cost", sub: "Less thinking, fewer helpers"},
      %{id: "max_quality", label: "Max quality", sub: "Deep thinking, more helpers"}
    ]
  end

  @spec preset_values(String.t()) ::
          %{
            thinking: String.t(),
            summarize_at: pos_integer(),
            helpers: 0..8,
            max_steps: pos_integer()
          }
          | nil
  def preset_values(id), do: Map.get(@presets, id)

  @spec preset_label(String.t()) :: String.t()
  def preset_label(id) do
    case Enum.find(presets(), &(&1.id == id)) do
      %{label: label} -> label
      nil -> "Recommended"
    end
  end

  @spec thinking_options() :: [%{id: String.t(), label: String.t(), sub: String.t()}]
  def thinking_options do
    [
      %{id: "off", label: "Off", sub: "Fastest; weaker on multi-step work"},
      %{id: "low", label: "Low", sub: "A short think; fine for routine changes"},
      %{id: "medium", label: "Medium", sub: "Best trade-off for multi-step coding"},
      %{id: "high", label: "High", sub: "Deep reasoning; slower and costs more"}
    ]
  end

  @spec from_config(map() | nil) :: t()
  def from_config(config) do
    native =
      case config do
        %{"native" => %{} = native} -> native
        _ -> %{}
      end

    Map.new(defaults(), fn {key, default} ->
      value = Map.get(native, Atom.to_string(key))
      {key, if(valid?(key, value), do: value, else: default)}
    end)
  end

  @spec to_config(t()) :: map()
  def to_config(options) do
    Map.new(@keys, fn key -> {Atom.to_string(key), Map.fetch!(options, key)} end)
  end

  @spec from_params(map() | nil, t()) :: t()
  def from_params(nil, previous), do: previous

  def from_params(params, previous) do
    parsed =
      Map.new(previous, fn {key, old} ->
        name = Atom.to_string(key)

        if Map.has_key?(params, name) do
          {key, parse_param(key, params[name], old)}
        else
          {key, old}
        end
      end)

    new_preset = params["preset"]

    case preset_values(new_preset) do
      %{} = values when new_preset != previous.preset ->
        parsed |> Map.merge(values) |> Map.put(:preset, new_preset)

      _ ->
        parsed
    end
  end

  defp parse_param(:tools, value, _old) when is_list(value),
    do: Enum.filter(@tools, &(&1 in value))

  defp parse_param(:tools, _value, old), do: old

  defp parse_param(key, value, _old) when key in [:resume, :todos], do: value == "true"

  defp parse_param(key, value, old) when key in [:summarize_at, :helpers, :max_steps] do
    with true <- is_binary(value),
         {int, ""} <- Integer.parse(String.trim(value)),
         true <- valid?(key, int) do
      int
    else
      _ -> old
    end
  end

  defp parse_param(key, value, old), do: if(valid?(key, value), do: value, else: old)

  @spec validate(map() | nil) :: :ok | {:error, String.t()}
  def validate(nil), do: :ok

  def validate(native) when is_map(native) do
    Enum.find_value(@keys, :ok, fn key ->
      case Map.fetch(native, Atom.to_string(key)) do
        {:ok, value} -> if valid?(key, value), do: nil, else: {:error, @messages[key]}
        :error -> nil
      end
    end)
  end

  def validate(_native), do: {:error, "Native options must be a map."}

  @spec reset_to_preset(t()) :: t()
  def reset_to_preset(options) do
    defaults()
    |> Map.merge(preset_values(options.preset) || %{})
    |> Map.put(:preset, options.preset)
  end

  @spec effective_profile(map(), map() | nil, map() | nil, boolean()) :: %{
          optional(String.t()) => term()
        }
  def effective_profile(profile_config, saved_config, native_params, profile_changed?) do
    if profile_config["provider"] == "openai_compatible" do
      Enum.reduce(["endpoint", "model"], profile_config, fn key, acc ->
        typed = trimmed(native_params && native_params[key])
        saved = if profile_changed?, do: nil, else: trimmed(saved_config && saved_config[key])

        case typed || saved do
          nil -> Map.delete(acc, key)
          value -> Map.put(acc, key, value)
        end
      end)
    else
      profile_config
    end
  end

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trimmed(_value), do: nil

  @spec put_config(map(), String.t(), t(), map()) :: map()
  def put_config(config, "native", options, effective_profile) do
    config = Map.put(config, "native", to_config(options))

    if effective_profile["provider"] == "openai_compatible" do
      Map.merge(config, Map.take(effective_profile, ["endpoint", "model"]))
    else
      config
    end
  end

  def put_config(config, _adapter, _options, _effective_profile), do: config

  @spec summarize_max(map()) :: pos_integer()
  def summarize_max(config) do
    max = min(1_000_000, config["context_window"] || 1_000_000)
    div(max, 10_000) * 10_000
  end

  @spec summarize_limit(t(), map()) :: pos_integer()
  def summarize_limit(options, config), do: min(options.summarize_at, summarize_max(config))

  @spec changes(t()) :: [String.t()]
  def changes(options) do
    preset = preset_values(options.preset) || preset_values("recommended")

    [
      {options.thinking != preset.thinking,
       "Thinking: #{options.thinking} (preset: #{preset.thinking})"},
      {options.summarize_at != preset.summarize_at,
       "Summarise at: #{options.summarize_at} tokens (preset: #{preset.summarize_at})"},
      {options.helpers != preset.helpers,
       "Helpers at once: #{options.helpers} (preset: #{preset.helpers})"},
      {options.max_steps != preset.max_steps,
       "Steps per run: #{options.max_steps} (preset: #{preset.max_steps})"},
      {options.tools != @tools, tools_line(options.tools)},
      {options.notebook == "company", "Notebook: whole company"},
      {options.notebook == "off", "Notebook: off"},
      {options.resume != true, "Resume runs: off"},
      {options.todos != true, "To-do list: off"}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp tools_line([]), do: "Tools: none"
  defp tools_line(tools), do: "Tools: " <> Enum.join(tools, ", ")

  @spec memory_estimate_mb(t()) :: pos_integer()
  def memory_estimate_mb(options), do: 2 * (1 + options.helpers)

  defp valid?(:preset, v), do: Map.has_key?(@presets, v)
  defp valid?(:thinking, v), do: v in @thinking
  defp valid?(:tools, v), do: is_list(v) and Enum.all?(v, &(&1 in @tools))

  defp valid?(:summarize_at, v),
    do: is_integer(v) and v in 50_000..1_000_000 and rem(v, 10_000) == 0

  defp valid?(:notebook, v), do: v in @notebook
  defp valid?(key, v) when key in [:resume, :todos], do: is_boolean(v)
  defp valid?(:helpers, v), do: is_integer(v) and v in 0..8
  defp valid?(:max_steps, v), do: is_integer(v) and v in 20..500 and rem(v, 10) == 0
end
