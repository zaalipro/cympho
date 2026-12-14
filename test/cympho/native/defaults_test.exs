defmodule Cympho.Native.DefaultsTest do
  use ExUnit.Case, async: true

  alias Cympho.Native.Defaults

  test "effective(nil) returns the defaults of 15.1" do
    assert Defaults.effective(nil) == %{
             timeout_sec: 3600,
             command_timeout_sec: 600,
             command_output_chars: 30_000,
             provider_retries: 5,
             idle_release_sec: 300,
             keep_recent_messages: 6,
             debug_log: false
           }
  end

  test "merge_overrides keeps omitted keys, removes nil keys and replaces submitted ones" do
    assert Defaults.merge_overrides(
             %{"timeout_sec" => 1800, "provider_retries" => 3},
             %{provider_retries: nil, debug_log: true}
           ) == %{"timeout_sec" => 1800, "debug_log" => true}
  end

  test "stored values override only their keys" do
    assert Defaults.effective(%{"timeout_sec" => 1800, "provider_retries" => 3}) ==
             %{Defaults.effective(nil) | timeout_sec: 1800, provider_retries: 3}
  end

  test "an out-of-range stored value keeps the default" do
    assert Defaults.effective(%{"timeout_sec" => 5}).timeout_sec == 3600
  end

  test "validate returns the range and consistency messages" do
    assert Defaults.validate(%{timeout_sec: 30}) ==
             {:error, "timeout_sec must be between 60 and 3600."}

    assert Defaults.validate(%{keep_recent_messages: 21}) ==
             {:error, "keep_recent_messages must be between 2 and 20."}

    assert Defaults.validate(%{"timeout_sec" => 120, "command_timeout_sec" => 600}) ==
             {:error, "command_timeout_sec must not exceed timeout_sec."}

    assert Defaults.validate(%{debug_log: "yes"}) ==
             {:error, "debug_log must be true or false."}
  end

  test "to_stored keeps known non-nil keys as strings" do
    assert Defaults.to_stored(%{timeout_sec: 900, debug_log: nil, other: 1}) ==
             %{"timeout_sec" => 900}
  end

  test "schema lists the seven fields in order" do
    assert Enum.map(Defaults.schema(), & &1.key) == [
             :timeout_sec,
             :command_timeout_sec,
             :command_output_chars,
             :provider_retries,
             :idle_release_sec,
             :keep_recent_messages,
             :debug_log
           ]
  end
end
