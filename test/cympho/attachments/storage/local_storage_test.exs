defmodule Cympho.Attachments.Storage.LocalStorageTest.LogRelay do
  def log(event, %{config: %{to: to, ref: ref}}) do
    send(to, {:log_event, ref, event})
    :ok
  end
end

defmodule Cympho.Attachments.Storage.LocalStorageTest do
  use Cympho.DataCase, async: false

  alias Cympho.Attachments.Storage.LocalStorage

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    previous_upload_dir = Application.fetch_env(:cympho, :uploads_dir)
    upload_dir = Path.join(tmp, "uploads")
    Application.put_env(:cympho, :uploads_dir, upload_dir)

    on_exit(fn ->
      case previous_upload_dir do
        {:ok, value} -> Application.put_env(:cympho, :uploads_dir, value)
        :error -> Application.delete_env(:cympho, :uploads_dir)
      end

      File.rm_rf!(tmp)
    end)

    {:ok, upload_dir: upload_dir}
  end

  describe "store_file/2" do
    test "stores a file and returns the relative path", %{upload_dir: upload_dir, tmp_dir: tmp} do
      issue_id = Ecto.UUID.generate()

      tmp_path = Path.join(tmp, "source.txt")

      File.write!(tmp_path, "test content")

      upload = %Plug.Upload{
        filename: "test.txt",
        path: tmp_path,
        content_type: "text/plain"
      }

      assert {:ok, relative_path} = LocalStorage.store_file(upload, issue_id)
      assert relative_path =~ issue_id
      assert relative_path =~ ".txt"

      full_path = Path.join([upload_dir, relative_path])
      assert File.exists?(full_path)

      assert {:ok, content} = File.read(full_path)
      assert content == "test content"

      File.rm!(tmp_path)
    end

    test "creates nested directory structure", %{upload_dir: upload_dir, tmp_dir: tmp} do
      issue_id = Ecto.UUID.generate()

      tmp_path = Path.join(tmp, "source.jpg")

      File.write!(tmp_path, <<0xFF, 0xD8>>)

      upload = %Plug.Upload{
        filename: "image.jpg",
        path: tmp_path,
        content_type: "image/jpeg"
      }

      assert {:ok, relative_path} = LocalStorage.store_file(upload, issue_id)

      full_path = Path.join([upload_dir, relative_path])
      assert File.exists?(full_path)

      File.rm!(tmp_path)
    end

    test "returns error for invalid issue_id", %{tmp_dir: tmp} do
      tmp_path = Path.join(tmp, "source.txt")

      File.write!(tmp_path, "test")

      upload = %Plug.Upload{
        filename: "test.txt",
        path: tmp_path,
        content_type: "text/plain"
      }

      assert {:error, :invalid_issue_id} =
               LocalStorage.store_file(upload, "not-a-uuid")

      File.rm!(tmp_path)
    end
  end

  describe "read_file/1" do
    test "reads a stored file", %{tmp_dir: tmp} do
      issue_id = Ecto.UUID.generate()

      tmp_path = Path.join(tmp, "source.txt")

      File.write!(tmp_path, "test content")

      upload = %Plug.Upload{
        filename: "test.txt",
        path: tmp_path,
        content_type: "text/plain"
      }

      {:ok, relative_path} = LocalStorage.store_file(upload, issue_id)

      assert {:ok, content} = LocalStorage.read_file(relative_path)
      assert content == "test content"

      File.rm!(tmp_path)
    end

    test "returns error for non-existent file" do
      assert {:error, :enoent} =
               LocalStorage.read_file("non-existent/file.txt")
    end
  end

  describe "delete_file/1" do
    test "deletes a stored file", %{upload_dir: upload_dir, tmp_dir: tmp} do
      issue_id = Ecto.UUID.generate()

      tmp_path = Path.join(tmp, "source.txt")

      File.write!(tmp_path, "test content")

      upload = %Plug.Upload{
        filename: "test.txt",
        path: tmp_path,
        content_type: "text/plain"
      }

      {:ok, relative_path} = LocalStorage.store_file(upload, issue_id)

      full_path = Path.join([upload_dir, relative_path])
      assert File.exists?(full_path)

      assert :ok = LocalStorage.delete_file(relative_path)
      refute File.exists?(full_path)

      File.rm!(tmp_path)
    end

    test "returns :ok for non-existent file" do
      assert :ok = LocalStorage.delete_file("non-existent/file.txt")
    end
  end

  describe "public_url/1" do
    test "returns the public URL for a file" do
      relative_path = "issue-id-123/file.txt"

      assert LocalStorage.public_url(relative_path) ==
               "/uploads/#{relative_path}"
    end
  end

  describe "checking stored entries" do
    for kind <- [:file_link, :directory_link, :hard_link, :directory, :pipe, :regular_parent] do
      test "refuses an unsafe #{kind} without touching it", %{upload_dir: uploads, tmp_dir: tmp} do
        kind = unquote(kind)
        outside = Path.join(tmp, "outside")
        sentinel = Path.join(outside, "private-fixture.txt")
        key = "fixture-dir/private-fixture.txt"
        path = Path.join(uploads, key)
        File.mkdir_p!(outside)
        File.write!(sentinel, "outside text")
        File.mkdir_p!(uploads)

        {entry, expected_type} = unsafe_entry(kind, path, sentinel)
        original = File.lstat!(entry)

        # Opening the named pipe read-write never blocks; removing the
        # path while it is held open releases a blocked reader with
        # end-of-file.
        release_pipe = fn ->
          {_output, _status} =
            System.cmd("/bin/sh", [
              "-c",
              ~s|[ -p "$1" ] && exec 3<>"$1" && rm -f "$1"|,
              "sh",
              entry
            ])
        end

        # The named pipe is the entry whose type is :other.
        pipe? = original.type == :other

        if pipe?, do: on_exit(release_pipe)

        if pipe? do
          task =
            Task.async(fn ->
              receive do
                :go -> LocalStorage.read_file(key)
              end
            end)

          assert_unsafe_warning(
            fn ->
              send(task.pid, :go)

              case Task.yield(task, 2_000) do
                {:ok, result} ->
                  assert result == {:error, :enoent}

                nil ->
                  release_pipe.()

                  case Task.yield(task, 2_000) do
                    nil -> Process.exit(task.pid, :kill)
                    _finished -> :ok
                  end

                  flunk("read_file/1 blocked on the named pipe instead of refusing it")
              end
            end,
            task.pid
          )
        else
          assert_unsafe_warning(fn ->
            assert LocalStorage.read_file(key) == {:error, :enoent}
          end)
        end

        assert_unsafe_warning(fn ->
          assert LocalStorage.delete_file(key) == {:error, :unsafe_attachment}
        end)

        assert %File.Stat{type: ^expected_type} = remaining = File.lstat!(entry)
        assert remaining.inode == original.inode
        assert remaining.links == original.links
        assert File.read!(sentinel) == "outside text"
      end
    end

    test "treats a missing directory and a missing leaf as absent", %{upload_dir: uploads} do
      File.mkdir_p!(Path.join(uploads, "present"))

      for key <- ["missing/brief.md", "present/brief.md"] do
        assert LocalStorage.read_file(key) == {:error, :enoent}
        assert LocalStorage.delete_file(key) == :ok
      end
    end

    test "refuses malformed keys before using them", %{upload_dir: uploads, tmp_dir: tmp} do
      safe_path = Path.join(uploads, "a/x")
      File.mkdir_p!(Path.dirname(safe_path))
      File.write!(safe_path, "keep this file")

      # Ordinary files exactly where "../x" and "a/b/c" would resolve if the
      # syntax check accepted them; both stay inside this test's tmp_dir.
      escape_path = Path.join(tmp, "x")
      File.mkdir_p!(Path.dirname(escape_path))
      File.write!(escape_path, "escape target bytes")

      nested_path = Path.join(uploads, "a/b/c")
      File.mkdir_p!(Path.dirname(nested_path))
      File.write!(nested_path, "nested target bytes")

      # "missing/.." names no existing directory, so only the syntax check
      # can refuse it; a plain miss would let delete_file return :ok.
      for key <- [
            "",
            "a",
            "a/b/c",
            "../x",
            "a/..",
            "missing/..",
            "/a/x",
            "a/\0",
            "./x",
            "a/.",
            "a/",
            "a//x"
          ] do
        assert_unsafe_warning(fn ->
          assert LocalStorage.read_file(key) == {:error, :enoent}
        end)

        assert_unsafe_warning(fn ->
          assert LocalStorage.delete_file(key) == {:error, :unsafe_attachment}
        end)

        assert File.read!(safe_path) == "keep this file"
      end

      assert File.read!(escape_path) == "escape target bytes"
      assert File.read!(nested_path) == "nested target bytes"
    end

    test "reads and deletes a regular file with a plain filename", %{upload_dir: uploads} do
      key = Path.join(Ecto.UUID.generate(), "brief.md")
      path = Path.join(uploads, key)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "a brief")

      assert LocalStorage.read_file(key) == {:ok, "a brief"}
      assert LocalStorage.delete_file(key) == :ok
      assert File.lstat(path) == {:error, :enoent}
    end

    test "refuses a non-binary key without raising", %{upload_dir: _uploads} do
      for key <- [nil, ~c"a/b"] do
        assert_unsafe_warning(fn ->
          assert LocalStorage.read_file(key) == {:error, :enoent}
        end)

        assert_unsafe_warning(fn ->
          assert LocalStorage.delete_file(key) == {:error, :unsafe_attachment}
        end)
      end
    end
  end

  defp unsafe_entry(:directory_link, path, sentinel) do
    dir = Path.dirname(path)
    File.ln_s!(Path.dirname(sentinel), dir)
    {dir, :symlink}
  end

  defp unsafe_entry(:regular_parent, path, _sentinel) do
    dir = Path.dirname(path)
    File.write!(dir, "parent text")
    {dir, :regular}
  end

  defp unsafe_entry(kind, path, sentinel) do
    File.mkdir!(Path.dirname(path))

    type =
      case kind do
        :file_link ->
          File.ln_s!(sentinel, path)
          :symlink

        :hard_link ->
          File.ln!(sentinel, path)
          :regular

        :directory ->
          File.mkdir!(path)
          :directory

        :pipe ->
          {_, 0} = System.cmd("mkfifo", [path])
          :other
      end

    {path, type}
  end

  defp assert_unsafe_warning(operation, pid \\ self()) do
    ref = make_ref()
    handler_id = :"local_storage_log_relay_#{System.unique_integer([:positive])}"

    :logger.add_handler(handler_id, __MODULE__.LogRelay, %{
      config: %{to: self(), ref: ref},
      level: :all
    })

    try do
      operation.()
    after
      :logger.remove_handler(handler_id)
    end

    events =
      Stream.repeatedly(fn ->
        receive do
          {:log_event, ^ref, event} -> event
        after
          0 -> :done
        end
      end)
      |> Enum.take_while(&(&1 != :done))
      |> Enum.filter(&(Map.get(&1.meta, :pid) == pid))

    assert length(events) == 1

    [event] = events
    assert event.level == :warning

    assert {:string, message} = event.msg
    assert IO.chardata_to_string(message) == "refused unsafe local attachment entry"

    assert event.meta.component == "attachments"

    automatic_keys = MapSet.new([:pid, :gl, :time, :file, :line, :mfa, :domain, :application])

    assert MapSet.new(Map.keys(event.meta)) |> MapSet.difference(automatic_keys) ==
             MapSet.new([:component])

    assert event.meta.mfa == {Cympho.Attachments.Storage.LocalStorage, :checked_path, 1}

    assert event.meta.file
           |> IO.chardata_to_string()
           |> String.ends_with?("lib/cympho/attachments/storage/local_storage.ex")
  end
end
