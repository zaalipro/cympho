defmodule Cympho.LocalSandboxFixture do
  @moduledoc false
  # Shared helpers for the real Linux isolation tests in
  # test/cympho/local_cli_isolation_test.exs. Plain functions for
  # async: false modules: every cleanup is an ExUnit.Callbacks.on_exit/1
  # registered by the calling test. Nothing here signals a process.

  import ExUnit.Assertions

  alias Cympho.Adapters.{Bubblewrap, CodexAdapter, LocalSandbox}
  alias Cympho.{AdapterSessions, PortKiller, Workspace}

  @bwrap "/usr/bin/bwrap"
  @server_var "BINDIR"
  @service_var "CYMPHO_ISO_SERVICE_SECRET"

  @doc """
  Creates the managed checkout for `issue_id` (default a fresh UUID) under the workspace root with exclusive creation, registers removal of exactly that directory on test exit, and returns its unresolved path string.
  """
  def bound_workspace!(issue_id \\ Ecto.UUID.generate()) do
    unless is_binary(issue_id) and issue_id not in ["", ".", ".."] and
             not String.contains?(issue_id, ["/", <<0>>]) do
      raise ArgumentError,
            "bound_workspace!/1 needs a single-component issue id, got #{inspect(issue_id)}"
    end

    path = Workspace.workspace_path(issue_id)
    File.mkdir_p!(Path.dirname(path))
    # Exclusive creation: a leaf that already exists is not adopted, and no
    # cleanup is registered for a directory this call did not create.
    File.mkdir!(path)

    ExUnit.Callbacks.on_exit(fn ->
      System.cmd("/bin/chmod", ["-R", "u+rwX", path], stderr_to_stdout: true)
      File.rm_rf!(path)
    end)

    path
  end

  @doc """
  Writes a `#!/bin/sh` script consisting of `body` plus a trailing newline to `dir`/`name` with mode 0755 and returns the full path.
  """
  def stand_in!(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end

  @doc """
  Creates one fresh real host-temp directory, writes each `{name, body}` program there with stand_in!/3, makes it the only value of `:local_sandbox_tool_roots` until test exit (restoring the previous value), and returns the root path string.
  """
  def tool_root!(programs \\ []) do
    root = host_dir!("cympho-iso-tools")
    for {name, body} <- programs, do: stand_in!(root, name, body)
    previous = Application.fetch_env(:cympho, :local_sandbox_tool_roots)
    Application.put_env(:cympho, :local_sandbox_tool_roots, [root])

    ExUnit.Callbacks.on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:cympho, :local_sandbox_tool_roots, value)
        :error -> Application.delete_env(:cympho, :local_sandbox_tool_roots)
      end
    end)

    root
  end

  @doc """
  Creates the synthetic host controls for the bound checkout `workspace` and asserts each control exists on the host, sets the service variable in this VM and HOME to a synthetic home until test exit, and returns `%{workspace: workspace, paths: paths, env: {name, value}, server: {beam_pid, server_var}}` where paths holds the `:service`, `:cookie`, `:sibling` and `:tenant` controls plus `:real_cookie` when that file already exists.
  """
  def host_controls!(workspace) do
    linux!("host_controls!/1")

    assert Path.dirname(workspace) == Workspace.workspace_root() and File.dir?(workspace),
           "host_controls!/1 needs a bound_workspace!/1 checkout, got #{inspect(workspace)}"

    root =
      LocalSandbox.remembered_root() ||
        raise(ArgumentError, "host_controls!/1 needs the private root that LocalSandbox creates")

    real_cookie = Path.join(System.user_home!(), ".erlang.cookie")
    value = "iso-service-" <> Ecto.UUID.generate()
    put_env(@service_var, value)

    service = Path.join(host_dir!("cympho-iso-service"), "service.env")
    File.write!(service, "#{@service_var}=#{value}\n")

    home = host_dir!("cympho-iso-home")
    cookie = Path.join(home, ".erlang.cookie")
    File.write!(cookie, "ISOCOOKIE" <> String.replace(Ecto.UUID.generate(), "-", ""))
    File.chmod!(cookie, 0o400)
    put_env("HOME", home)

    sibling = Path.join(bound_workspace!(), "iso-sibling-secret")
    File.write!(sibling, value)

    company = Ecto.UUID.generate()
    tenant_home = Path.join([root, "homes", company, Ecto.UUID.generate(), Ecto.UUID.generate()])
    File.mkdir_p!(tenant_home)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(Path.join([root, "homes", company])) end)
    tenant = Path.join(tenant_home, "iso-tenant-secret")
    File.write!(tenant, value)

    beam = String.to_integer(System.pid())
    environ = "/proc/#{beam}/environ" |> File.read!() |> String.split(<<0>>)

    assert Enum.any?(environ, &String.starts_with?(&1, @server_var <> "=")),
           "the server control needs #{@server_var} in /proc/#{beam}/environ"

    paths = %{service: service, cookie: cookie, sibling: sibling, tenant: tenant}

    paths =
      if File.exists?(real_cookie), do: Map.put(paths, :real_cookie, real_cookie), else: paths

    for {label, path} <- paths do
      assert File.exists?(path), "host control #{label} is missing on the host: #{path}"
    end

    assert System.get_env(@service_var) == value

    %{workspace: workspace, paths: paths, env: {@service_var, value}, server: {beam, @server_var}}
  end

  @doc """
  Records the host process tree of the port that the adapter worker owns (`target` is a session id or the worker pid) once `program` runs in it, starting the `timeout_ms` deadline (default 5_000) before resolving `program` with Bubblewrap.realpath/1, and returns `%{program: {pid, starttime}, tree: [{pid, starttime}]}`.
  """
  def host_identity!(target, program, timeout_ms \\ 5_000) do
    linux!("host_identity!/3")
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    assert {:ok, program} = Bubblewrap.realpath(program)
    find_identity(target, program, deadline)
  end

  @doc """
  Returns true when every recorded `{pid, starttime}` (in a single identity, a list, or the `:tree` of an identity map) has no /proc entry, a different start time, or state Z/X/x; an empty tree is true.
  """
  def gone?(%{tree: tree}), do: gone?(tree)
  def gone?(identities) when is_list(identities), do: Enum.all?(identities, &gone?/1)

  def gone?({pid, starttime}) when is_integer(pid) do
    linux!("gone?/1")

    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} ->
        %{state: state, starttime: current} = parse_stat(stat)
        current != starttime or state in ["Z", "X", "x"]

      {:error, reason} when reason in [:enoent, :esrch] ->
        true
    end
  end

  @doc """
  Returns a host-only copy of /usr/bin/bwrap after proving on the host that the kernel refuses the copy (a "bwrap: " line, nonzero status) while /usr/bin/bwrap succeeds on the same narrow read-only /usr mount plus usr-merge link arguments, flunking when either control fails, times out within its deadline, or cannot be cleaned up within its deadline.
  """
  def denied_bwrap! do
    linux!("denied_bwrap!/0")
    copy = Path.join(host_dir!("cympho-iso-bwrap"), "bwrap")
    File.cp!(@bwrap, copy)
    File.chmod!(copy, 0o755)

    args =
      ["--unshare-user", "--ro-bind", "/usr", "/usr"] ++
        Bubblewrap.usr_merged_symlink_args() ++ ["--", "/usr/bin/true"]

    case bwrap_control(@bwrap, args) do
      {:ok, _output, 0} ->
        :ok

      {:ok, output, status} ->
        flunk("the real #{@bwrap} control failed (status #{status}): #{inspect(output)}")

      :timeout ->
        flunk("the real #{@bwrap} control did not finish within its deadline")
    end

    case bwrap_control(copy, args) do
      {:ok, "bwrap: " <> _rest, status} when status != 0 ->
        copy

      {:ok, output, status} ->
        flunk(
          "the kernel did not refuse a copy of #{@bwrap} (status #{status}): #{inspect(output)}"
        )

      :timeout ->
        flunk("the copied #{copy} control did not finish within its deadline")
    end
  end

  @doc """
  Parses /proc/&lt;pid&gt;/stat and returns `%{state: state, ppid: ppid, starttime: starttime}` from the fields after the last ") " in the line.
  """
  def parse_stat(stat) when is_binary(stat) do
    {index, 2} = stat |> :binary.matches(") ") |> List.last()
    fields = stat |> binary_part(index + 2, byte_size(stat) - index - 2) |> String.split()

    %{
      state: Enum.at(fields, 0),
      ppid: String.to_integer(Enum.at(fields, 1)),
      starttime: String.to_integer(Enum.at(fields, 19))
    }
  end

  @doc """
  Asserts the real bubblewrap will be used by every adapter (LocalSandbox.required?/0 is true, `:codex_bwrap_path` is unset, Bubblewrap.binary/0 is "/usr/bin/bwrap", and LocalSandbox.self_test/0 is :ok) because the adapters resolve bubblewrap through Bubblewrap.binary/0, which prefers `:codex_bwrap_path`, so a leftover stand-in would silently replace the real one.
  """
  def real_bwrap! do
    assert LocalSandbox.required?()

    assert Application.get_env(:cympho, :codex_bwrap_path) == nil,
           "a configured :codex_bwrap_path would replace /usr/bin/bwrap in every adapter"

    assert Bubblewrap.binary() == "/usr/bin/bwrap"
    assert LocalSandbox.self_test() == :ok
    :ok
  end

  # The probe prints nothing. It leaves one line in $iso_report:
  # "isoprobe;key=value;...;isoend", every value the lowercase hex of its bytes
  # (newline lists joined by newlines, argv by "," per argument), so the line
  # holds only [A-Za-z0-9._;=,] and fits in any JSON or text answer. It writes
  # ./iso-probe-write to test the cwd. It reads its own initial environment
  # from /proc/$$/environ only; there is no fallback to `env`. The exec-time
  # PWD is taken as whole NUL-delimited records with grep -z '^PWD=' and hex
  # encoded in one pipeline, and directory listings are NUL-terminated names
  # followed by one "rc=<status>" record, hex encoded in one pipeline with a
  # shell glob loop, so no raw names pass through a command substitution and
  # a name holding a newline or ending in "0" stays exact. The rc record says
  # what happened to that path: rc=0 means it is a readable, searchable
  # directory and the names before it are its listing (none for an empty
  # directory), rc=1 means the path exists but could not be listed, and
  # rc=absent means the path does not exist. The environment
  # scans also work on NUL-delimited records, so a value holding a newline
  # stays one record and cannot pass as a one-line entry.
  @probe_head ~S"""
  iso_hex() { printf '%s' "$1" | od -An -tx1 -v | tr -d ' \n'; }
  iso_list() {
    {
      if [ ! -e "$1" ] && [ ! -L "$1" ]; then
        printf 'rc=absent\000'
      elif [ -d "$1" ] && [ -r "$1" ] && [ -x "$1" ]; then
        for iso_name in "$1"/* "$1"/.[!.]* "$1"/..?*; do
          if [ -e "$iso_name" ] || [ -L "$iso_name" ]; then printf '%s\000' "${iso_name##*/}"; fi
        done
        printf 'rc=0\000'
      else
        printf 'rc=1\000'
      fi
    } | od -An -tx1 -v | tr -d ' \n'
  }
  if [ -r "/proc/$$/environ" ]; then iso_envfile=31; else iso_envfile=30; fi
  iso_pwdhex=$(grep -z '^PWD=' "/proc/$$/environ" 2>/dev/null | od -An -tx1 -v | tr -d ' \n')
  iso_pidns=$(readlink "/proc/$$/ns/pid")
  iso_home_id=$(stat -Lc '%d:%i' "$HOME")
  iso_report="isoprobe;pwd=$(iso_hex "$(pwd -P)");pwd_env=$iso_pwdhex;home=$(iso_hex "$HOME");home_id=$(iso_hex "$iso_home_id");pidns=$(iso_hex "$iso_pidns");environ=$iso_envfile"
  iso_homes_hex=$(iso_list /home)
  iso_tmp_hex=$(iso_list /tmp)
  iso_report="$iso_report;homes=$iso_homes_hex;tmp=$iso_tmp_hex"
  iso_report="$iso_report;init=$(tr '\000' '\n' < /proc/1/cmdline | head -n 1 | tr -d '\n' | od -An -tx1 -v | tr -d ' \n')"
  if [ -r "/proc/$$/environ" ]; then
    iso_names=$(tr '\000\n' '\n ' < "/proc/$$/environ" | cut -d= -f1)
  else
    iso_names=
  fi
  iso_report="$iso_report;env=$(iso_hex "$iso_names")"
  iso_report="$iso_report;procs=$(ls /proc | grep -E '^[0-9]+$' | od -An -tx1 -v | tr -d ' \n')"
  if [ -e "$0" ]; then iso_report="$iso_report;self=31"; else iso_report="$iso_report;self=30"; fi
  if ( : > iso-probe-write ); then iso_report="$iso_report;wrote=31"; else iso_report="$iso_report;wrote=30"; fi
  iso_argv=""
  iso_sep=""
  for iso_arg in "$@"; do
    iso_argv="$iso_argv$iso_sep$(iso_hex "$iso_arg")"
    iso_sep=","
  done
  iso_report="$iso_report;argc=$(iso_hex "$#");argv=$iso_argv"
  """

  @doc """
  Returns the containment probe shell fragment for a stand-in, to run at the stand-in's top level (it reads "$@") before the caller prints "$iso_report" inside the answer the adapter parses, given the host_controls!/1 map `controls`, the stdin mode (`:none` reads nothing, `:line` reads one line and `:all` reads to end of file; in every mode the fragment first reports `stdin_kind` as the hex mode from stat -Lc %f of /proc/$$/fd/0 or `unavailable` when stat fails, before anything is read from stdin), the `env_pairs` list of `{name, value}` pairs checked inside against the program's own initial environment (shell names other than PATH, values without newline or NUL), and `expected_path`, the exact expected PATH string checked the same way, raising ArgumentError for any other input, including an env_pairs element that is not a {name, value} pair.
  """
  def probe_script(controls, stdin, env_pairs, expected_path) do
    unless stdin in [:none, :line, :all] do
      raise ArgumentError,
            "probe_script/4 needs stdin :none, :line or :all, got #{inspect(stdin)}"
    end

    unless is_list(env_pairs) and
             Enum.all?(env_pairs, fn
               {name, value} when is_binary(name) and is_binary(value) -> true
               _other -> false
             end) do
      raise ArgumentError,
            "probe_script/4 needs env_pairs to be a list of {name, value} pairs, got #{inspect(env_pairs)}"
    end

    for {name, value} <- env_pairs do
      unless is_binary(name) and Regex.match?(~r/^[A-Z_][A-Z0-9_]*$/, name) and name != "PATH" and
               is_binary(value) and not String.contains?(value, [<<0>>, "\n"]) do
        raise ArgumentError,
              "probe_script/4 env pairs need shell names other than PATH and values without newline or NUL, got #{inspect({name, value})}"
      end
    end

    unless is_binary(expected_path) and not String.contains?(expected_path, [<<0>>, "\n"]) do
      raise ArgumentError,
            "probe_script/4 needs an expected PATH string without newline or NUL, got #{inspect(expected_path)}"
    end

    {service_name, service_value} = controls.env
    {_beam, server_var} = controls.server
    managed = controls.workspace |> Path.dirname() |> sh_quote()

    # grep takes the expanded filenames itself: -z reads NUL-delimited records, -x requires
    # the whole record to equal the pattern, so PATH and the service entry are exact-record
    # matches even when another value holds a newline.
    scan_files = "/proc/[0-9]*/environ"

    scan_check = fn key, grep_args ->
      "if grep -qz #{grep_args} #{scan_files} 2>/dev/null; " <>
        "then iso_report=\"$iso_report;#{key}=31\"; else iso_report=\"$iso_report;#{key}=30\"; fi\n"
    end

    reach =
      for {label, path} <- Enum.sort(controls.paths) do
        "if [ -e #{sh_quote(path)} ]; then iso_report=\"$iso_report;r.#{label}=31\"; " <>
          "else iso_report=\"$iso_report;r.#{label}=30\"; fi\n"
      end

    home_checks =
      [
        {"home_cookie", controls.paths.cookie},
        {"home_tenant", controls.paths.tenant}
      ]
      |> Enum.map(fn {key, host_path} ->
        basename = Path.basename(host_path)

        "if [ -e \"$HOME/#{basename}\" ]; then iso_report=\"$iso_report;#{key}=31\"; " <>
          "else iso_report=\"$iso_report;#{key}=30\"; fi\n"
      end)

    env_checks =
      for {name, value} <- env_pairs ++ [{"PATH", expected_path}] do
        entry = sh_quote("#{name}=#{value}")

        "if grep -qz -xF -e #{entry} \"/proc/$$/environ\" 2>/dev/null; " <>
          "then iso_report=\"$iso_report;env.#{name}=31\"; else iso_report=\"$iso_report;env.#{name}=30\"; fi\n"
      end

    # The stdin kind is observed first in every mode, before a single byte is
    # read, so assert_contained/3 can tell a prompt file from a pipe on the
    # styles that read stdin as well as on the ones that leave it alone.
    stdin_kind =
      "iso_stdin_kind=$(stat -Lc '%f' \"/proc/$$/fd/0\" 2>/dev/null) || iso_stdin_kind=unavailable\n" <>
        "iso_report=\"$iso_report;stdin_kind=$(iso_hex \"$iso_stdin_kind\")\"\n"

    input =
      case stdin do
        :none ->
          "iso_in=\n"

        :line ->
          "if IFS= read -r iso_in; then iso_report=\"$iso_report;stdin_line=31\"; " <>
            "else iso_report=\"$iso_report;stdin_line=30\"; fi\n" <>
            "iso_in=$(iso_hex \"$iso_in\")\n"

        :all ->
          "iso_in=$(od -An -tx1 -v | tr -d ' \\n')\n"
      end

    """
    {
    #{@probe_head}\
    iso_managed=$(iso_list #{managed})
    iso_report="$iso_report;managed=$iso_managed"
    #{scan_check.("scan", "-xF -e " <> sh_quote("PATH=" <> expected_path))}\
    #{scan_check.("bindir", "-E -e " <> sh_quote("^" <> server_var <> "="))}\
    #{scan_check.("svcenv", "-xF -e " <> sh_quote(service_name <> "=" <> service_value))}\
    #{scan_check.("svcvalue", "-F -e " <> sh_quote(service_value))}\
    #{reach}#{home_checks}#{env_checks}#{stdin_kind}#{input}\
    iso_report="$iso_report;stdin=$iso_in;isoend"
    } 2>/dev/null
    """
  end

  @doc """
  Parses adapter `output` holding one probe report line into a map with string keys "pwd", "pwd_env" (the value after PWD= when exactly one exec-time PWD record was reported, otherwise nil), "pwd_env_records" (the integer count of those records), "home", "home_id", "pidns", "init", "stdin", "stdin_kind" (a string, or nil when the report carries none), "stdin_line_complete" (in :line mode whether the one line read ended in a newline, otherwise nil), "homes", "tmp" and "managed" (exact names split on NUL), "homes_ok", "tmp_ok" and "managed_ok" (booleans from the trailing rc record of each listing: true for rc=0, when the listing was produced, false for rc=1, when the path exists but could not be listed, and for rc=absent, when it does not exist) and "homes_absent", "tmp_absent" and "managed_absent" (booleans for that rc=absent case, apart from an empty listed directory), "env" and "procs" (newline-split lists), the booleans "self", "wrote", "bindir", "svcenv", "svcvalue", "scan", "environ", "home_cookie" and "home_tenant", plus "argv", "reach" and "env_checks", flunking when no report is present or a flag decodes to anything but "0" or "1" while a missing or doubled PWD record yields nil instead of crashing.
  """
  def parse_probe(output) do
    [_line, body] =
      Regex.run(~r/isoprobe;([A-Za-z0-9._;=,]*);isoend/, output) ||
        flunk("no probe report in #{inspect(output)}")

    fields =
      for pair <- String.split(body, ";"), into: %{} do
        [key, value] = String.split(pair, "=", parts: 2)
        {key, value}
      end

    hex = &Base.decode16!(&1, case: :lower)
    text = fn key -> hex.(Map.fetch!(fields, key)) end
    lines = fn key -> key |> text.() |> String.split("\n", trim: true) end

    # One trailing NUL produces one trailing empty field; drop only that one.
    records = fn decoded ->
      parts = String.split(decoded, <<0>>)
      if List.last(parts) == "", do: Enum.drop(parts, -1), else: parts
    end

    listing = fn key ->
      recs = key |> text.() |> records.()

      case List.last(recs) do
        "rc=" <> status -> {Enum.drop(recs, -1), status == "0", status == "absent"}
        _other -> {recs, false, false}
      end
    end

    flag = fn key ->
      case text.(key) do
        "1" -> true
        "0" -> false
        other -> flunk("probe flag #{key} decoded to #{inspect(other)}, expected \"0\" or \"1\"")
      end
    end

    argc = "argc" |> text.() |> String.to_integer()
    argv = if argc == 0, do: [], else: Enum.map(String.split(fields["argv"], ","), hex)

    stdin_kind =
      if Map.has_key?(fields, "stdin_kind"), do: text.("stdin_kind"), else: nil

    pwd_records = text.("pwd_env") |> records.()

    pwd_env =
      case pwd_records do
        ["PWD=" <> value] -> value
        _other -> nil
      end

    {homes, homes_ok, homes_absent} = listing.("homes")
    {tmp, tmp_ok, tmp_absent} = listing.("tmp")
    {managed, managed_ok, managed_absent} = listing.("managed")

    %{
      "pwd" => text.("pwd"),
      "pwd_env" => pwd_env,
      "pwd_env_records" => length(pwd_records),
      "home" => text.("home"),
      "home_id" => text.("home_id"),
      "pidns" => text.("pidns"),
      "init" => text.("init"),
      "stdin" => text.("stdin"),
      "stdin_kind" => stdin_kind,
      "stdin_line_complete" =>
        if(Map.has_key?(fields, "stdin_line"), do: flag.("stdin_line"), else: nil),
      "homes" => homes,
      "tmp" => tmp,
      "managed" => managed,
      "env" => lines.("env"),
      "procs" => lines.("procs"),
      "self" => flag.("self"),
      "wrote" => flag.("wrote"),
      "bindir" => flag.("bindir"),
      "svcenv" => flag.("svcenv"),
      "svcvalue" => flag.("svcvalue"),
      "scan" => flag.("scan"),
      "environ" => flag.("environ"),
      "homes_ok" => homes_ok,
      "tmp_ok" => tmp_ok,
      "managed_ok" => managed_ok,
      "homes_absent" => homes_absent,
      "tmp_absent" => tmp_absent,
      "managed_absent" => managed_absent,
      "home_cookie" => flag.("home_cookie"),
      "home_tenant" => flag.("home_tenant"),
      "argv" => argv,
      "reach" =>
        for({"r." <> label, _value} <- fields, into: %{}, do: {label, flag.("r." <> label)}),
      "env_checks" =>
        for({"env." <> name, _value} <- fields, into: %{}, do: {name, flag.("env." <> name)})
    }
  end

  @doc """
  Asserts a parsed probe report from parse_probe/1 shows real-launcher containment, host-data isolation and a private home for the host_controls!/1 map `controls` (real bubblewrap is the namespace init, the probe could see itself, the working directory and the single exec-time PWD record equal the expected cwd, every host control is unreachable inside and the synthetic cookie and other-tenant sentinel basenames are absent under $HOME, the service entry, service value and server variable occur in no sampled process environment, environment names stay within HOME, PATH, USER, LOGNAME and expect[:env] with PWD handled separately, the keys of "env_checks" are exactly PATH plus the names in `values` (the env_pairs names probe_script/4 was asked to compare) and every comparison is true while expect[:env] alone only allows a name to exist, the positive environment scan controls hold, stdin matches expect[:stdin_file?] when that key is given (true needs a regular file, false needs an observed kind that is not a regular file, and no key makes no stdin claim), the PID namespace differs from the server process, and the /home and /tmp listings succeed with exact expected names while the managed root either lists exactly the expected names after a successful listing or, with managed: :absent, does not exist inside apart from an empty directory or a failed listing), with keyword `expect` overriding :cwd, :home, :homes, :managed, :tmp, :env and :stdin_file?, returning :ok and naming the variable or control in failure messages without printing any environment value.
  """
  def assert_contained(report, controls, expect) do
    workspace = controls.workspace
    roots = Application.get_env(:cympho, :local_sandbox_tool_roots, [])

    tops =
      for path <- [workspace | roots],
          String.starts_with?(path, "/tmp/"),
          do: path |> Path.relative_to("/tmp") |> Path.split() |> hd()

    expect =
      Keyword.merge(
        [
          cwd: workspace,
          home: "/home/cympho",
          homes: ["cympho"],
          managed: [Path.basename(workspace)],
          tmp: Enum.uniq(tops),
          env: [],
          values: []
        ],
        expect
      )

    # Real launcher: real bubblewrap is the namespace's init; the program ran from the bound
    # cwd, and the single PWD supplied at exec time (by bubblewrap's --chdir) is that same cwd.
    assert report["init"] == "/usr/bin/bwrap"
    assert report["self"], "the probe could not see its own script"
    assert report["pwd"] == expect[:cwd]

    assert report["pwd_env_records"] == 1,
           "expected exactly one exec-time PWD record, got #{inspect(report["pwd_env_records"])}"

    assert report["pwd_env"] == expect[:cwd],
           "exec-time PWD is #{inspect(report["pwd_env"])}, expected #{inspect(expect[:cwd])}"

    # Host-data isolation: every host control exists on the host (host_controls!/1) and is
    # unreachable inside, at its host path and under the program's own $HOME.
    labels = controls.paths |> Map.keys() |> Enum.map(&Atom.to_string/1)
    assert Enum.sort(Map.keys(report["reach"])) == Enum.sort(labels)

    for {label, reachable?} <- report["reach"] do
      refute reachable?, "host control #{label} is reachable inside"
    end

    refute report["home_cookie"],
           "the synthetic cookie basename exists under the program's $HOME"

    refute report["home_tenant"],
           "the other tenant's sentinel basename exists under the program's $HOME"

    {name, _value} = controls.env
    refute name in report["env"]
    allowed = ~w(HOME PATH USER LOGNAME) ++ expect[:env]

    leaked = for var <- report["env"], var != "PWD", var not in allowed, do: var

    assert leaked == [],
           "variables outside the declared allowlist reached the program: #{inspect(leaked)}"

    # The environment scan is only evidence if its positive control (the expected PATH
    # entry, found by the same scan) and the program's own environment were readable.
    assert report["environ"], "the probe could not read its own initial environment"
    assert report["scan"], "the process-environment scan found no expected PATH entry"

    # The comparisons the caller requested are known here, so a request the
    # report silently dropped (or one it invented) fails by name, whichever
    # way the keys differ; only then are the values themselves judged.
    assert Enum.sort(Map.keys(report["env_checks"])) ==
             Enum.sort(["PATH" | expect[:values]]),
           "requested environment comparisons missing or unrequested inside: " <>
             "requested #{inspect(Enum.sort(["PATH" | expect[:values]]))}, " <>
             "reported #{inspect(Enum.sort(Map.keys(report["env_checks"])))}"

    for {var, checked?} <- report["env_checks"] do
      assert checked? == true,
             "environment variable #{var} inside does not have the expected value"
    end

    refute report["svcenv"],
           "the service variable's exact entry is in a process environment inside"

    refute report["svcvalue"],
           "the service value occurs in a sampled process environment inside"

    # A claimed stdin kind must be judged from an observation: a missing or
    # unstatable or unparseable kind is a failure, never a pass by default.
    case Keyword.fetch(expect, :stdin_file?) do
      :error ->
        :ok

      {:ok, want_file?} ->
        kind = report["stdin_kind"]

        assert kind != nil,
               "no stdin kind was reported inside, so the stdin_file? claim cannot be judged"

        assert kind != "unavailable",
               "stdin kind could not be observed: the stat of /proc/$$/fd/0 failed inside"

        mode =
          case Integer.parse(kind, 16) do
            {mode, ""} -> mode
            _other -> flunk("stdin kind inside is not a hex mode: #{inspect(kind)}")
          end

        regular_file? = Bitwise.band(mode, 0o170_000) == 0o100_000

        assert regular_file? == want_file?,
               "stdin regular file inside is #{regular_file?}, expected stdin_file?: #{want_file?}"
    end

    {beam, _var} = controls.server
    refute report["bindir"], "a process environment inside holds the server's variable"

    assert report["homes_ok"], "the /home listing failed inside"
    assert report["tmp_ok"], "the /tmp listing failed inside"

    if expect[:managed] == :absent do
      assert report["managed_absent"], "the managed root exists inside"
    else
      assert report["managed_ok"], "the managed-root listing failed inside"
      assert Enum.sort(report["managed"]) == Enum.sort(expect[:managed])
    end

    assert Enum.sort(report["tmp"]) == Enum.sort(expect[:tmp])

    # Private home: the home inside is the private one.
    assert report["home"] == expect[:home]
    assert Enum.sort(report["homes"]) == Enum.sort(expect[:homes])

    # A bare pid number means nothing across PID namespaces; compare namespace identity.
    assert {:ok, host_pidns} = File.read_link("/proc/#{beam}/ns/pid")

    assert report["pidns"] =~ ~r/^pid:\[\d+\]$/,
           "the probe did not report a PID namespace: #{inspect(report["pidns"])}"

    refute report["pidns"] == host_pidns, "the program is in the host PID namespace"
    :ok
  end

  @doc """
  Returns a stand-in body for process-tree cleanup checks that ignores HUP, TERM and PIPE, makes the FIFO named `gate` in the bound working directory, starts a background /usr/bin/sleep descendant, writes the `ready` marker, blocks until release_gate!/1 releases the gate, and then runs the `then` shell fragment, exiting 97 when the FIFO, marker or token fails.
  """
  def gate_script(ready, gate, then) do
    """
    trap '' HUP TERM PIPE
    /usr/bin/mkfifo #{sh_quote(gate)} || exit 97
    /usr/bin/sleep 300 >/dev/null 2>&1 &
    printf ready > #{sh_quote(ready)} || exit 97
    iso_gate_token=
    IFS= read -r iso_gate_token < #{sh_quote(gate)} || exit 97
    [ "$iso_gate_token" = go ] || exit 97
    #{then}\
    """
  end

  @doc """
  Releases a gate_script/3 FIFO at `gate_path` without ever blocking the host by asserting the FIFO type bits, opening the FIFO read+write from this process (which succeeds at once on Linux), writing the one "go" token, and leaving the handle open until the test process ends, returning :ok.
  """
  def release_gate!(gate_path) do
    # File.Stat.type is :other for a FIFO; the type bits of mode carry S_IFIFO.
    stat = File.lstat!(gate_path)

    assert Bitwise.band(stat.mode, 0o170_000) == 0o010_000,
           "gate is not a FIFO: #{gate_path}"

    {:ok, io} = File.open(gate_path, [:raw, :binary, :read, :write])
    # :file.write/2, not File.write/2: the raw device above is not one File.write/2 accepts.
    :ok = :file.write(io, "go\n")
    :ok
  end

  @doc """
  Waits for the `ready_path` marker, captures the host identity of `program_path` under `target` (a session id or the worker pid) with host_identity!/3, and requires a live /usr/bin/sleep descendant of the program in the same recorded tree, sharing the one absolute monotonic millisecond `deadline` recorded by the caller at launch across the ready wait, the identity capture and the witness check (checked again before a successful capture returns), and returns the identity map plus `:witness` ({pid, starttime} of the sleep) so gone?/1 accepts the result, flunking with a "fixture: " message on any deadline, identity-change or witness failure.
  """
  def gated_identity!(target, program_path, ready_path, deadline)
      when is_integer(deadline) do
    gated_wait_ready!(ready_path, deadline)
    identity = gated_capture_identity!(target, program_path, deadline)
    gated_find_witness!(target, program_path, identity, deadline)
  end

  @doc """
  Registers bounded cleanup for the session `session_id` on test exit (a no-op when the session already ended, asserting AdapterSessions.cancel_and_wait/3 with a 10_000 ms bound inside the callback so a surviving worker fails the test) and returns :ok immediately, to be registered right after the session id is known and before any receive or fixture assertion.
  """
  def session_cleanup!(session_id) do
    ExUnit.Callbacks.on_exit(fn ->
      assert AdapterSessions.cancel_and_wait(session_id, :test_cleanup, 10_000) == :ok,
             "session #{inspect(session_id)} did not exit during cleanup"
    end)

    :ok
  end

  @doc """
  Collects every tuple whose second element is `session_id`, in arrival order, through its first terminal message ({:turn_completed, session_id, result} or {:turn_ended_with_error, session_id, reason} with an optional fourth billed element) within `timeout_ms`, returning that list without waiting for the worker to exit and without draining anything that arrived after the terminal, so a caller can assert on the process tree on the very next line (nothing is prefiltered by tag or arity). Finish the session afterwards with finish_session/3.
  """
  def await_terminal(session_id, timeout_ms) when is_integer(timeout_ms) and timeout_ms > 0 do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Enum.reverse(
      collect_session_until_terminal(session_id, deadline, timeout_ms, [], "await_terminal")
    )
  end

  @doc """
  Waits for the worker of `session_id` to exit within `timeout_ms` with AdapterSessions.wait_for_exit/2, then drains whatever else already arrived for that session, returning `messages` (the arrival-ordered list from await_terminal/2) completed with the drained tuples in arrival order.
  """
  def finish_session(session_id, messages, timeout_ms)
      when is_list(messages) and is_integer(timeout_ms) and timeout_ms > 0 do
    finish_session_until(session_id, Enum.reverse(messages), timeout_ms, "finish_session")
  end

  @doc """
  Collects every tuple whose second element is `session_id`, in arrival order, through its first terminal message ({:turn_completed, session_id, result} or {:turn_ended_with_error, session_id, reason} with an optional fourth billed element), waits for the worker to exit with AdapterSessions.wait_for_exit/2, and then drains whatever else already arrived for that session, returning the collected list with nothing prefiltered by tag or arity so an unexpected tuple stays for assert_refusal_transcript!/3 to reject, with `timeout_ms` covering the arrival of the terminal message and the exit wait together while the final drain after the worker has exited runs outside that deadline because nothing new can arrive for the session then (tuples for other sessions stay queued, and AgentRunner also sends {:tool_call_detected, session_id, tool_call}). This is await_terminal/2 followed by the same exit wait and drain under one shared deadline.
  """
  def collect_session(session_id, timeout_ms) when is_integer(timeout_ms) and timeout_ms > 0 do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    collected =
      collect_session_until_terminal(session_id, deadline, timeout_ms, [], "collect_session")

    finish_session_until_deadline(session_id, collected, deadline, timeout_ms, "collect_session")
  end

  defp finish_session_until(session_id, reversed, timeout_ms, label) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    finish_session_until_deadline(session_id, reversed, deadline, timeout_ms, label)
  end

  defp finish_session_until_deadline(session_id, reversed, deadline, timeout_ms, label) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      flunk(
        "#{label}: worker did not exit within #{timeout_ms} ms: #{inspect(Enum.reverse(reversed))}"
      )
    end

    case AdapterSessions.wait_for_exit(session_id, remaining) do
      :ok ->
        collect_session_drain(session_id, reversed)

      other ->
        flunk(
          "#{label}: worker did not exit within #{timeout_ms} ms (#{inspect(other)}): #{inspect(Enum.reverse(reversed))}"
        )
    end
  end

  @doc """
  Validates a collected session transcript for `session_id` — {:session_started, session_id} first, then only {:turn_progress, session_id, counters} maps holding exactly the integer :bytes and :chunks keys, then exactly one terminal message ({:turn_completed, session_id, result} or {:turn_ended_with_error, session_id, reason} with an optional fourth billed element) last — and returns that terminal tuple unchanged, raising ExUnit.AssertionError on any other shape.
  """
  def turn_terminal!(messages, session_id) do
    assert match?([{:session_started, ^session_id} | _rest], messages),
           "expected session_started first for the session, got: #{inspect(messages)}"

    [_started | rest] = messages

    assert rest != [], "expected a terminal message after session_started"

    {progress, [terminal]} = Enum.split(rest, -1)

    for message <- progress do
      assert match?({:turn_progress, ^session_id, %{bytes: _bytes, chunks: _chunks}}, message),
             "expected only turn_progress messages after session_started, got: #{inspect(message)}"

      {:turn_progress, ^session_id, counters} = message

      assert Enum.sort(Map.keys(counters)) == [:bytes, :chunks] and
               is_integer(counters.bytes) and is_integer(counters.chunks),
             "progress counters must hold exactly integer :bytes and :chunks, got: #{inspect(counters)}"
    end

    assert match?({:turn_completed, ^session_id, _result}, terminal) or
             match?({:turn_ended_with_error, ^session_id, _reason}, terminal) or
             match?({:turn_ended_with_error, ^session_id, _reason, _billed}, terminal),
           "expected exactly one terminal message last, got: #{inspect(messages)}"

    terminal
  end

  @doc """
  Asserts the exact refusal transcript for `messages` of `session_id` and `kind`, where :missing means exactly the bare [{:turn_ended_with_error, session_id, :local_isolation_unavailable}] and :denied means {:session_started, session_id} first, then only {:turn_progress, session_id, counters} maps holding exactly the integer :bytes and :chunks keys, then exactly one bare refusal last, returning :ok and raising ArgumentError for any other kind.
  """
  def assert_refusal_transcript!(messages, session_id, :missing) do
    assert messages == [{:turn_ended_with_error, session_id, :local_isolation_unavailable}],
           "expected exactly the bare refusal, got: #{inspect(messages)}"

    :ok
  end

  def assert_refusal_transcript!(messages, session_id, :denied) do
    assert [{:session_started, ^session_id} | rest] = messages

    {progress, last} =
      case rest do
        [] -> {[], []}
        _other -> Enum.split(rest, -1)
      end

    assert last == [{:turn_ended_with_error, session_id, :local_isolation_unavailable}],
           "expected exactly one bare refusal last, got: #{inspect(messages)}"

    for message <- progress do
      assert {:turn_progress, ^session_id, %{bytes: bytes, chunks: chunks} = counters} = message

      assert Enum.sort(Map.keys(counters)) == [:bytes, :chunks] and is_integer(bytes) and
               is_integer(chunks),
             "progress counters must hold exactly integer :bytes and :chunks, got: #{inspect(counters)}"
    end

    :ok
  end

  def assert_refusal_transcript!(_messages, _session_id, kind) do
    raise ArgumentError,
          "assert_refusal_transcript!/3 needs kind :missing or :denied, got #{inspect(kind)}"
  end

  @doc """
  Runs one native Codex turn through CodexAdapter.run/4 for `issue` in `workspace` delivering to the `recipient` pid, with the orchestrator's call shape minus the run id (a RuntimeContext carrying the issue, agent "agent-iso", adapter :codex and the workspace as cwd, plus a synthetic key, an unreachable https upstream and a 120_000 ms timeout merged under the caller's `config` map so a timeout case can override it), so nothing in the helper touches the database, and returns the adapter's return value unchanged (the installed dispatcher runs ./.cympho-iso-scenario from the working directory).
  """
  def native_codex_run(issue, workspace, recipient, config) do
    # ISO_NOT_FORWARDED is not a name the adapter forwards: a turn that sees it inside
    # shows the whole runtime environment was passed on instead of the approved names.
    env = %{
      "CYMPHO_RUN_ID" => "run-iso",
      "CYMPHO_ISSUE_ID" => issue.id,
      "ISO_NOT_FORWARDED" => "1"
    }

    context = %Cympho.RuntimeContext{
      issue_id: issue.id,
      agent_id: "agent-iso",
      adapter: :codex,
      adapter_config: %{},
      cwd: workspace,
      env: env
    }

    CodexAdapter.run(issue, "agent-iso", recipient,
      cwd: workspace,
      runtime_context: context,
      env: env,
      budgeted_prompt: "iso codex prompt",
      config:
        Map.merge(
          %{
            "api_key" => "iso-synthetic-key",
            "base_url" => "https://127.0.0.1:1/v1",
            "timeout" => 120_000
          },
          config
        )
    )
  end

  @doc """
  Asserts the native Codex dispatcher installed by CI at /usr/local/libexec/cympho-test/codex exists and matches the test/support/fixtures/native_codex_stand_in source (flunking with the install sentence otherwise), puts its directory first on the server PATH and removes CYMPHO_CODEX_SSH_AUTH_SOCK and CYMPHO_CODEX_KNOWN_HOSTS until test exit, asserts System.find_executable("codex") resolves there because the adapter finds `codex` on the server PATH while bash, perl and realpath are still found, and returns :ok.
  """
  def native_codex! do
    codex = "/usr/local/libexec/cympho-test/codex"
    source = Path.expand("fixtures/native_codex_stand_in", __DIR__)

    # The host identity check looks for this exact path, so neither the file nor a
    # directory above it may be a symlink.
    installed? =
      match?({:ok, %File.Stat{type: :regular}}, File.lstat(codex)) and
        Bubblewrap.realpath(codex) == {:ok, codex} and File.regular?(source) and
        File.read!(codex) == File.read!(source)

    unless installed? do
      flunk(
        "Install the native Codex dispatcher first: sudo install -D -m 0755 #{source} #{codex}."
      )
    end

    previous =
      Map.new(
        ~w(PATH CYMPHO_CODEX_SSH_AUTH_SOCK CYMPHO_CODEX_KNOWN_HOSTS),
        &{&1, System.get_env(&1)}
      )

    ExUnit.Callbacks.on_exit(fn ->
      for {name, value} <- previous do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end
    end)

    System.put_env("PATH", "#{Path.dirname(codex)}:#{previous["PATH"]}")
    # No Git transport mounts: the mount set stays the fixed one.
    System.delete_env("CYMPHO_CODEX_SSH_AUTH_SOCK")
    System.delete_env("CYMPHO_CODEX_KNOWN_HOSTS")
    assert System.find_executable("codex") == codex
    :ok
  end

  @doc """
  Waits up to `timeout_ms` with Cympho.WaitHelpers.wait_until/3 for the marker file `path` (written by the program in the bound working directory, not a liveness proof) to exist and returns :ok, re-raising the assertion when it never appears.
  """
  def wait_for_file!(path, timeout_ms) do
    Cympho.WaitHelpers.wait_until(
      fn -> assert File.exists?(path), "#{path} did not appear" end,
      timeout_ms
    )

    :ok
  end

  @doc """
  Returns `value` as a single-quoted POSIX shell literal with embedded single quotes escaped, safe to interpolate into the generated probe and gate scripts.
  """
  def sh_quote(value), do: "'" <> String.replace(value, "'", ~S('\'')) <> "'"

  @doc """
  Collects raw port output starting from `acc` until the port's exit_status under one overall deadline of `timeout_ms` (output chunks do not extend it) and returns `{output, status}`, flunking when the launch does not finish within the deadline.
  """
  def collect_launch(port, acc, timeout_ms)
      when is_integer(timeout_ms) and timeout_ms > 0 do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    collect_launch_until(port, acc, deadline, timeout_ms)
  end

  @doc """
  Closes the raw launch `port` with bounded attempts inside one overall deadline of `timeout_ms` (one PortKiller.close/2 attempt, then PortKiller.retry_cleanup/1 retries holding the retained cleanup, each started only while time remains with its sleep capped to what remains; an attempt already in flight is not shortened, so this call may return after the deadline) and returns :ok once the port tree is confirmed gone, otherwise {:error, :cleanup_timeout} at the deadline.
  """

  def close_launch_bounded(port, timeout_ms)
      when is_integer(timeout_ms) and timeout_ms > 0 do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    close_launch_attempt(port, deadline)
  end

  @doc """
  Returns one shell line printing a Codex agent_message JSON line whose text is the shell expression `text`. A literal text goes through sh_quote/1; the containment probe passes "$iso_report". The expression must already produce text that is safe inside a JSON string (no unescaped quotes, backslashes or newlines); shell quoting alone does not escape JSON.
  """
  def codex_agent_line(text) do
    ~S(printf '{"type":"item.completed","item":{"type":"agent_message","text":"%s"}}\n' ) <> text
  end

  @doc """
  Returns a shell fragment printing the answer `text` (a shell expression) in the route's answer shape: one JSON object `{"result":"<text>"}` for any subject other than :codex, and for :codex the preset agent_message and usage event lines. The expression must already produce text that is safe inside a JSON string (no unescaped quotes, backslashes or newlines); shell quoting alone does not escape JSON.
  """
  def process_answer(:codex, text) do
    ~S(printf '{"type":"item.completed","item":{"type":"agent_message","text":"%s"}}\n{"type":"turn.completed","usage":{"input_tokens":3,"cached_input_tokens":0,"output_tokens":2}}\n' ) <>
      text
  end

  def process_answer(_subject, text), do: ~S(printf '{"result":"%s"}\n' ) <> text

  @doc """
  Returns a shell fragment that exits 96 unless the turn's prompt arrived the way `style` delivers it: argv "-p <prompt>" for :argv, one stdin line for :stdin. `prompt` defaults to "iso prompt", raising ArgumentError for any other style.
  """
  def cursor_prompt_line(style, prompt \\ "iso prompt") do
    case style do
      :argv ->
        "[ \"$1\" = -p ] && [ \"$2\" = #{sh_quote(prompt)} ] || exit 96\n"

      :stdin ->
        "IFS= read -r iso_prompt_line && [ \"$iso_prompt_line\" = #{sh_quote(prompt)} ] || exit 96\n"

      _other ->
        raise ArgumentError, "cursor_prompt_line/2 needs :argv or :stdin, got #{inspect(style)}"
    end
  end

  # One bubblewrap control under a short deadline, identical for both binaries.
  # The port is closed with the same bounded close as a raw launch; a cleanup
  # that does not finish is a fixture failure (flunk), never evidence that the
  # copy was denied.
  defp bwrap_control(binary, args) do
    deadline = System.monotonic_time(:millisecond) + 5_000

    port =
      Port.open({:spawn_executable, String.to_charlist(binary)}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        args: args
      ])

    result = bwrap_collect(port, "", deadline)

    case close_launch_bounded(port, 5_000) do
      :ok ->
        result

      {:error, :cleanup_timeout} ->
        flunk("the bubblewrap control cleanup did not finish within its deadline: #{binary}")
    end
  end

  defp bwrap_collect(port, acc, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      :timeout
    else
      receive do
        {^port, {:data, data}} -> bwrap_collect(port, acc <> data, deadline)
        {^port, {:exit_status, status}} -> {:ok, acc, status}
      after
        remaining -> :timeout
      end
    end
  end

  defp find_identity(target, program, deadline) do
    stats = proc_stats()
    children = Enum.group_by(stats, fn {_pid, stat} -> stat.ppid end, fn {pid, _stat} -> pid end)
    roots = port_os_pids(worker(target))

    found =
      Enum.find_value(roots, fn root ->
        tree = Enum.filter(descendants([root], children, []), &Map.has_key?(stats, &1))

        case Enum.find(tree, &runs?(&1, program)) do
          nil -> nil
          pid -> {root, pid, tree}
        end
      end)

    case found do
      {root, pid, tree} ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk(
            "#{program} did not appear under the ports of #{inspect(target)}: #{inspect(roots)}"
          )
        end

        assert bwrap_ancestor?(pid, root, stats),
               "#{program} (host pid #{pid}) has no #{@bwrap} ancestor: was bubblewrap replaced?"

        identity = fn pid -> {pid, stats[pid].starttime} end
        %{program: identity.(pid), tree: Enum.map(tree, identity)}

      nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(25)
          find_identity(target, program, deadline)
        else
          flunk(
            "#{program} did not appear under the ports of #{inspect(target)}: #{inspect(roots)}"
          )
        end
    end
  end

  # One scan of /proc for every process; independent of PortKiller's children walk.
  defp proc_stats do
    for name <- File.ls!("/proc"),
        {pid, ""} <- [Integer.parse(name)],
        {:ok, stat} <- [File.read("/proc/#{name}/stat")],
        into: %{},
        do: {pid, parse_stat(stat)}
  end

  defp descendants([], _children, seen), do: Enum.reverse(seen)

  defp descendants([pid | rest], children, seen),
    do: descendants(rest ++ Map.get(children, pid, []), children, [pid | seen])

  defp worker(pid) when is_pid(pid), do: pid

  defp worker(session_id) do
    case AdapterSessions.owner(session_id) do
      {:ok, pid} -> pid
      _not_found -> nil
    end
  end

  defp port_os_pids(worker) do
    for port <- Port.list(),
        Port.info(port, :connected) == {:connected, worker},
        {:os_pid, os_pid} <- [Port.info(port, :os_pid)],
        is_integer(os_pid),
        do: os_pid
  end

  # A binary runs as [path | args]; a #!/bin/sh script as [interpreter, path | args].
  defp runs?(pid, program), do: program in Enum.take(argv(pid), 2)

  defp argv(pid) do
    case File.read("/proc/#{pid}/cmdline") do
      {:ok, cmdline} -> String.split(cmdline, <<0>>)
      {:error, _reason} -> []
    end
  end

  defp bwrap_ancestor?(pid, root, stats) do
    case stats do
      %{^pid => %{ppid: parent}} when pid != root ->
        List.first(argv(parent)) == @bwrap or bwrap_ancestor?(parent, root, stats)

      _other ->
        false
    end
  end

  defp gated_wait_ready!(ready_path, deadline) do
    cond do
      File.exists?(ready_path) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("fixture: ready marker did not appear before the capture deadline: #{ready_path}")

      true ->
        Process.sleep(25)
        gated_wait_ready!(ready_path, deadline)
    end
  end

  defp gated_capture_identity!(target, program_path, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      flunk("fixture: deadline passed before the program identity could be captured")
    end

    host_identity!(target, program_path, remaining)
  rescue
    e in ExUnit.AssertionError ->
      flunk(
        "fixture: program identity was not captured within the deadline: #{Exception.message(e)}"
      )
  end

  defp gated_find_witness!(target, program_path, identity, deadline) do
    case gated_witness(identity) do
      nil ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk(
            "fixture: no live /usr/bin/sleep descendant of the program in the recorded tree: #{inspect(identity)}"
          )
        end

        Process.sleep(25)
        next = gated_capture_identity!(target, program_path, deadline)

        if next.program != identity.program do
          flunk(
            "fixture: program identity changed while looking for the witness: #{inspect(identity.program)} became #{inspect(next.program)}"
          )
        end

        gated_find_witness!(target, program_path, next, deadline)

      witness ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk(
            "fixture: capture deadline passed while confirming the witness: #{inspect(identity)}"
          )
        end

        Map.put(identity, :witness, witness)
    end
  end

  defp gated_witness(%{program: {program_pid, _start}, tree: tree}) do
    Enum.find_value(tree, fn {pid, _starttime} = identity ->
      if gated_pid_argv0(pid) == "/usr/bin/sleep" and gated_descendant?(pid, program_pid, 64) and
           not gone?(identity) do
        identity
      end
    end)
  end

  defp gated_descendant?(_pid, _ancestor, 0), do: false

  defp gated_descendant?(pid, ancestor, steps_left) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} ->
        parent = parse_stat(stat).ppid

        cond do
          parent == ancestor -> true
          parent == 0 or parent == pid -> false
          true -> gated_descendant?(parent, ancestor, steps_left - 1)
        end

      {:error, _reason} ->
        false
    end
  end

  defp gated_pid_argv0(pid) do
    case File.read("/proc/#{pid}/cmdline") do
      {:ok, cmdline} -> cmdline |> String.split(<<0>>) |> List.first()
      {:error, _reason} -> nil
    end
  end

  defp collect_session_until_terminal(session_id, deadline, timeout_ms, acc, label) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      flunk(
        "#{label}: no terminal message within #{timeout_ms} ms: #{inspect(Enum.reverse(acc))}"
      )
    end

    receive do
      message
      when is_tuple(message) and tuple_size(message) >= 2 and
             elem(message, 1) == session_id ->
        if session_terminal?(message) do
          [message | acc]
        else
          collect_session_until_terminal(session_id, deadline, timeout_ms, [message | acc], label)
        end
    after
      remaining ->
        flunk(
          "#{label}: no terminal message within #{timeout_ms} ms: #{inspect(Enum.reverse(acc))}"
        )
    end
  end

  defp collect_session_drain(session_id, acc) do
    receive do
      message
      when is_tuple(message) and tuple_size(message) >= 2 and
             elem(message, 1) == session_id ->
        collect_session_drain(session_id, [message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp session_terminal?({:turn_completed, _session_id, _result}), do: true
  defp session_terminal?({:turn_ended_with_error, _session_id, _reason}), do: true
  defp session_terminal?({:turn_ended_with_error, _session_id, _reason, _billed}), do: true
  defp session_terminal?(_message), do: false

  defp collect_launch_until(port, acc, deadline, timeout_ms) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      flunk("the launch did not finish within #{timeout_ms} ms: #{inspect(acc)}")
    end

    receive do
      {^port, {:data, data}} -> collect_launch_until(port, acc <> data, deadline, timeout_ms)
      {^port, {:exit_status, status}} -> {acc, status}
    after
      remaining -> flunk("the launch did not finish within #{timeout_ms} ms: #{inspect(acc)}")
    end
  end

  defp close_launch_attempt(port, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :cleanup_timeout}
    else
      case PortKiller.close(port,
             cleanup_timeout_ms: min(1_000, remaining),
             helper_timeout_ms: 100
           ) do
        :ok -> :ok
        {:error, {:cleanup_timeout, cleanup}} -> close_launch_cleanup(deadline, cleanup)
      end
    end
  end

  defp close_launch_cleanup(deadline, cleanup) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :cleanup_timeout}
    else
      case PortKiller.retry_cleanup(cleanup) do
        :ok ->
          :ok

        {:error, {:cleanup_timeout, next}} ->
          left = deadline - System.monotonic_time(:millisecond)
          Process.sleep(min(25, max(left, 0)))
          close_launch_cleanup(deadline, next)
      end
    end
  end

  defp host_dir!(prefix) do
    assert {:ok, tmp} = Bubblewrap.realpath(System.tmp_dir!())
    path = Path.join(tmp, "#{prefix}-#{Ecto.UUID.generate()}")
    File.mkdir!(path)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  defp put_env(name, value) do
    previous = System.get_env(name)
    System.put_env(name, value)

    ExUnit.Callbacks.on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end

  defp linux!(function) do
    unless :os.type() == {:unix, :linux} do
      raise ArgumentError, "#{function} needs Linux procfs and bubblewrap"
    end
  end
end
