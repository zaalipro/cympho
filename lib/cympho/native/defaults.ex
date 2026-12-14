defmodule Cympho.Native.Defaults do
  @moduledoc "Company-wide limits for Native agents (companies.native_defaults)."

  alias Cympho.Companies.Company

  @fields [
    {:timeout_sec, 3600, 60, 3600},
    {:command_timeout_sec, 600, 10, 3600},
    {:command_output_chars, 30_000, 2_000, 100_000},
    {:provider_retries, 5, 0, 10},
    {:idle_release_sec, 300, 60, 3600},
    {:keep_recent_messages, 6, 2, 20}
  ]
  @debug_default false

  @descriptions %{
    timeout_sec: "Longest a Native run may take, in seconds (60-3600).",
    command_timeout_sec:
      "Longest one command may run, in seconds (10-3600, at most the run limit).",
    command_output_chars: "Command output kept for the model, in characters (2000-100000).",
    provider_retries: "Retries after a provider error such as 429 or 529 (0-10).",
    idle_release_sec:
      "Seconds an idle Native agent stays in memory before it is released (60-3600).",
    keep_recent_messages:
      "Recent messages kept word for word when a conversation is summarised (2-20).",
    debug_log: "Write redacted debug lines to the server log."
  }

  @keys Enum.map(@fields, &elem(&1, 0)) ++ [:debug_log]

  @spec schema() :: [Cympho.Adapters.Adapter.schema_entry()]
  def schema do
    integer_entries =
      for {key, default, _min, _max} <- @fields do
        %{
          key: key,
          type: :integer,
          required: false,
          default: default,
          description: @descriptions[key]
        }
      end

    integer_entries ++
      [
        %{
          key: :debug_log,
          type: :boolean,
          required: false,
          default: @debug_default,
          description: @descriptions[:debug_log]
        }
      ]
  end

  @spec effective(Company.t() | map() | nil) :: %{
          timeout_sec: pos_integer(),
          command_timeout_sec: pos_integer(),
          command_output_chars: pos_integer(),
          provider_retries: non_neg_integer(),
          idle_release_sec: pos_integer(),
          keep_recent_messages: pos_integer(),
          debug_log: boolean()
        }
  def effective(%Company{native_defaults: map}), do: effective(map)
  def effective(nil), do: effective(%{})

  def effective(map) when is_map(map) do
    integers =
      Map.new(@fields, fn {key, default, min, max} ->
        case fetch(map, key) do
          v when is_integer(v) and v >= min and v <= max -> {key, v}
          _ -> {key, default}
        end
      end)

    debug_log =
      case fetch(map, :debug_log) do
        v when is_boolean(v) -> v
        _ -> @debug_default
      end

    Map.put(integers, :debug_log, debug_log)
  end

  @spec validate(map()) :: :ok | {:error, String.t()}
  def validate(map) when is_map(map) do
    result =
      Enum.reduce_while(@fields, :ok, fn {key, _default, min, max}, :ok ->
        case fetch(map, key) do
          nil -> {:cont, :ok}
          v when is_integer(v) and v >= min and v <= max -> {:cont, :ok}
          _ -> {:halt, {:error, "#{key} must be between #{min} and #{max}."}}
        end
      end)

    with :ok <- result,
         :ok <- validate_debug_log(fetch(map, :debug_log)) do
      validate_command_timeout(effective(map))
    end
  end

  @spec to_stored(map()) :: map()
  def to_stored(map) when is_map(map) do
    for key <- @keys, v <- [fetch(map, key)], not is_nil(v), into: %{} do
      {Atom.to_string(key), v}
    end
  end

  @spec merge_overrides(map() | nil, map()) :: map()
  def merge_overrides(previous, submitted) when is_map(submitted) do
    cleared =
      for key <- @keys,
          Map.has_key?(submitted, key) or Map.has_key?(submitted, Atom.to_string(key)),
          is_nil(fetch(submitted, key)),
          do: Atom.to_string(key)

    previous
    |> Kernel.||(%{})
    |> to_stored()
    |> Map.drop(cleared)
    |> Map.merge(to_stored(submitted))
  end

  defp fetch(map, key), do: Map.get(map, Atom.to_string(key), Map.get(map, key))

  defp validate_debug_log(v) when is_nil(v) or is_boolean(v), do: :ok
  defp validate_debug_log(_), do: {:error, "debug_log must be true or false."}

  defp validate_command_timeout(%{command_timeout_sec: command, timeout_sec: total})
       when command > total,
       do: {:error, "command_timeout_sec must not exceed timeout_sec."}

  defp validate_command_timeout(_), do: :ok
end
