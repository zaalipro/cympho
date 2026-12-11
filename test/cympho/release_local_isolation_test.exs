defmodule Cympho.ReleaseLocalIsolationTest do
  use ExUnit.Case, async: false

  alias Cympho.Adapters.{Bubblewrap, LocalSandbox}

  @linux_only if(:os.type() == {:unix, :linux},
                do: false,
                else: "needs Linux bubblewrap and procfs"
              )

  @ok_prefix [
    "local isolation launcher: ok",
    "local isolation descriptors: ok",
    "local isolation process view: ok"
  ]

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "cympho-release-isolation-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir} = Bubblewrap.realpath(dir)

    home = Path.join(dir, "home")
    File.mkdir!(home)
    File.write!(Path.join(home, ".cld"), ": > \"#{Path.join(home, "sourced")}\"\n")

    set_env("HOME", home)
    set_config(:codex_bwrap_path, nil)
    set_config(:claude_code_command, nil)
    set_config(:local_sandbox_tool_roots, [])
    set_env("CYMPHO_CLAUDE_COMMAND", Path.join(dir, "missing/claude"))

    %{dir: dir, home: home}
  end

  @tag skip: if(:os.type() == {:unix, :linux}, do: "Linux runs the real checks", else: false)
  test "outside Linux the check reports that it is not required" do
    {result, lines, _stderr, _log} = check()

    assert result == :ok, "check must pass outside Linux"

    assert lines == ["local isolation: not required on this system"],
           "check must report only that it is not required"
  end

  @tag skip: @linux_only
  test "passes with the real launcher and a synthetic provider file, never the service's own",
       ctx do
    sentinel = "synthetic-provider-sentinel-value"
    set_env("ANTHROPIC_API_KEY", sentinel)

    scratch_glob = Path.join(System.tmp_dir!(), "cympho-isolation-check-*")
    before = Path.wildcard(scratch_glob)

    {result, lines, stderr, log} = check()

    assert result == :ok, "check must pass with the real launcher"

    assert lines == @ok_prefix ++ ["local isolation claude command: not installed"],
           "check must report passing statuses"

    refute File.exists?(Path.join(ctx.home, "sourced")),
           "check must not read the service provider file"

    assert Path.wildcard(scratch_glob) == before, "check must remove its scratch directory"

    combined = Enum.join(lines, "\n") <> stderr <> log

    refute String.contains?(combined, sentinel),
           "check output must not contain a private value"

    refute String.contains?(combined, ctx.dir),
           "check output must not contain a local path"

    relative_tmp = "cympho-relative-tmp-#{System.unique_integer([:positive, :monotonic])}"
    File.mkdir!(relative_tmp)
    previous_tmpdir = System.get_env("TMPDIR")

    try do
      System.put_env("TMPDIR", relative_tmp)

      {result, lines, _stderr, _log} = check()

      assert result == :ok, "check must pass with a relative temporary directory"

      assert lines == @ok_prefix ++ ["local isolation claude command: not installed"],
             "check must pass with a relative temporary directory"

      assert Path.wildcard(Path.join(relative_tmp, "cympho-isolation-check-*")) == [],
             "check must remove its scratch directory"
    after
      if previous_tmpdir,
        do: System.put_env("TMPDIR", previous_tmpdir),
        else: System.delete_env("TMPDIR")

      File.rm_rf(relative_tmp)
    end
  end

  @tag skip: @linux_only
  test "accepts an installed Claude command without running it", ctx do
    marker = Path.join(ctx.dir, "claude-ran")
    command = executable!(ctx.dir, "claude", "#!/bin/sh", ": > \"#{marker}\"")
    set_env("CYMPHO_CLAUDE_COMMAND", command)

    counter = Path.join(ctx.dir, "launcher-starts")

    # Counts launcher starts on the host side, recording only that a start
    # happened. Preparing the command must not start the launcher, so any
    # start beyond the check's own two would mean the command was run.
    launcher =
      executable!(ctx.dir, "bwrap-counting", "#!/usr/bin/bash", """
      printf 'start\\n' >> "#{counter}"
      exec -a "$0" /usr/bin/bwrap "$@"
      """)

    set_config(:codex_bwrap_path, launcher)

    {result, lines, _stderr, _log} = check()

    assert result == :ok, "check must pass with an installed Claude command"

    assert lines == @ok_prefix ++ ["local isolation claude command: ok"],
           "check must accept the installed Claude command"

    refute File.exists?(marker), "check must not run the Claude command"

    starts =
      case File.read(counter) do
        {:ok, contents} -> String.split(contents, "\n", trim: true)
        {:error, _reason} -> []
      end

    assert length(starts) == 2,
           "only the launcher self-test and the evidence launch may start the launcher"
  end

  @tag skip: @linux_only
  test "prefers the configured Claude command over the environment variable", ctx do
    command = executable!(ctx.dir, "claude", "#!/bin/sh", "exit 0")
    set_config(:claude_code_command, command)
    set_env("CYMPHO_CLAUDE_COMMAND", Path.join(ctx.dir, "missing/claude"))

    {result, lines, _stderr, _log} = check()

    assert result == :ok, "check must pass with an installed Claude command"

    assert lines == @ok_prefix ++ ["local isolation claude command: ok"],
           "the application setting must win over the environment variable"
  end

  @tag skip: @linux_only
  test "fails when the configured Claude command cannot be used or checked", ctx do
    assert :ok = LocalSandbox.self_test()

    inside_root =
      Path.join(LocalSandbox.remembered_root(), "claude-#{System.unique_integer([:positive])}")

    File.write!(inside_root, "not a usable command\n")
    on_exit(fn -> File.rm(inside_root) end)

    existing_dir = Path.join(ctx.dir, "claude-dir")
    File.mkdir!(existing_dir)

    script = executable!(ctx.dir, "claude", "#!/bin/sh", "exit 0")

    for value <- [inside_root, existing_dir, " " <> script, "bin/claude", ""] do
      set_env("CYMPHO_CLAUDE_COMMAND", value)

      {result, lines, _stderr, _log} = check()

      assert result == {:raised, "local isolation check failed"},
             "check must fail for an unusable Claude command"

      assert lines == @ok_prefix ++ ["local isolation claude command: failed"],
             "check must fail for an unusable Claude command"
    end
  end

  @tag skip: @linux_only
  test "fails every launch check when bubblewrap refuses to start", ctx do
    failure =
      executable!(ctx.dir, "fail-bwrap", "#!/bin/sh", ~S"""
      printf 'bwrap: synthetic failure\n' >&2
      exit 1
      """)

    set_config(:codex_bwrap_path, failure)

    {result, lines, stderr, log} = check()

    assert result == {:raised, "local isolation check failed"},
           "check must fail when the launcher does not provide isolation"

    assert lines == [
             "local isolation launcher: failed",
             "local isolation descriptors: failed",
             "local isolation process view: failed",
             "local isolation claude command: not installed"
           ],
           "check must report a launcher that refuses to start"

    combined = Enum.join(lines, "\n") <> stderr <> log

    refute String.contains?(combined, "bwrap: synthetic failure"),
           "check output must not contain launcher diagnostics"
  end

  @tag skip: @linux_only
  test "a launcher that runs the command outside any sandbox fails both launch checks despite a zero exit",
       ctx do
    stand_in =
      executable!(ctx.dir, "bwrap=stand-in", "#!/bin/sh", ~S"""
      while [ "$#" -gt 0 ]; do
        if [ "$1" = -- ]; then shift; exec "$@"; fi
        shift
      done
      exit 98
      """)

    set_config(:codex_bwrap_path, stand_in)

    {result, lines, _stderr, _log} = check()

    assert result == {:raised, "local isolation check failed"},
           "check must fail when the launcher does not provide isolation"

    assert lines == [
             "local isolation launcher: ok",
             "local isolation descriptors: failed",
             "local isolation process view: failed",
             "local isolation claude command: not installed"
           ],
           "unsandboxed evidence must fail both launch checks"
  end

  @tag skip: @linux_only
  test "wrong evidence from a real sandbox fails only the matching check despite a zero exit",
       ctx do
    drop_args =
      executable!(ctx.dir, "bwrap-drop-args", "#!/usr/bin/bash", ~S"""
      args=()
      while [ "$#" -gt 0 ]; do
        if [ "$1" = --args ] && [ "$2" = 4 ]; then
          shift 2
        else
          args+=("$1")
          shift
        fi
      done
      exec -a "$0" /usr/bin/bwrap "${args[@]}"
      """)

    set_config(:codex_bwrap_path, drop_args)

    {result, lines, _stderr, _log} = check()

    assert result == {:raised, "local isolation check failed"},
           "check must fail when the launcher does not provide isolation"

    assert lines == [
             "local isolation launcher: ok",
             "local isolation descriptors: failed",
             "local isolation process view: ok",
             "local isolation claude command: not installed"
           ],
           "missing provider values must fail only the descriptor check"

    rename =
      executable!(ctx.dir, "bwrap-rename", "#!/usr/bin/bash", ~S"""
      exec -a "$0.other" /usr/bin/bwrap "$@"
      """)

    set_config(:codex_bwrap_path, rename)

    {result, lines, _stderr, _log} = check()

    assert result == {:raised, "local isolation check failed"},
           "check must fail when the launcher does not provide isolation"

    assert lines == [
             "local isolation launcher: ok",
             "local isolation descriptors: ok",
             "local isolation process view: failed",
             "local isolation claude command: not installed"
           ],
           "a renamed launcher must fail only the process view check"
  end

  # Each case below must fail for one property only: an extra open
  # descriptor, or a process view that is the host's own.
  @tag skip: @linux_only
  test "fails only the descriptor check when a launcher reports an extra open descriptor",
       ctx do
    stand_in =
      executable!(ctx.dir, "bwrap-extra-descriptor", "#!/bin/sh", ~S"""
      printf '%s\n' 'fds=0 1 2 3' 'run=from-run-options' 'provider=from-provider-file'
      printf 'init=%s\n' "$0"
      printf '%s\n' 'pidns=pid:[1]'
      exit 0
      """)

    set_config(:codex_bwrap_path, stand_in)

    {result, lines, _stderr, _log} = check()

    assert result == {:raised, "local isolation check failed"},
           "check must fail when the reported descriptors are wrong"

    assert lines == [
             "local isolation launcher: ok",
             "local isolation descriptors: failed",
             "local isolation process view: ok",
             "local isolation claude command: not installed"
           ],
           "wrong descriptor evidence must fail only the descriptor check"
  end

  @tag skip: @linux_only
  test "fails only the process view check when a launcher reports a process view that is the host's own",
       ctx do
    stand_in =
      executable!(ctx.dir, "bwrap-host-view", "#!/bin/sh", ~S"""
      printf '%s\n' 'fds=0 1 2' 'run=from-run-options' 'provider=from-provider-file'
      printf 'init=%s\n' "$0"
      printf 'pidns=%s\n' "$(/usr/bin/readlink "/proc/$$/ns/pid")"
      exit 0
      """)

    set_config(:codex_bwrap_path, stand_in)

    {result, lines, _stderr, _log} = check()

    assert result == {:raised, "local isolation check failed"},
           "check must fail when the reported process view is the host's"

    assert lines == [
             "local isolation launcher: ok",
             "local isolation descriptors: ok",
             "local isolation process view: failed",
             "local isolation claude command: not installed"
           ],
           "host process view evidence must fail only the process view check"
  end

  # Returns {result, lines, stderr, log}; result is :ok or {:raised, message}.
  # Capture runs at the production log threshold, so a value logged at that
  # level in production is captured here too.
  defp check do
    previous_level = Logger.level()
    Logger.configure(level: :info)

    try do
      {{{result, stdout}, stderr}, log} =
        ExUnit.CaptureLog.with_log(fn ->
          ExUnit.CaptureIO.with_io(:standard_error, fn ->
            ExUnit.CaptureIO.with_io(fn ->
              try do
                Cympho.Release.check_local_cli_isolation!()
              rescue
                error in RuntimeError -> {:raised, error.message}
              end
            end)
          end)
        end)

      {result, String.split(stdout, "\n", trim: true), stderr, log}
    after
      Logger.configure(level: previous_level)
    end
  end

  defp executable!(dir, name, shebang, script) do
    file = Path.join(dir, name)
    File.write!(file, shebang <> "\n" <> script <> "\n")
    File.chmod!(file, 0o700)
    file
  end

  defp set_env(key, value) do
    previous = System.get_env(key)
    if value, do: System.put_env(key, value), else: System.delete_env(key)

    on_exit(fn ->
      if previous, do: System.put_env(key, previous), else: System.delete_env(key)
    end)
  end

  defp set_config(key, value) do
    previous = Application.fetch_env(:cympho, key)
    Application.put_env(:cympho, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:cympho, key, value)
        :error -> Application.delete_env(:cympho, key)
      end
    end)
  end
end
