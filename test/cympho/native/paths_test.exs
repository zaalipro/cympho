defmodule Cympho.Native.PathsTest do
  use ExUnit.Case, async: true

  alias Cympho.Native.Paths

  @outside "Path is outside the issue workspace."
  @link "Path contains a symbolic link; Native file tools do not follow links."
  @unchecked "Path could not be checked; nothing was read or changed."
  @git "Native file tools do not write inside .git."

  setup do
    ws = Path.join(System.tmp_dir!(), "native-ws-#{System.unique_integer([:positive])}")
    File.mkdir_p!(ws)
    on_exit(fn -> File.rm_rf!(ws) end)
    %{ws: ws}
  end

  test "rejects paths outside the workspace", %{ws: ws} do
    for path <- ["../x", "/etc/passwd", "a\0b", "", ".", "a/./b", "a//b", "a/"],
        mode <- [:read, :write] do
      assert Paths.resolve(ws, path, mode) == {:error, @outside}, inspect({path, mode})
    end
  end

  test "a file used as a directory cannot be checked", %{ws: ws} do
    File.write!(Path.join(ws, "f.txt"), "x")
    assert Paths.resolve(ws, "f.txt/x", :read) == {:error, @unchecked}
  end

  test "a symbolic link in the path is refused", %{ws: ws} do
    File.ln_s!(System.tmp_dir!(), Path.join(ws, "link"))
    assert Paths.resolve(ws, "link/x", :read) == {:error, @link}
    assert Paths.resolve(ws, "link/x", :write) == {:error, @link}
  end

  test "a leading ./ resolves like the path without it", %{ws: ws} do
    assert Paths.resolve(ws, "./new/f.ex", :write) ==
             {:ok, Path.join(Path.expand(ws), "new/f.ex")}

    assert Paths.resolve(ws, "./.git/config", :write) == {:error, @git}

    for path <- ["./", "./..", "./../x", "./a//b"], mode <- [:read, :write] do
      assert Paths.resolve(ws, path, mode) == {:error, @outside}, inspect({path, mode})
    end

    File.ln_s!(System.tmp_dir!(), Path.join(ws, "link"))
    assert Paths.resolve(ws, "./link/x", :read) == {:error, @link}
  end

  test ".git is readable but not writable", %{ws: ws} do
    assert Paths.resolve(ws, ".git/config", :write) == {:error, @git}
    assert {:ok, _full} = Paths.resolve(ws, ".git/config", :read)
  end

  test "a new nested path resolves inside the workspace", %{ws: ws} do
    assert Paths.resolve(ws, "new/dir/f.ex", :write) ==
             {:ok, Path.join(Path.expand(ws), "new/dir/f.ex")}
  end
end
