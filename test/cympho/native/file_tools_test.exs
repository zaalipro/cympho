defmodule Cympho.Native.FileToolsTest do
  use ExUnit.Case, async: true

  alias Cympho.Native.{Broker, FileTools, Run}

  @two_mb 2_097_152
  @stop_note "\n[stopped at 2 MB; continue with a larger offset]"
  @read_only "The workspace is read-only in planning and ask mode."

  setup do
    ws = Path.join(System.tmp_dir!(), "native-ws-#{System.unique_integer([:positive])}")
    File.mkdir_p!(ws)
    on_exit(fn -> File.rm_rf!(ws) end)

    n = System.unique_integer([:positive])

    run = %Run{
      company_id: "c",
      agent_id: "a",
      issue_id: "i-#{n}",
      workspace: ws,
      read_only?: false,
      run_id: nil,
      session_id: make_ref(),
      issue: %{id: "i-#{n}"},
      context: nil,
      options: Cympho.Native.Options.defaults(),
      defaults: Cympho.Native.Defaults.effective(nil),
      secrets: ["SENTINEL-SECRET-1"],
      secret_keys: [],
      env: %{},
      usage: Cympho.Native.Usage.new()
    }

    {:ok, owner} = Broker.open(run, self())
    run = %{run | owner: owner}
    on_exit(fn -> Broker.close(Run.server_id(run), owner) end)

    %{ws: ws, run: run}
  end

  describe "basics" do
    test "write then read round trip", %{run: run} do
      assert FileTools.write_file(run, %{"path" => "a.txt", "content" => "hi"}) ==
               {:ok, "Wrote a.txt (2 bytes)."}

      assert FileTools.read_file(run, %{"path" => "a.txt"}) == {:ok, "hi"}
    end

    test "read of a directory or a missing file", %{ws: ws, run: run} do
      File.mkdir_p!(Path.join(ws, "d"))
      assert FileTools.read_file(run, %{"path" => "d"}) == {:error, "Not a regular file."}

      assert FileTools.read_file(run, %{"path" => "nope.txt"}) ==
               {:error, "File not found: nope.txt."}
    end

    test "a file over 2 MB needs offset and limit", %{ws: ws, run: run} do
      File.write!(Path.join(ws, "big.txt"), "first\n" <> String.duplicate("x", @two_mb + 1 - 6))

      assert FileTools.read_file(run, %{"path" => "big.txt"}) ==
               {:error, "File is larger than 2 MB; use offset and limit, or search_files."}

      assert FileTools.read_file(run, %{"path" => "big.txt", "offset" => 1, "limit" => 1}) ==
               {:ok, "first\n"}
    end

    test "a read-only run cannot write or edit", %{ws: ws, run: run} do
      File.write!(Path.join(ws, "a.txt"), "aa")
      run = %{run | read_only?: true}

      assert FileTools.write_file(run, %{"path" => "a.txt", "content" => "x"}) ==
               {:error, @read_only}

      assert FileTools.edit_file(run, %{
               "path" => "a.txt",
               "old_string" => "aa",
               "new_string" => "b"
             }) == {:error, @read_only}
    end

    test "tools/1 names the five tools" do
      assert Enum.map(FileTools.tools("native:c:a:i"), & &1.name) ==
               ["read_file", "write_file", "edit_file", "search_files", "list_files"]
    end
  end

  describe "edit_file and search" do
    test "edit messages", %{ws: ws, run: run} do
      File.write!(Path.join(ws, "a.txt"), "aa aa")
      edit = fn args -> FileTools.edit_file(run, Map.merge(%{"path" => "a.txt"}, args)) end

      assert edit.(%{"old_string" => "zz", "new_string" => "b"}) ==
               {:error, "old_string was not found in the file."}

      assert edit.(%{"old_string" => "aa", "new_string" => "b"}) ==
               {:error,
                "old_string matches 2 places; pass replace_all: true or include more surrounding text."}

      assert edit.(%{"old_string" => "", "new_string" => "b"}) ==
               {:error, "old_string must not be empty."}

      assert edit.(%{"old_string" => "aa", "new_string" => "b", "replace_all" => true}) ==
               {:ok, "Edited a.txt (2 replacement(s))."}

      assert File.read!(Path.join(ws, "a.txt")) == "b b"
    end

    test ". ./ and empty mean the workspace root for list and search", %{ws: ws, run: run} do
      File.write!(Path.join(ws, "a.txt"), "hello\n")
      File.mkdir_p!(Path.join(ws, ".git"))
      File.write!(Path.join(ws, ".git/config"), "hello")

      for p <- [".", "./", ""] do
        assert FileTools.list_files(run, %{"path" => p}) == {:ok, "a.txt"}

        assert FileTools.search_files(run, %{"pattern" => "hello", "path" => p}) ==
                 {:ok, "a.txt:1: hello"}
      end

      assert FileTools.read_file(run, %{"path" => "./a.txt"}) == {:ok, "hello\n"}

      assert FileTools.write_file(run, %{"path" => ".", "content" => "x"}) ==
               {:error, "Path is outside the issue workspace."}

      assert FileTools.list_files(run, %{"path" => "./.."}) ==
               {:error, "Path is outside the issue workspace."}
    end

    test "search_files results", %{ws: ws, run: run} do
      File.write!(Path.join(ws, "a.txt"), "hello\nother\n")
      File.write!(Path.join(ws, "b.txt"), "say hello\n")

      assert FileTools.search_files(run, %{"pattern" => "hello"}) ==
               {:ok, "a.txt:1: hello\nb.txt:1: say hello"}

      assert {:error, "Invalid regular expression:" <> _} =
               FileTools.search_files(run, %{"pattern" => "("})

      assert FileTools.search_files(run, %{"pattern" => "absent"}) == {:ok, "No matches."}
    end

    test "a long matching line is redacted whole, then cut", %{ws: ws, run: run} do
      line =
        String.duplicate("x", 290) <> "SENTINEL-SECRET-1" <> String.duplicate("y", 400 - 307)

      assert String.length(line) == 400
      File.write!(Path.join(ws, "a.txt"), line <> "\n")

      assert {:ok, "a.txt:1: " <> text} = FileTools.search_files(run, %{"pattern" => "x"})
      assert text =~ "[REDACTED]"
      refute text =~ "SENTINEL"
      assert String.length(text) <= 300
    end

    test "list_files skips .git and links", %{ws: ws, run: run} do
      File.mkdir_p!(Path.join(ws, ".git"))
      File.write!(Path.join(ws, ".git/config"), "x")
      File.write!(Path.join(ws, "a.txt"), "x")
      File.ln_s!(Path.join(ws, "a.txt"), Path.join(ws, "link"))

      assert FileTools.list_files(run, %{}) == {:ok, "a.txt"}
    end

    test "list_files stops at 1000 entries", %{ws: ws, run: run} do
      for i <- 1..1001, do: File.write!(Path.join(ws, "f#{i}.txt"), "")

      assert {:ok, text} = FileTools.list_files(run, %{})
      assert String.ends_with?(text, "[stopped at 1000 entries]")
    end
  end

  describe "limits" do
    test "a FIFO is not a regular file and does not block", %{ws: ws, run: run} do
      {_, 0} = System.cmd("mkfifo", [Path.join(ws, "p")])

      assert FileTools.read_file(run, %{"path" => "p"}) == {:error, "Not a regular file."}

      assert FileTools.write_file(run, %{"path" => "p", "content" => "x"}) ==
               {:error, "Not a regular file."}

      assert FileTools.edit_file(run, %{"path" => "p", "old_string" => "a", "new_string" => "b"}) ==
               {:error, "Not a regular file."}
    end

    test "offset and limit arguments", %{ws: ws, run: run} do
      File.write!(Path.join(ws, "a.txt"), "1\n2\n3\n4\n")

      assert FileTools.read_file(run, %{"path" => "a.txt", "offset" => 3}) == {:ok, "3\n4\n"}

      assert FileTools.read_file(run, %{"path" => "a.txt", "offset" => 0}) ==
               {:error, "offset must be a positive integer."}

      assert FileTools.read_file(run, %{"path" => "a.txt", "limit" => "5"}) ==
               {:error, "limit must be a positive integer."}
    end

    test "a single huge line read with offset stops at 2 MB", %{ws: ws, run: run} do
      File.write!(Path.join(ws, "a.txt"), String.duplicate("x", 2_097_200))

      assert {:ok, text} = FileTools.read_file(run, %{"path" => "a.txt", "offset" => 1})
      assert byte_size(text) <= @two_mb
      assert String.ends_with?(text, @stop_note)
    end

    test "a secret straddling the raw cut is dropped", %{ws: ws, run: run} do
      content =
        String.duplicate("x", 2_097_140) <> "SENTINEL-SECRET-1" <> String.duplicate("y", 100)

      File.write!(Path.join(ws, "a.txt"), content)

      assert {:ok, text} = FileTools.read_file(run, %{"path" => "a.txt", "offset" => 1})
      refute text =~ "SENT"
      assert String.ends_with?(text, @stop_note)
    end

    test "the raw-cut secret drop survives formatting with a short suffix" do
      assert Run.bounded_text(
               "safe prefix text SENTINEL-S",
               100,
               "|",
               ["SENTINEL-SECRET-1"],
               true
             ) ==
               "safe prefi|"
    end

    test "an edit whose result exceeds 2 MB changes nothing", %{ws: ws, run: run} do
      path = Path.join(ws, "a.txt")
      content = String.duplicate("x", 2_000_000) <> "MARK"
      File.write!(path, content)

      assert FileTools.edit_file(run, %{
               "path" => "a.txt",
               "old_string" => "MARK",
               "new_string" => String.duplicate("y", 200_000)
             }) == {:error, "The edited file would be larger than 2 MB; nothing was changed."}

      assert File.read!(path) == content
    end
  end

  describe "writes and arguments" do
    test "a temp-name collision fails without touching either file", %{ws: ws} do
      full = Path.join(ws, "a.txt")
      tmp = Path.join(ws, "a.txt.tmp")
      File.write!(full, "orig")
      File.write!(tmp, "keep")

      assert FileTools.write_atomic(full, "x", tmp) == :error
      assert File.read!(tmp) == "keep"
      assert File.read!(full) == "orig"
    end

    test "edit and overwrite keep an executable bit", %{ws: ws, run: run} do
      path = Path.join(ws, "gradlew")
      File.write!(path, "echo a\n")
      File.chmod!(path, 0o755)
      mode = fn -> Bitwise.band(File.stat!(path).mode, 0o777) end

      assert {:ok, _} =
               FileTools.edit_file(run, %{
                 "path" => "gradlew",
                 "old_string" => "a",
                 "new_string" => "b"
               })

      assert mode.() == 0o755

      assert {:ok, _} = FileTools.write_file(run, %{"path" => "gradlew", "content" => "echo c\n"})
      assert mode.() == 0o755
    end

    test "argument type messages", %{ws: ws, run: run} do
      File.write!(Path.join(ws, "a.txt"), "aa")

      assert FileTools.read_file(run, %{"path" => 5}) == {:error, "path must be a string."}

      assert FileTools.edit_file(run, %{
               "path" => "a.txt",
               "old_string" => "aa",
               "new_string" => "b",
               "replace_all" => "yes"
             }) == {:error, "replace_all must be true or false."}
    end

    test "a secret in a file is redacted on read", %{ws: ws, run: run} do
      File.write!(Path.join(ws, "a.txt"), "key=SENTINEL-SECRET-1\n")

      assert {:ok, text} = FileTools.read_file(run, %{"path" => "a.txt"})
      assert text =~ "[REDACTED]"
      refute text =~ "SENTINEL-SECRET-1"
    end

    test "concurrent writes leave one complete content", %{ws: ws, run: run} do
      a = String.duplicate("a", 500_000)
      b = String.duplicate("b", 500_000)

      [a, b]
      |> Enum.map(fn content ->
        Task.async(fn ->
          FileTools.write_file(run, %{"path" => "c.txt", "content" => content})
        end)
      end)
      |> Enum.each(fn task -> assert {:ok, _} = Task.await(task) end)

      assert File.read!(Path.join(ws, "c.txt")) in [a, b]
    end
  end

  test "a revoke while the lock is held stops a waiting tool", %{ws: ws, run: run} do
    test = self()

    holder =
      spawn(fn ->
        Run.with_lock(run, fn ->
          send(test, :locked)

          receive do
            :go -> :ok
          end
        end)
      end)

    assert_receive :locked

    task =
      Task.async(fn -> FileTools.write_file(run, %{"path" => "late.txt", "content" => "x"}) end)

    # Revoke only once the writer is waiting inside :global.trans for the held lock.
    waiting? = fn ->
      case Process.info(task.pid, :current_stacktrace) do
        {:current_stacktrace, frames} -> Enum.any?(frames, &match?({:global, :trans, _, _}, &1))
        nil -> false
      end
    end

    assert Enum.any?(1..200, fn _ -> waiting?.() or (Process.sleep(10) && false) end)

    :ok = Broker.revoke(Run.server_id(run), run.owner)
    send(holder, :go)

    assert Task.await(task) == {:error, "The run was stopped; the tool was not run."}
    refute File.exists?(Path.join(ws, "late.txt"))
  end
end
