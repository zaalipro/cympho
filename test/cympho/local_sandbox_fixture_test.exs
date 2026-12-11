defmodule Cympho.LocalSandboxFixtureTest do
  # Runs on every system: what can be proven about Cympho.LocalSandboxFixture without Linux.
  # async: false because tool_root!/1 changes the VM-wide :local_sandbox_tool_roots.
  use ExUnit.Case, async: false

  import Cympho.LocalSandboxFixture

  alias Cympho.AdapterSessions
  alias Cympho.Adapters.{Bubblewrap, LocalSandbox}
  alias Cympho.Workspace

  test "parse_stat/1 reads state, ppid and start time after the last \") \"" do
    sample =
      "4242 (beam.smp) S 4100 4242 4100 0 -1 4194560 12345 0 0 0 100 50 0 0 20 0 30 0 " <>
        "987654 1234567890 54321 18446744073709551615\n"

    assert parse_stat(sample) == %{state: "S", ppid: 4100, starttime: 987_654}

    for comm <- ["a) b", "x ) (y) ) z", "space name", "((", ") ", "0) Z 1 2"] do
      line = "77 (#{comm}) Z 12 " <> Enum.join(List.duplicate("0", 17), " ") <> " 555 7 8\n"
      assert parse_stat(line) == %{state: "Z", ppid: 12, starttime: 555}, comm
    end
  end

  test "gone?/1 needs Linux and calls a missing or replaced process gone" do
    assert gone?([])
    assert gone?(%{tree: []})
    beam = String.to_integer(System.pid())

    if linux?() do
      %{starttime: start} = parse_stat(File.read!("/proc/self/stat"))
      refute gone?({beam, start})
      refute gone?(%{program: {beam, start}, tree: [{beam, start}]})
      assert gone?({beam, start + 1})
      assert gone?({4_194_304, start})
    else
      assert_raise ArgumentError, fn -> gone?({beam, 0}) end
      assert_raise ArgumentError, fn -> host_identity!(self(), "/bin/sh") end
      assert_raise ArgumentError, fn -> host_controls!(Workspace.workspace_path("iso")) end
      assert_raise ArgumentError, fn -> denied_bwrap!() end
    end
  end

  test "stand_in!/3, bound_workspace!/1 and tool_root!/1 create what they say and clean up" do
    previous = Application.fetch_env(:cympho, :local_sandbox_tool_roots)
    {:ok, box} = Agent.start(fn -> [] end)

    # Registered first, so it runs after the fixture's own on_exit callbacks.
    on_exit(fn ->
      paths = Agent.get(box, & &1)
      Agent.stop(box)
      for path <- paths, do: refute(File.exists?(path), "#{path} was left behind")
      assert Application.fetch_env(:cympho, :local_sandbox_tool_roots) == previous
    end)

    id = Ecto.UUID.generate()
    workspace = bound_workspace!(id)
    assert workspace == Workspace.workspace_path(id)
    assert File.dir?(workspace)

    body = ~S(printf '%s' "$1")
    script = stand_in!(workspace, "iso-echo", body)
    assert script == Path.join(workspace, "iso-echo")
    assert File.read!(script) == "#!/bin/sh\n" <> body <> "\n"
    assert Bitwise.band(File.stat!(script).mode, 0o777) == 0o755
    assert {"hello", 0} = System.cmd(script, ["hello"])

    root = tool_root!([{"iso-tool", "exit 0"}])
    assert Application.get_env(:cympho, :local_sandbox_tool_roots) == [root]
    assert {:ok, ^root} = Bubblewrap.realpath(root)
    assert LocalSandbox.find_executable("iso-tool") == Path.join(root, "iso-tool")

    Agent.update(box, fn _paths -> [workspace, root] end)
  end

  test "bound_workspace!/1 refuses a leaf that already exists and leaves it alone" do
    id = Ecto.UUID.generate()
    path = Workspace.workspace_path(id)
    File.mkdir_p!(path)
    marker = Path.join(path, "keep-me")
    File.write!(marker, "keep")

    # Registered first so it runs after any cleanup the refused call registered:
    # a wrongly registered callback would already have removed the leaf here.
    on_exit(fn ->
      try do
        assert File.read!(marker) == "keep",
               "a cleanup registered for a refused leaf removed the pre-existing directory"
      after
        File.rm_rf!(path)
      end
    end)

    assert_raise File.Error, fn -> bound_workspace!(id) end
    assert File.read!(marker) == "keep"

    assert_raise ArgumentError, fn -> bound_workspace!("") end
    assert_raise ArgumentError, fn -> bound_workspace!("..") end
    assert_raise ArgumentError, fn -> bound_workspace!("a/b") end
  end

  test "collect_session keeps unexpected session tuples in order for the transcript assertion" do
    session_id = "iso-collect-session-#{System.unique_integer([:positive])}"
    target = self()
    session_cleanup!(session_id)

    AdapterSessions.spawn_registered(session_id, [], fn ->
      send(target, {:setup_output, session_id, "diagnostic"})
      send(target, {:session_started, session_id})
      send(target, {:turn_progress, session_id, %{bytes: 3, chunks: 1}, "extra text"})
      send(target, {:turn_ended_with_error, session_id, :local_isolation_unavailable})
      send(target, {:setup_output, session_id, "late diagnostic"})
    end)

    messages = collect_session(session_id, 10_000)

    assert messages == [
             {:setup_output, session_id, "diagnostic"},
             {:session_started, session_id},
             {:turn_progress, session_id, %{bytes: 3, chunks: 1}, "extra text"},
             {:turn_ended_with_error, session_id, :local_isolation_unavailable},
             {:setup_output, session_id, "late diagnostic"}
           ]

    assert_raise ExUnit.AssertionError, fn ->
      assert_refusal_transcript!(messages, session_id, :denied)
    end

    assert :ok =
             assert_refusal_transcript!(
               [{:turn_ended_with_error, session_id, :local_isolation_unavailable}],
               session_id,
               :missing
             )
  end

  test "parse_probe/1 reads an exec-time PWD value ending in 0 as one record" do
    value = "/tmp/cympho/workspaces/issue-1234567890abc0"
    report = parse_probe(canned_probe_output("PWD=" <> value <> <<0>>))
    assert report["pwd_env"] == value
    assert report["pwd_env_records"] == 1
  end

  test "parse_probe/1 keeps a missing or doubled PWD for assert_contained to reject" do
    controls = canned_controls()

    missing = parse_probe(canned_probe_output(""))
    assert missing["pwd_env"] == nil
    assert missing["pwd_env_records"] == 0

    assert_raise ExUnit.AssertionError, ~r/exactly one exec-time PWD record, got 0/, fn ->
      assert_contained(missing, controls, [])
    end

    doubled =
      parse_probe(
        canned_probe_output("PWD=/tmp/iso-canned" <> <<0>> <> "PWD=/tmp/iso-canned" <> <<0>>)
      )

    assert doubled["pwd_env"] == nil
    assert doubled["pwd_env_records"] == 2

    assert_raise ExUnit.AssertionError, ~r/exactly one exec-time PWD record, got 2/, fn ->
      assert_contained(doubled, controls, [])
    end
  end

  test "parse_probe/1 keeps an absent, empty and listed managed root apart" do
    listed = parse_probe(canned_probe_output("PWD=/tmp/iso-canned" <> <<0>>))
    assert listed["managed"] == ["iso-canned"]
    assert listed["managed_ok"]
    refute listed["managed_absent"]

    absent = parse_probe(canned_probe_output("PWD=/tmp/iso-canned" <> <<0>>, absent: true))
    assert absent["managed"] == []
    refute absent["managed_ok"]
    assert absent["managed_absent"]

    empty = parse_probe(canned_probe_output("PWD=/tmp/iso-canned" <> <<0>>, managed: []))
    assert empty["managed"] == []
    assert empty["managed_ok"]
    refute empty["managed_absent"]
  end

  test "assert_contained/3 under managed: :absent needs the root itself gone" do
    controls = canned_controls()
    one = "PWD=/tmp/iso-canned" <> <<0>>

    # The canned root is already absent, but the namespace check reads this
    # server's /proc entry and runs last, so the full assertion passes only on
    # Linux; off Linux the absent report must reach that check while an empty
    # listed root fails on the managed root itself.
    if linux?() do
      assert :ok =
               assert_contained(parse_probe(canned_probe_output(one, absent: true)), controls,
                 managed: :absent
               )
    else
      assert_raise ExUnit.AssertionError, ~r/host_pidns/, fn ->
        assert_contained(parse_probe(canned_probe_output(one, absent: true)), controls,
          managed: :absent
        )
      end
    end

    assert_raise ExUnit.AssertionError, ~r/managed root exists inside/, fn ->
      assert_contained(parse_probe(canned_probe_output(one, managed: [])), controls,
        managed: :absent
      )
    end
  end

  test "assert_contained/3 needs no value for a merely allowlisted name and rejects a failed requested comparison" do
    controls = canned_controls()
    one = "PWD=/tmp/iso-canned" <> <<0>>
    only = parse_probe(canned_probe_output(one, allowlisted: "ISO_ALLOWLISTED"))

    # A merely allowlisted name needs no value comparison; the full assertion
    # passes for it only where the namespace check can read /proc. The same
    # name fails as its own comparison everywhere, naming the variable.
    if linux?() do
      assert :ok = assert_contained(only, controls, env: ["ISO_ALLOWLISTED"])
    else
      assert_raise ExUnit.AssertionError, ~r/host_pidns/, fn ->
        assert_contained(only, controls, env: ["ISO_ALLOWLISTED"])
      end
    end

    failed =
      parse_probe(
        canned_probe_output(one,
          allowlisted: "ISO_ALLOWLISTED",
          checks: %{"ISO_ALLOWLISTED" => "0"}
        )
      )

    assert_raise ExUnit.AssertionError, ~r/environment variable ISO_ALLOWLISTED/, fn ->
      assert_contained(failed, controls, env: ["ISO_ALLOWLISTED"], values: ["ISO_ALLOWLISTED"])
    end
  end

  test "assert_contained/3 needs exactly the requested comparisons plus PATH" do
    controls = canned_controls()
    one = "PWD=/tmp/iso-canned" <> <<0>>
    only_path = parse_probe(canned_probe_output(one))

    # A requested comparison the report dropped fails by name.
    assert_raise ExUnit.AssertionError, ~r/ISO_REQUESTED/, fn ->
      assert_contained(only_path, controls, values: ["ISO_REQUESTED"])
    end

    # A comparison nobody requested fails by name, even when it is true.
    extra = parse_probe(canned_probe_output(one, checks: %{"ISO_EXTRA" => "1"}))

    assert_raise ExUnit.AssertionError, ~r/ISO_EXTRA/, fn ->
      assert_contained(extra, controls, [])
    end
  end

  test "assert_contained/3 judges a claimed stdin kind and ignores an unclaimed one" do
    controls = canned_controls()
    one = "PWD=/tmp/iso-canned" <> <<0>>
    # Hex modes as stat -Lc %f reports them: a regular file, and a FIFO.
    regular = parse_probe(canned_probe_output(one, stdin_kind: "81a4"))
    fifo = parse_probe(canned_probe_output(one, stdin_kind: "11a4"))
    unobserved = parse_probe(canned_probe_output(one, stdin_kind: "unavailable"))
    absent = parse_probe(canned_probe_output(one))

    # Claimed outcomes that hold reach the namespace check at the end (only
    # readable on Linux); claimed outcomes that do not hold fail on stdin.
    for {report, claim} <- [{regular, true}, {fifo, false}] do
      if linux?() do
        assert :ok = assert_contained(report, controls, stdin_file?: claim)
      else
        assert_raise ExUnit.AssertionError, ~r/host_pidns/, fn ->
          assert_contained(report, controls, stdin_file?: claim)
        end
      end
    end

    # No claim at all: even a regular file passes the stdin check.
    if linux?() do
      assert :ok = assert_contained(regular, controls, [])
    else
      assert_raise ExUnit.AssertionError, ~r/host_pidns/, fn ->
        assert_contained(regular, controls, [])
      end
    end

    assert_raise ExUnit.AssertionError, ~r/regular file/, fn ->
      assert_contained(regular, controls, stdin_file?: false)
    end

    assert_raise ExUnit.AssertionError, ~r/regular file/, fn ->
      assert_contained(fifo, controls, stdin_file?: true)
    end

    assert_raise ExUnit.AssertionError, ~r/no stdin kind/, fn ->
      assert_contained(absent, controls, stdin_file?: false)
    end

    assert_raise ExUnit.AssertionError, ~r/could not be observed/, fn ->
      assert_contained(unobserved, controls, stdin_file?: true)
    end
  end

  test "probe_script/4 observes the stdin kind before reading in every mode" do
    controls =
      Map.put(canned_controls(), :paths, %{
        cookie: "/host-home/.erlang.cookie",
        tenant: "/host-home/iso-tenant-secret"
      })

    for stdin <- [:none, :line, :all] do
      script = probe_script(controls, stdin, [], "/usr/bin:/bin")
      kind = :binary.match(script, "iso_stdin_kind=$(stat")
      assert kind != :nomatch, "#{stdin} does not report a stdin kind"

      read_at =
        case stdin do
          :line -> :binary.match(script, "IFS= read -r iso_in")
          :all -> :binary.match(script, "iso_in=$(od")
          :none -> :nomatch
        end

      if read_at != :nomatch do
        assert elem(kind, 0) < elem(read_at, 0),
               "#{stdin} reads stdin before observing its kind"
      end
    end
  end

  test "await_terminal/2 stops at the terminal and finish_session/3 waits and drains" do
    session_id = "iso-await-session-#{System.unique_integer([:positive])}"
    target = self()
    session_cleanup!(session_id)

    AdapterSessions.spawn_registered(session_id, [], fn ->
      send(target, {:session_started, session_id})
      send(target, {:turn_ended_with_error, session_id, :done})
      Process.sleep(300)
      send(target, {:setup_output, session_id, "late diagnostic"})
    end)

    messages = await_terminal(session_id, 10_000)

    assert messages == [
             {:session_started, session_id},
             {:turn_ended_with_error, session_id, :done}
           ]

    # The worker sleeps after its terminal, so a collector that waited for
    # its exit would not have returned yet; the owner is still there.
    assert {:ok, _worker} = AdapterSessions.owner(session_id)

    complete = finish_session(session_id, messages, 10_000)

    assert complete ==
             messages ++ [{:setup_output, session_id, "late diagnostic"}]
  end

  test "turn_terminal!/2 returns the one terminal of a well-formed transcript" do
    session_id = "iso-terminal-session"

    messages = [
      {:session_started, session_id},
      {:turn_progress, session_id, %{bytes: 3, chunks: 1}},
      {:turn_completed, session_id, %{result: "done"}}
    ]

    assert {:turn_completed, ^session_id, %{result: "done"}} =
             turn_terminal!(messages, session_id)

    billed = [
      {:session_started, session_id},
      {:turn_ended_with_error, session_id, :boom, %{input_tokens: 1}}
    ]

    assert {:turn_ended_with_error, ^session_id, :boom, %{input_tokens: 1}} =
             turn_terminal!(billed, session_id)
  end

  test "turn_terminal!/2 rejects malformed transcripts with assertion failures" do
    session_id = "iso-terminal-session"
    started = {:session_started, session_id}
    progress = {:turn_progress, session_id, %{bytes: 3, chunks: 1}}
    terminal = {:turn_completed, session_id, %{}}

    bad = [
      [{:turn_progress, session_id, %{bytes: 3, chunks: 1}}, terminal],
      [started, {:turn_progress, session_id, %{bytes: 3, chunks: 1, extra: 1}}, terminal],
      [started, {:turn_progress, session_id, %{bytes: "3", chunks: 1}}, terminal],
      [started, terminal, {:turn_ended_with_error, session_id, :again}],
      [started],
      []
    ]

    for messages <- bad do
      assert_raise ExUnit.AssertionError, fn -> turn_terminal!(messages, session_id) end
    end

    assert progress == {:turn_progress, session_id, %{bytes: 3, chunks: 1}}
  end

  test "codex_agent_line/1 and process_answer/2 print valid JSON under /bin/sh" do
    {out, 0} = System.cmd("/bin/sh", ["-c", codex_agent_line(sh_quote("iso done"))])

    assert Jason.decode!(String.trim(out)) == %{
             "type" => "item.completed",
             "item" => %{"type" => "agent_message", "text" => "iso done"}
           }

    {out, 0} = System.cmd("/bin/sh", ["-c", process_answer(:codex, sh_quote("iso done"))])
    [first, second] = String.split(String.trim(out), "\n")

    assert Jason.decode!(first) == %{
             "type" => "item.completed",
             "item" => %{"type" => "agent_message", "text" => "iso done"}
           }

    assert Jason.decode!(second) == %{
             "type" => "turn.completed",
             "usage" => %{
               "input_tokens" => 3,
               "cached_input_tokens" => 0,
               "output_tokens" => 2
             }
           }

    {out, 0} = System.cmd("/bin/sh", ["-c", process_answer(:argv, sh_quote("iso done"))])
    assert Jason.decode!(String.trim(out)) == %{"result" => "iso done"}
  end

  test "cursor_prompt_line/1 and /2 accept the right prompt and exit 96 on a wrong one" do
    assert {"", 0} =
             System.cmd("/bin/sh", ["-c", cursor_prompt_line(:argv), "sh", "-p", "iso prompt"])

    assert {"", 96} =
             System.cmd("/bin/sh", ["-c", cursor_prompt_line(:argv), "sh", "-p", "other prompt"])

    assert {"", 0} =
             System.cmd("/bin/sh", [
               "-c",
               cursor_prompt_line(:argv, "custom prompt"),
               "sh",
               "-p",
               "custom prompt"
             ])

    # Fed through a port, not a pipeline: in a pipeline the read runs in a
    # subshell and the variable it sets never reaches the comparison.
    stdin_status = fn line ->
      port =
        Port.open({:spawn_executable, "/bin/sh"}, [
          :binary,
          :exit_status,
          args: ["-c", cursor_prompt_line(:stdin)]
        ])

      Port.command(port, line)

      receive do
        {^port, {:exit_status, status}} -> status
      after
        5_000 -> flunk("the stdin prompt check did not exit")
      end
    end

    assert stdin_status.("iso prompt\n") == 0
    assert stdin_status.("other prompt\n") == 96

    assert_raise ArgumentError, fn -> cursor_prompt_line(:bogus) end
  end

  test "probe_script/4 rejects env_pairs that are not name/value pairs" do
    controls = canned_controls()

    assert_raise ArgumentError, fn ->
      probe_script(controls, :none, [:malformed], "/usr/bin:/bin")
    end

    assert_raise ArgumentError, fn ->
      probe_script(controls, :none, %{}, "/usr/bin:/bin")
    end

    assert_raise ArgumentError, fn ->
      probe_script(controls, :none, [{"ISO_OK", 1}], "/usr/bin:/bin")
    end
  end

  defp linux?, do: :os.type() == {:unix, :linux}

  defp canned_controls do
    %{
      workspace: "/tmp/iso-canned",
      paths: %{},
      env: {"CYMPHO_ISO_SERVICE_SECRET", "iso-service-secret"},
      server: {System.pid(), "BINDIR"}
    }
  end

  # Builds one canned report line in the probe's hex encoding. `pwd_records`
  # is the raw NUL-terminated record bytes the grep pipeline would report;
  # `opts` may carry allowlisted (an extra environment name with no env_check),
  # checks (extra env_checks name to hex flag), managed (the names its decoded
  # listing holds, default ["iso-canned"]), absent (true makes the managed
  # listing carry rc=absent and no names) and stdin_kind (the decoded kind
  # string; omitted from the report unless given).
  defp canned_probe_output(pwd_records, opts \\ []) do
    hex = fn value -> Base.encode16(value, case: :lower) end

    listing = fn names ->
      hex.(Enum.join(names ++ ["rc=0"], <<0>>) <> <<0>>)
    end

    managed_listing =
      if Keyword.get(opts, :absent),
        do: hex.("rc=absent" <> <<0>>),
        else: listing.(Keyword.get(opts, :managed, ["iso-canned"]))

    env = if Keyword.get(opts, :allowlisted), do: Keyword.fetch!(opts, :allowlisted), else: ""

    checks =
      [{"PATH", "1"}] ++
        Enum.map(Keyword.get(opts, :checks, %{}), fn {name, flag} -> {name, flag} end)

    fields = [
      {"pwd", hex.("/tmp/iso-canned")},
      {"pwd_env", hex.(pwd_records)},
      {"home", hex.("/home/cympho")},
      {"home_id", hex.("1:2")},
      {"pidns", hex.("pid:[999999]")},
      {"init", hex.("/usr/bin/bwrap")},
      {"stdin", hex.("")},
      {"homes", listing.(["cympho"])},
      {"tmp", listing.(["iso-canned"])},
      {"managed", managed_listing},
      {"env", hex.(env)},
      {"procs", hex.("")},
      {"argc", hex.("0")},
      {"argv", ""},
      {"self", hex.("1")},
      {"wrote", hex.("1")},
      {"bindir", hex.("0")},
      {"svcenv", hex.("0")},
      {"svcvalue", hex.("0")},
      {"scan", hex.("1")},
      {"environ", hex.("1")},
      {"home_cookie", hex.("0")},
      {"home_tenant", hex.("0")}
    ]

    kind_field =
      if Keyword.has_key?(opts, :stdin_kind),
        do: [{"stdin_kind", hex.(Keyword.fetch!(opts, :stdin_kind))}],
        else: []

    fields =
      fields ++
        kind_field ++
        Enum.map(checks, fn {name, flag} -> {"env." <> name, hex.(flag)} end)

    body = Enum.map_join(fields, ";", fn {key, value} -> "#{key}=#{value}" end)
    "isoprobe;#{body};isoend\n"
  end
end
