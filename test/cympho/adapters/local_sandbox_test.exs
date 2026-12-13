defmodule Cympho.Adapters.LocalSandboxTest do
  use ExUnit.Case, async: false

  alias Cympho.Adapters.{Bubblewrap, LocalSandbox, OutputLimit}

  @root_key {LocalSandbox, :private_root}
  @linux_only if(:os.type() == {:unix, :linux},
                do: false,
                else: "needs Linux bubblewrap and procfs"
              )
  @scope {"d584c7e0-0846-4479-8d3f-d3320627d934", "69be0636-631c-407a-a6c8-e7ec8e86b41f",
          "243d5268-0fd6-43de-9273-286a4c4dfd32"}

  setup do
    dir = Path.join(System.tmp_dir!(), "cympho-local-test-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir} = Bubblewrap.realpath(dir)
    workspace = Path.join(dir, "work space")
    File.mkdir!(workspace)

    set_config(:local_sandbox_tool_roots, [])

    fake =
      executable!(dir, "bwrap=stand-in", ~S"""
      directory=${0%/*}
      printf '%s\0' "$@" > "$directory/argv"
      cat <&3 > "$directory/fd3"
      case " $* " in
        *' --args 4 '*) cat <&4 > "$directory/fd4" ;;
        *) if ( : <&4 ) 2>/dev/null; then exit 99; fi ;;
      esac
      while [ "$#" -gt 0 ]; do
        if [ "$1" = -- ]; then shift; exec "$@"; fi
        shift
      done
      exit 98
      """)

    request = %{
      command: "true",
      args: [],
      workspace: workspace,
      read_only?: false,
      env: %{},
      stdin: :port,
      provider_file?: false,
      home: :disposable,
      output_limit: 10_000,
      operator_command?: false
    }

    %{dir: dir, workspace: workspace, fake: fake, request: request}
  end

  test "reports the missing bubblewrap prerequisite only when required" do
    assert LocalSandbox.missing_prerequisite(true, nil) ==
             "bubblewrap binary not found; local agent runs require OS-level containment"

    assert LocalSandbox.missing_prerequisite(true, "/usr/bin/bwrap") == nil
    assert LocalSandbox.missing_prerequisite(false, nil) == nil
  end

  test "find_executable searches configured bin and flat roots before the system path", ctx do
    tree = Path.join(ctx.dir, "tools")
    bin = Path.join(tree, "bin")
    flat = Path.join(ctx.dir, "flat")
    File.mkdir_p!(bin)
    File.mkdir!(flat)
    set_config(:local_sandbox_tool_roots, [tree, flat])
    set_env("PATH", ctx.dir)

    first = executable!(bin, "local-probe", "exit 0")
    executable!(flat, "local-probe", "exit 0")
    second = executable!(flat, "flat-probe", "exit 0")
    executable!(tree, "not-in-bin", "exit 0")
    executable!(ctx.dir, "host-only-probe", "exit 0")

    previous = LocalSandbox.remembered_root()
    :persistent_term.erase(@root_key)

    try do
      assert LocalSandbox.find_executable("local-probe") == first
      assert LocalSandbox.find_executable("flat-probe") == second

      assert LocalSandbox.find_executable("true") in [
               "/usr/local/bin/true",
               "/usr/bin/true",
               "/bin/true"
             ]

      for invalid <- ["", "./local-probe", first, "local\0probe", "not-in-bin", "host-only-probe"] do
        assert LocalSandbox.find_executable(invalid) == nil
      end

      assert LocalSandbox.remembered_root() == nil
    after
      if previous, do: :persistent_term.put(@root_key, previous)
    end
  end

  test "complete launch arguments for provider, private prompt and port stdin forms", ctx do
    root = Path.join(ctx.dir, "tool 'tree")
    File.mkdir!(root)
    set_config(:local_sandbox_tool_roots, [root])
    external = executable!(ctx.dir, "operator cmd", "exit 0")
    local = executable!(ctx.workspace, "local", "exit 0")

    usr_links =
      for name <- ~w(bin sbin lib lib64), File.dir?("/usr/#{name}") do
        ["--symlink", "usr/#{name}", "/#{name}"]
      end

    etc_paths =
      ~w(/etc/resolv.conf /etc/hosts /etc/nsswitch.conf /etc/passwd /etc/group
                   /etc/ssl/certs /etc/ssl/openssl.cnf /etc/ld.so.cache /etc/localtime /etc/alternatives)

    etc_binds = for path <- etc_paths, File.exists?(path), do: ["--ro-bind", path, path]

    for {provider?, stdin, read_only?, command, file_bind} <- [
          {true, {:prompt, "prompt"}, false, external, ["--ro-bind", external, external]},
          {false, {:prompt, "prompt"}, true, local, []},
          {false, :port, false, local, []}
        ] do
      request = %{
        ctx.request
        | provider_file?: provider?,
          stdin: stdin,
          read_only?: read_only?,
          command: command,
          operator_command?: provider?,
          args: ["arg with spaces", "'\"$@"]
      }

      launch = prepare!(request, ctx.fake)
      home = Path.join(launch.run_dir, "home")
      options = Path.join(launch.run_dir, "options")
      prompt = if stdin == :port, do: "", else: Path.join(launch.run_dir, "prompt")
      relay = OutputLimit.relay_argv(request.output_limit + 1)

      expected =
        [
          "-c",
          launcher_script(provider?, stdin),
          "cympho-local-sandbox",
          ctx.fake,
          options,
          prompt,
          Integer.to_string(length(relay))
        ] ++
          relay ++
          ["--ro-bind", "/usr", "/usr"] ++
          List.flatten(usr_links) ++
          [
            "--dev",
            "/dev",
            "--tmpfs",
            "/tmp",
            "--tmpfs",
            "/home",
            "--tmpfs",
            "/run",
            "--proc",
            "/proc",
            "--dir",
            "/etc",
            "--dir",
            "/etc/ssl"
          ] ++
          List.flatten(etc_binds) ++
          ["--bind", home, "/home/cympho", "--ro-bind", root, root] ++
          file_bind ++
          [
            if(read_only?, do: "--ro-bind", else: "--bind"),
            ctx.workspace,
            ctx.workspace,
            "--chdir",
            ctx.workspace,
            "--",
            command | request.args
          ]

      assert launch.args == expected
      assert launch.executable == Enum.find(["/usr/bin/bash", "/bin/bash"], &File.regular?/1)
      assert launch.cd == "/"
    end
  end

  test "run values and prompt bytes stay in mode-0600 files and never enter the port environment or argv",
       ctx do
    for {name, value} <- [
          {"HOME", ctx.dir},
          {"USER", "launcher-user"},
          {"LOGNAME", "launcher-logname"},
          {"CYMPHO_TEST_SERVER_MARKER", "host-only-test-value"}
        ],
        do: set_env(name, value)

    run_value = "run-only='value'\nwith unicode: ü"
    prompt = "prompt\0bytes\n\xFF"

    launch =
      prepare!(
        %{
          ctx.request
          | stdin: {:prompt, prompt},
            env: %{
              "RUN" => run_value,
              "HOME" => "reserved-home",
              "PATH" => "reserved-path",
              "USER" => "reserved-user",
              "LOGNAME" => "reserved-logname",
              "TMPDIR" => "reserved-tmp",
              "XDG_CONFIG_HOME" => "reserved-xdg",
              "OMIT" => nil
            }
        },
        ctx.fake
      )

    options = Path.join(launch.run_dir, "options")
    prompt_file = Path.join(launch.run_dir, "prompt")

    assert File.read!(options) ==
             tokens([
               "--setenv",
               "RUN",
               run_value,
               "--setenv",
               "HOME",
               "/home/cympho",
               "--setenv",
               "PATH",
               "/usr/local/bin:/usr/bin:/bin",
               "--setenv",
               "USER",
               "launcher-user",
               "--setenv",
               "LOGNAME",
               "launcher-logname"
             ])

    assert File.read!(prompt_file) == prompt
    assert mode(options) == 0o600
    assert mode(prompt_file) == 0o600
    assert mode(Path.dirname(Path.dirname(launch.run_dir))) == 0o700

    env = Map.new(launch.env, fn {key, value} -> {to_string(key), value} end)
    assert env["CYMPHO_TEST_SERVER_MARKER"] == false

    assert Map.new(env, fn {key, value} -> {key, value && to_string(value)} end)
           |> Map.reject(fn {_key, value} -> value == false end) ==
             %{
               "HOME" => ctx.dir,
               "PATH" => "/usr/bin:/bin",
               "USER" => "launcher-user",
               "LOGNAME" => "launcher-logname"
             }

    refute Enum.any?(launch.args, &String.contains?(&1, [run_value, "host-only-test-value"]))
  end

  test "unset identity variables are omitted even if supplied by the run", ctx do
    for name <- ["USER", "LOGNAME"], do: set_env(name, nil)

    request = %{ctx.request | env: %{"USER" => "run-user", "LOGNAME" => "run-logname"}}
    launch = prepare!(request, ctx.fake)
    env = Map.new(launch.env)
    refute Map.has_key?(env, ~c"USER")
    refute Map.has_key?(env, ~c"LOGNAME")

    assert File.read!(Path.join(launch.run_dir, "options")) ==
             tokens([
               "--setenv",
               "HOME",
               "/home/cympho",
               "--setenv",
               "PATH",
               "/usr/local/bin:/usr/bin:/bin"
             ])
  end

  test "configured tool roots add bin-or-root entries in order and resolve bare tools", ctx do
    first = Path.join(ctx.dir, "first")
    second = Path.join(ctx.dir, "second")
    bin = Path.join(first, "bin")
    File.mkdir_p!(bin)
    File.mkdir!(second)
    tool = executable!(bin, "tool", "exit 0")
    executable!(second, "tool", "exit 1")
    set_config(:local_sandbox_tool_roots, [first, second])

    launch = prepare!(%{ctx.request | command: "tool"}, ctx.fake)
    assert List.last(launch.args) == tool

    assert File.read!(Path.join(launch.run_dir, "options")) =~
             tokens(["--setenv", "PATH", "#{bin}:#{second}:/usr/local/bin:/usr/bin:/bin"])

    command = executable!(ctx.workspace, "local", "exit 0")
    local = prepare!(%{ctx.request | command: "./local", operator_command?: true}, ctx.fake)
    assert Enum.count(local.args, &(&1 == command)) == 1
    assert List.last(local.args) == command
  end

  test "refuses unsafe input without leaving a run directory", ctx do
    launch = prepare!(ctx.request, ctx.fake)
    runs = Path.dirname(launch.run_dir)
    root = Path.dirname(runs)
    entries = File.ls!(runs)
    workspace_link = Path.join(ctx.dir, "linked-workspace")
    File.ln_s!(ctx.workspace, workspace_link)
    File.mkdir!(Path.join(ctx.workspace, "sub"))
    outside = executable!(ctx.dir, "outside", "exit 0")
    command_link = Path.join(ctx.workspace, "escape")
    File.ln_s!(outside, command_link)

    assert {:error, :local_isolation_unavailable} = LocalSandbox.prepare(ctx.request, nil)

    for path <- [
          nil,
          Path.join(ctx.dir, "missing"),
          workspace_link,
          workspace_link <> "/",
          workspace_link <> "/.",
          ctx.workspace <> "/sub/..",
          "/",
          root,
          Path.dirname(root),
          launch.run_dir
        ] do
      assert {:error, :local_workspace_unavailable} =
               LocalSandbox.prepare(%{ctx.request | workspace: path}, ctx.fake)
    end

    for command <- [outside, command_link, "missing-command"] do
      assert {:error, :local_command_unavailable} =
               LocalSandbox.prepare(%{ctx.request | command: command}, ctx.fake)
    end

    for env <- [
          %{"" => "x"},
          %{"A=B" => "x"},
          %{"A\0B" => "x"},
          %{"NAME" => "x\0y"},
          %{"HOME" => "x\0y"}
        ] do
      assert {:error, :invalid_environment} =
               LocalSandbox.prepare(%{ctx.request | env: env}, ctx.fake)
    end

    {company, agent, issue} = @scope

    for home <- [{:scoped, "not-a-uuid", agent, issue}, {:scoped, company, agent, ".."}] do
      assert {:error, :local_isolation_unavailable} =
               LocalSandbox.prepare(%{ctx.request | home: home}, ctx.fake)
    end

    tool_link = Path.join(ctx.dir, "linked-tools")
    File.ln_s!(ctx.workspace, tool_link)

    for bad_root <- [
          "relative",
          tool_link,
          tool_link <> "/.",
          ctx.workspace <> "/sub/..",
          outside,
          Path.join(ctx.dir, "missing"),
          Path.dirname(root)
        ] do
      set_config(:local_sandbox_tool_roots, [bad_root])
      assert {:error, :local_isolation_unavailable} = LocalSandbox.prepare(ctx.request, ctx.fake)
    end

    set_config(:local_sandbox_tool_roots, [])
    set_env("PATH", ctx.dir)
    assert {:error, :local_isolation_unavailable} = LocalSandbox.prepare(ctx.request, ctx.fake)
    assert File.ls!(runs) == entries
  end

  test "workspace cannot overlap a tool root or fixed system mount", ctx do
    root = Path.join(ctx.workspace, "tools")
    child = Path.join(root, "child")
    File.mkdir_p!(child)
    set_config(:local_sandbox_tool_roots, [root])

    {:ok, ssl} = Bubblewrap.realpath("/etc/ssl")

    sandbox_mounts = Enum.filter(~w(/proc /dev /home/cympho), &File.dir?/1)

    for path <- [ctx.workspace, root, child, "/usr/bin", ssl | sandbox_mounts] do
      assert {:error, :local_workspace_unavailable} =
               LocalSandbox.prepare(%{ctx.request | workspace: path}, ctx.fake)
    end
  end

  test "only an operator's absolute or bare command can use a link to an external file", ctx do
    root = Path.join(ctx.dir, "tools")
    File.mkdir!(root)
    set_config(:local_sandbox_tool_roots, [root])
    target = executable!(ctx.dir, "external", "exit 0")
    command = Path.join(root, "linked-tool")
    File.ln_s!(target, command)
    File.ln_s!(target, Path.join(ctx.workspace, "linked-tool"))

    for name <- [command, "linked-tool"] do
      request = %{ctx.request | command: name}
      assert {:error, :local_command_unavailable} = LocalSandbox.prepare(request, ctx.fake)

      launch = prepare!(%{request | operator_command?: true}, ctx.fake)
      assert ["--ro-bind", target, target] in Enum.chunk_every(launch.args, 3, 1, :discard)
      assert List.last(launch.args) == target
      refute command in launch.args
    end

    assert {:error, :local_command_unavailable} =
             LocalSandbox.prepare(
               %{ctx.request | command: "./linked-tool", operator_command?: true},
               ctx.fake
             )
  end

  test "a link at any scoped-home component is refused without touching its target", ctx do
    launch = prepare!(ctx.request, ctx.fake)
    runs = Path.dirname(launch.run_dir)
    homes = Path.join(Path.dirname(runs), "homes")
    entries = File.ls!(runs)
    target = Path.join(ctx.dir, "home-link-target")
    File.mkdir!(target)

    for index <- 0..2 do
      ids = Enum.map(1..3, fn _ -> Ecto.UUID.generate() end)
      {parents, [name | _]} = Enum.split(ids, index)
      parent = Path.join([homes | parents])
      File.mkdir_p!(parent)
      link = Path.join(parent, name)
      File.ln_s!(target, link)
      on_exit(fn -> File.rm!(link) end)

      assert {:error, :local_isolation_unavailable} =
               LocalSandbox.prepare(%{ctx.request | home: scope(List.to_tuple(ids))}, ctx.fake)

      assert File.ls!(target) == []
      assert File.ls!(runs) == entries
    end
  end

  test "cleanup removes protected and deep directories in the disposable home without following links",
       ctx do
    launch = prepare!(ctx.request, ctx.fake)
    home = home_path(launch)

    on_exit(fn ->
      if File.dir?(launch.run_dir) do
        System.cmd("/bin/rm", ["-rf", launch.run_dir], stderr_to_stdout: true)
      end
    end)

    component = String.duplicate("d", 128)

    build_tree = ~S"""
    i=0
    while [ "$i" -lt 40 ]; do
      mkdir "$1"
      cd -P "./$1"
      i=$((i + 1))
    done
    """

    assert {"", 0} =
             System.cmd("/bin/sh", ["-ec", build_tree, "build-tree", component],
               cd: home,
               stderr_to_stdout: true
             )

    locked = Path.join(home, "locked")
    File.mkdir!(locked)
    File.write!(Path.join(locked, "file"), "disposable content")
    target = Path.join(ctx.dir, "outside")
    File.write!(target, "outside content")
    File.chmod!(target, 0o400)
    File.ln_s!(target, Path.join(locked, "link"))
    File.chmod!(locked, 0o555)
    on_exit(fn -> if File.dir?(locked), do: File.chmod!(locked, 0o755) end)

    assert :ok = LocalSandbox.cleanup(launch)
    refute File.exists?(launch.run_dir)
    assert mode(target) == 0o400
    assert File.read!(target) == "outside content"
  end

  test "scoped home is stable within a scope, separate across scopes, and outlives cleanup",
       ctx do
    {company, agent, _issue} = @scope
    home = {:scoped, company, agent, Ecto.UUID.generate()}
    first = prepare!(%{ctx.request | home: home}, ctx.fake)
    second = prepare!(%{ctx.request | home: home}, ctx.fake)

    other =
      prepare!(%{ctx.request | home: {:scoped, company, agent, Ecto.UUID.generate()}}, ctx.fake)

    assert home_path(first) == home_path(second)
    refute home_path(first) == home_path(other)
    assert :ok = LocalSandbox.cleanup(first)
    refute File.exists?(first.run_dir)
    assert File.dir?(home_path(first))

    disposable = prepare!(ctx.request, ctx.fake)
    assert File.dir?(home_path(disposable))
    assert :ok = LocalSandbox.cleanup(disposable)
    refute File.exists?(home_path(disposable))
  end

  test "scoped home selection waits while its scope lock is held", ctx do
    {company, agent, _issue} = @scope
    issue = Ecto.UUID.generate()
    test = self()

    holder =
      spawn(fn ->
        LocalSandbox.with_scoped_lock(company, agent, issue, fn ->
          send(test, :held)

          receive do
            :release -> :ok
          end
        end)
      end)

    on_exit(fn -> Process.exit(holder, :kill) end)
    assert_receive :held
    request = %{ctx.request | home: {:scoped, company, agent, issue}}
    task = Task.async(fn -> LocalSandbox.prepare(request, ctx.fake) end)
    refute Task.yield(task, 100)
    send(holder, :release)
    assert {:ok, launch} = Task.await(task)
    on_exit(fn -> LocalSandbox.cleanup(launch) end)
    assert Path.basename(home_path(launch)) == issue
  end

  test "concurrent first use creates one private root", ctx do
    previous = LocalSandbox.remembered_root()
    :persistent_term.erase(@root_key)
    set_env("TMPDIR", ctx.dir)
    before = MapSet.new(File.ls!(ctx.dir))

    try do
      launches =
        1..16
        |> Task.async_stream(
          fn _ ->
            LocalSandbox.prepare(ctx.request, ctx.fake)
          end,
          max_concurrency: 16
        )
        |> Enum.map(fn {:ok, {:ok, launch}} -> launch end)

      assert [_root] =
               launches |> Enum.map(&Path.dirname(Path.dirname(&1.run_dir))) |> Enum.uniq()

      assert MapSet.size(MapSet.difference(MapSet.new(File.ls!(ctx.dir)), before)) == 1
    after
      if root = LocalSandbox.remembered_root(), do: File.rm_rf!(root)

      if previous,
        do: :persistent_term.put(@root_key, previous),
        else: :persistent_term.erase(@root_key)
    end
  end

  test "stand-in receives prompt, mount arguments and option descriptors without provider noise",
       ctx do
    set_env("HOME", ctx.dir)

    File.write!(Path.join(ctx.dir, ".cld"), ~S"""
    printf 'provider noise\n'
    printf 'provider stderr\n' >&2
    ANTHROPIC_TEST_SHARED='provider-only-test-value'
    DISABLE_TEST='disabled'
    NON_PROVIDER_TEST='not-for-the-sandbox'
    """)

    command = executable!(ctx.workspace, "read-prompt", "cat\nexit 7")
    prompt = "line one\nline two\0last"
    run_value = "run-only-test-value"

    request = %{
      ctx.request
      | command: command,
        stdin: {:prompt, prompt},
        provider_file?: true,
        env: %{"ANTHROPIC_TEST_SHARED" => run_value}
    }

    launch = prepare!(request, ctx.fake)

    assert {^prompt, 7} = run(launch)

    assert File.read!(Path.join(ctx.dir, "fd3")) ==
             File.read!(Path.join(launch.run_dir, "options"))

    assert File.read!(Path.join(ctx.dir, "fd4")) ==
             tokens([
               "--setenv",
               "ANTHROPIC_TEST_SHARED",
               "provider-only-test-value",
               "--setenv",
               "DISABLE_TEST",
               "disabled"
             ])

    argv = File.read!(Path.join(ctx.dir, "argv")) |> :binary.split(<<0>>, [:global])

    assert Enum.take(argv, 15) == [
             "--die-with-parent",
             "--new-session",
             "--unshare-user",
             "--unshare-ipc",
             "--unshare-pid",
             "--unshare-uts",
             "--unshare-cgroup-try",
             "--share-net",
             "--cap-drop",
             "ALL",
             "--clearenv",
             "--args",
             "3",
             "--args",
             "4"
           ]

    refute Enum.any?(argv, &String.contains?(&1, [run_value, "provider-only-test-value"]))
  end

  test "port stdin works without a provider descriptor and relay stops after limit plus one",
       ctx do
    set_env("HOME", ctx.dir)
    File.write!(Path.join(ctx.dir, ".cld"), ~S(printf sourced > "$HOME/provider-ran"))

    command =
      executable!(ctx.workspace, "read-port", ~S"""
      IFS= read -r line
      printf '%s' "$line"
      exit 7
      """)

    launch = prepare!(%{ctx.request | command: command, output_limit: 4}, ctx.fake)
    assert {"abcde", 7} = run(launch, "abcdef\n")
    refute File.exists?(Path.join(ctx.dir, "fd4"))
    refute File.exists?(Path.join(ctx.dir, "provider-ran"))
  end

  test "stand-in setup failure is classified and does not run the command", ctx do
    marker = Path.join(ctx.workspace, "ran")
    command = executable!(ctx.workspace, "write-marker", ~S(printf ran > "$1"))
    launch = prepare!(%{ctx.request | command: command, args: [marker]}, failure!(ctx.dir))
    assert {"bwrap: synthetic failure\n", 1} = {output, status} = run(launch)
    assert LocalSandbox.setup_failure?(output, status)
    refute File.exists?(marker)
  end

  test "only leading bubblewrap failures stay pending across chunks or classify on nonzero exit" do
    for chunk <- ["", "b", "bwra", "bwrap:", "bwrap: ", "bwrap: setup failed\n"] do
      assert LocalSandbox.setup_prefix_pending?(chunk)
    end

    for chunk <- ["bwrap:wrong", "agent says bwrap: setup failed", "normal output\n"] do
      refute LocalSandbox.setup_prefix_pending?(chunk)
      refute LocalSandbox.setup_failure?(chunk, 1)
    end

    assert LocalSandbox.setup_failure?("bwrap: setup failed\n", 1)
    refute LocalSandbox.setup_failure?("bwrap: setup failed\n", 0)
    refute LocalSandbox.setup_failure?("bwrap:", 1)
  end

  @tag skip: @linux_only
  test "real Linux launch isolates files and exposes only the allowed environment", ctx do
    for {key, value} <- [
          {"HOME", ctx.dir},
          {"USER", "launcher-user"},
          {"LOGNAME", "launcher-logname"},
          {"CYMPHO_TEST_SERVER_MARKER", "host-only-test-value"}
        ],
        do: set_env(key, value)

    File.write!(Path.join(ctx.dir, ".cld"), "ANTHROPIC_TEST_SHARED='provider-only-test-value'\n")
    outside = Path.join(ctx.dir, "outside")
    File.write!(outside, "synthetic outside file")
    assert File.read!(outside) == "synthetic outside file"
    marker = Path.join(ctx.dir, "bash-env-ran")
    bash_env = Path.join(ctx.dir, "bash-env")
    File.write!(bash_env, "printf ran > '#{marker}'\n")

    unset_env = for {key, _value} <- System.get_env(), key != "BASH_ENV", do: {key, nil}

    assert {"", 0} =
             System.cmd("/usr/bin/bash", ["-c", ":"], env: [{"BASH_ENV", bash_env} | unset_env])

    assert File.read!(marker) == "ran"
    File.rm!(marker)

    command =
      executable!(ctx.workspace, "probe", ~S"""
      set -eu
      printf '%s\n' "$RUN_TEST" "$ANTHROPIC_TEST_SHARED" "$HOME" "$BASH_ENV"
      printf ok > "$HOME/writable"
      test ! -r "$1"
      printf '%s\n' 'outside file not readable'
      tr '\000' '\n' < /proc/1/environ
      """)

    launch =
      prepare!(
        %{
          ctx.request
          | command: command,
            args: [outside],
            provider_file?: true,
            env: %{
              "RUN_TEST" => "run-only-test-value",
              "ANTHROPIC_TEST_SHARED" => "not-the-provider",
              "BASH_ENV" => bash_env
            }
        },
        "/usr/bin/bwrap"
      )

    assert {output, 0} = run(launch)

    assert [
             "run-only-test-value",
             "provider-only-test-value",
             "/home/cympho",
             ^bash_env,
             "outside file not readable" | init_env
           ] = String.split(output, "\n", trim: true)

    expected = [
      "PATH=/usr/bin:/bin",
      "HOME=#{ctx.dir}",
      "USER=launcher-user",
      "LOGNAME=launcher-logname"
    ]

    assert expected -- init_env == []

    for entry <- init_env -- expected do
      assert [name, _value] = String.split(entry, "=", parts: 2)
      assert name in ~w(PWD OLDPWD SHLVL _)
    end

    sentinels =
      ~w(host-only-test-value run-only-test-value provider-only-test-value not-the-provider)

    refute Enum.any?(init_env, &String.contains?(&1, sentinels))

    assert File.read!(Path.join(home_path(launch), "writable")) == "ok"
    refute File.exists?(marker)
  end

  @tag skip: @linux_only
  test "real Linux command inherits only standard descriptors", ctx do
    set_env("HOME", ctx.dir)
    File.write!(Path.join(ctx.dir, ".cld"), "")

    launch =
      prepare!(
        %{
          ctx.request
          | command: "/usr/bin/sh",
            provider_file?: true,
            args: ["-c", ~S(sh -c 'ls -1 "/proc/$1/fd"' listing "$$"; :)]
        },
        "/usr/bin/bwrap"
      )

    assert {"0\n1\n2\n", 0} = run(launch)
  end

  @tag skip: @linux_only
  test "real Linux workspace supports writable and read-only mounts", ctx do
    command = executable!(ctx.workspace, "write-workspace", "printf ok > marker")
    marker = Path.join(ctx.workspace, "marker")
    readonly = prepare!(%{ctx.request | command: command, read_only?: true}, "/usr/bin/bwrap")
    assert {output, status} = run(readonly)
    assert status != 0
    refute LocalSandbox.setup_failure?(output, status), output
    refute File.exists?(marker)

    writable = prepare!(%{ctx.request | command: command}, "/usr/bin/bwrap")
    assert {"", 0} = run(writable)
    assert File.read!(marker) == "ok"
  end

  @tag skip: @linux_only
  test "real Linux launch relays the bytes and the command's exit status", ctx do
    command = executable!(ctx.workspace, "output", "printf abcdefghijk\nexit 7")
    launch = prepare!(%{ctx.request | command: command, output_limit: 5}, "/usr/bin/bwrap")
    assert {"abcdef", 7} = run(launch)
  end

  @tag skip: @linux_only
  test "Linux self-test accepts real bubblewrap and refuses setup failures", ctx do
    scratch_glob = Path.join(System.tmp_dir!(), "cympho-local-check-*")
    before = Path.wildcard(scratch_glob)

    set_config(:codex_bwrap_path, "/usr/bin/bwrap")
    assert :ok = LocalSandbox.self_test()
    assert Path.wildcard(scratch_glob) == before

    failure =
      executable!(ctx.dir, "fail-self-check", ~S"""
      printf ran > "${0%/*}/self-check-ran"
      printf 'bwrap: synthetic failure\n' >&2
      exit 1
      """)

    set_config(:codex_bwrap_path, failure)
    assert {:error, :local_isolation_unavailable} = LocalSandbox.self_test(5_000)
    marker = Path.join(ctx.dir, "self-check-ran")
    assert File.read!(marker) == "ran"
    assert Path.wildcard(scratch_glob) == before
    assert {:messages, messages} = Process.info(self(), :messages)
    refute Enum.any?(messages, &match?({port, _message} when is_port(port), &1))

    File.rm!(marker)
    assert {:error, :local_isolation_unavailable} = LocalSandbox.self_test(0)
    refute File.exists?(marker)
    assert Path.wildcard(scratch_glob) == before
    assert {:messages, messages} = Process.info(self(), :messages)
    refute Enum.any?(messages, &match?({port, _message} when is_port(port), &1))
  end

  test "self-test times out and reaps a live process without leaving port messages or scratch files",
       ctx do
    scratch_glob = Path.join(System.tmp_dir!(), "cympho-local-check-*")
    before = Path.wildcard(scratch_glob)

    slow =
      executable!(ctx.dir, "slow-self-check", ~S"""
      if [ "$1" = --warm-up ]; then exit 0; fi
      printf '%s\n' "$$" > "${0%/*}/self-check-pid"
      exec sleep 30
      """)

    # The first execution of a freshly written script can exceed this test's startup budget.
    assert {"", 0} = System.cmd(slow, ["--warm-up"])
    set_config(:codex_bwrap_path, slow)
    started = System.monotonic_time(:millisecond)
    assert {:error, :local_isolation_unavailable} = LocalSandbox.self_test(1_500)
    # Far below the stand-in's 30 seconds, with room for slow reaping on a loaded machine.
    assert (System.monotonic_time(:millisecond) - started) in 1_500..19_999

    pid = ctx.dir |> Path.join("self-check-pid") |> File.read!() |> String.trim()
    assert {number, ""} = Integer.parse(pid)
    assert number > 1
    assert process_gone?(pid, System.monotonic_time(:millisecond) + 5_000)

    receive do
      {port, message} when is_port(port) -> flunk("unexpected port message: #{inspect(message)}")
    after
      100 -> :ok
    end

    assert Path.wildcard(scratch_glob) == before
  end

  defp process_gone?(pid, deadline) do
    case System.cmd("/bin/kill", ["-0", pid], stderr_to_stdout: true) do
      {_output, 1} ->
        true

      {_output, 0} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(25)
          process_gone?(pid, deadline)
        else
          false
        end
    end
  end

  defp prepare!(request, fake) do
    assert {:ok, launch} = LocalSandbox.prepare(request, fake)
    on_exit(fn -> LocalSandbox.cleanup(launch) end)
    launch
  end

  defp executable!(dir, name, script) do
    file = Path.join(dir, name)
    File.write!(file, "#!/bin/sh\n" <> script <> "\n")
    File.chmod!(file, 0o700)
    file
  end

  defp failure!(dir),
    do: executable!(dir, "fail-bwrap", "printf 'bwrap: synthetic failure\\n' >&2\nexit 1")

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
  defp tokens(values), do: IO.iodata_to_binary(Enum.map(values, &[&1, 0]))
  defp scope({company, agent, issue}), do: {:scoped, company, agent, issue}

  defp home_path(launch) do
    ["--bind", path, "/home/cympho"] =
      launch.args
      |> Enum.chunk_every(3, 1, :discard)
      |> Enum.find(&match?(["--bind", _, "/home/cympho"], &1))

    path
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

  defp run(launch, input \\ nil) do
    port =
      Port.open({:spawn_executable, launch.executable}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        args: launch.args,
        env: launch.env,
        cd: launch.cd
      ])

    try do
      if input, do: Port.command(port, input)
      collect(port, "")
    after
      Cympho.PortKiller.close_and_await(port, [])
    end
  end

  defp collect(port, acc) do
    receive do
      {^port, {:data, data}} -> collect(port, acc <> data)
      {^port, {:exit_status, status}} -> {acc, status}
    after
      5_000 -> flunk("port did not exit; received #{inspect(acc)}")
    end
  end

  defp launcher_script(provider?, stdin) do
    start = ~S"""
    bwrap=$1 run_args=$2 prompt_file=$3 relay_argc=$4
    shift 4
    relay_argv=("${@:1:relay_argc}")
    shift "$relay_argc"
    """

    descriptors =
      if provider?,
        do: ~S"""
        exec 4< <(
          { source "$HOME/.cld" >/dev/null || :
            set +x
            for name in "${!ANTHROPIC_@}" "${!CLAUDE_@}" "${!DISABLE_@}"; do
              builtin printf '%s\0' --setenv "$name" "${!name}"
            done
          } 2>/dev/null
        ) 3<"$run_args"
        """,
        else: ~S(exec 3<"$run_args") <> "\n"

    command =
      ~S"""
      "$bwrap" --die-with-parent --new-session --unshare-user --unshare-ipc \
        --unshare-pid --unshare-uts --unshare-cgroup-try --share-net --cap-drop ALL \
        --clearenv --args 3
      """
      |> String.trim_trailing("\n")

    input = if stdin == :port, do: "", else: ~S( <"$prompt_file")

    finish = ~S"""
    statuses=("${PIPESTATUS[@]}")
    if [ "${statuses[1]}" -ne 0 ]; then exit "${statuses[1]}"; fi
    exit "${statuses[0]}"
    """

    start <>
      descriptors <>
      command <>
      if(provider?, do: " --args 4", else: "") <>
      ~S( "$@") <>
      input <>
      ~S( 2>&1 | "${relay_argv[@]}" 3<&-) <>
      if(provider?, do: " 4<&-", else: "") <> "\n" <> finish
  end
end
