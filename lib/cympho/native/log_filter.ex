defmodule Cympho.Native.LogFilter do
  @moduledoc """
  Primary logger filter that removes run secrets and key query parameters from
  every log event (including sagents and LangChain lines) before any handler.
  """

  alias Cympho.Native.Broker
  alias Cympho.Secrets.Redaction

  @spec install() :: :ok
  def install do
    case :logger.add_primary_filter(:cympho_native_redaction, {&__MODULE__.filter/2, []}) do
      :ok -> :ok
      {:error, {:already_exist, _}} -> :ok
    end
  end

  # An OTP filter must return the whole event (or :stop/:ignore) and must not
  # raise, or OTP removes it.
  @spec filter(:logger.log_event(), term()) :: :logger.log_event()
  def filter(event, _extra) do
    try do
      case event do
        %{msg: {:string, chardata}} ->
          %{event | msg: {:string, clean(IO.chardata_to_string(chardata))}}

        %{msg: {:report, report}} ->
          %{event | msg: {:report, clean_term(report)}}

        %{msg: {format, args}} when is_list(args) ->
          %{event | msg: {:string, clean(IO.chardata_to_string(:io_lib.format(format, args)))}}

        _ ->
          event
      end
    rescue
      _ -> %{event | msg: {:string, "[log line dropped by native redaction]"}}
    catch
      _, _ -> %{event | msg: {:string, "[log line dropped by native redaction]"}}
    end
  end

  defp clean(s) do
    s
    |> Redaction.redact(Broker.active_secrets())
    |> Redaction.redact_credentials()
    |> then(&Regex.replace(~r/([?&]key=)[^&\s"']+/, &1, "\\1[REDACTED]"))
  end

  defp clean_term(value) when is_binary(value), do: clean(value)

  defp clean_term(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&clean_term/1) |> List.to_tuple()

  defp clean_term([head | tail]), do: [clean_term(head) | clean_term(tail)]

  defp clean_term(value) when is_struct(value),
    do: :maps.map(fn _key, nested -> clean_term(nested) end, value)

  defp clean_term(value) when is_map(value),
    do: Map.new(value, fn {key, nested} -> {clean_term(key), clean_term(nested)} end)

  defp clean_term(value), do: value
end
