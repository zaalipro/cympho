defmodule Cympho.Native.FileTools do
  @moduledoc """
  The five Native file tools: read_file, write_file, edit_file, search_files
  and list_files. Every operation runs inside the run-wide lock and only
  inside the issue workspace (Requirement 7).
  """

  alias Cympho.Native.{Broker, Paths, Run}
  alias Cympho.Secrets.Redaction
  alias LangChain.Function

  @max_bytes 2_097_152
  @stop_note "\n[stopped at 2 MB; continue with a larger offset]"
  @stopped "The run was stopped; the tool was not run."
  @chunk 65_536
  @read_only "The workspace is read-only in planning and ask mode."
  @not_checkout "The issue workspace is not this issue's managed checkout; nothing was read or changed."
  @unchecked "Path could not be checked; nothing was read or changed."
  @max_matches 200
  @max_entries 1_000
  @line_chars 300
  @nul_window 8_192

  @spec tools(String.t()) :: [Function.t()]
  def tools(server_id) do
    [
      Function.new!(%{
        name: "read_file",
        description:
          "Read a text file from the issue workspace. Use offset and limit for large files.",
        parameters_schema:
          schema(
            %{
              "path" => %{"type" => "string"},
              "offset" => %{"type" => "integer", "description" => "First line, starting at 1."},
              "limit" => %{"type" => "integer", "description" => "Number of lines."}
            },
            ["path"]
          ),
        async: true,
        function: fn args, _context -> Broker.with_run(server_id, &read_file(&1, args)) end
      }),
      Function.new!(%{
        name: "write_file",
        description: "Create or replace a file in the issue workspace with the given content.",
        parameters_schema:
          schema(
            %{"path" => %{"type" => "string"}, "content" => %{"type" => "string"}},
            ["path", "content"]
          ),
        async: true,
        function: fn args, _context -> Broker.with_run(server_id, &write_file(&1, args)) end
      }),
      Function.new!(%{
        name: "edit_file",
        description:
          "Replace old_string with new_string in a file. old_string must match exactly once unless replace_all is true.",
        parameters_schema:
          schema(
            %{
              "path" => %{"type" => "string"},
              "old_string" => %{"type" => "string"},
              "new_string" => %{"type" => "string"},
              "replace_all" => %{"type" => "boolean"}
            },
            ["path", "old_string", "new_string"]
          ),
        async: true,
        function: fn args, _context -> Broker.with_run(server_id, &edit_file(&1, args)) end
      }),
      Function.new!(%{
        name: "search_files",
        description:
          "Search files under a directory for a regular expression. Returns path:line: text lines.",
        parameters_schema:
          schema(
            %{
              "pattern" => %{"type" => "string"},
              "path" => %{
                "type" => "string",
                "description" => "The workspace root when omitted."
              }
            },
            ["pattern"]
          ),
        async: true,
        function: fn args, _context -> Broker.with_run(server_id, &search_files(&1, args)) end
      }),
      Function.new!(%{
        name: "list_files",
        description: "List files and directories under a directory, recursively.",
        parameters_schema:
          schema(
            %{
              "path" => %{
                "type" => "string",
                "description" => "The workspace root when omitted."
              }
            },
            []
          ),
        async: true,
        function: fn args, _context -> Broker.with_run(server_id, &list_files(&1, args)) end
      })
    ]
  end

  defp schema(properties, required),
    do: %{"type" => "object", "properties" => properties, "required" => required}

  @spec read_file(Run.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def read_file(%Run{} = run, args) do
    result =
      with :ok <-
             check_args(args, [{"path", :string}, {"offset", :opt_pos}, {"limit", :opt_pos}]) do
        path = args["path"]
        offset = args["offset"]
        limit = args["limit"]

        locked(run, fn ->
          with {:ok, full} <- Paths.resolve(run.workspace, path, :read),
               {:ok, size} <- regular_target(full, path) do
            if is_nil(offset) and is_nil(limit) do
              read_whole(run, full, path, size)
            else
              read_range(run, full, path, offset || 1, limit)
            end
          end
        end)
      end

    Run.result(run, result)
  end

  @spec write_file(Run.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def write_file(%Run{} = run, args) do
    result =
      with :ok <- check_args(args, [{"path", :string}, {"content", :string}]),
           :ok <- writable(run) do
        path = args["path"]
        content = args["content"]

        if byte_size(content) > @max_bytes do
          {:error, "Content is larger than 2 MB; write the file in parts."}
        else
          locked(run, fn ->
            with {:ok, full} <- Paths.resolve(run.workspace, path, :write),
                 :ok <- writable_target(full) do
              write_new(full, path, content)
            end
          end)
        end
      end

    Run.result(run, result)
  end

  @spec edit_file(Run.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def edit_file(%Run{} = run, args) do
    result =
      with :ok <-
             check_args(args, [
               {"path", :string},
               {"old_string", :string},
               {"new_string", :string},
               {"replace_all", :opt_bool}
             ]),
           :ok <- writable(run),
           :ok <- non_empty_old(args["old_string"]) do
        path = args["path"]

        locked(run, fn ->
          with {:ok, full} <- Paths.resolve(run.workspace, path, :write),
               {:ok, size} <- regular_target(full, path) do
            edit(full, path, size, args["old_string"], args["new_string"], args["replace_all"])
          end
        end)
      end

    Run.result(run, result)
  end

  @spec search_files(Run.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def search_files(%Run{} = run, args) do
    result =
      with :ok <- check_args(args, [{"pattern", :string}, {"path", :opt_string}]),
           {:ok, regex} <- compile(args["pattern"]) do
        locked(run, fn ->
          with {:ok, root, start} <- start_path(run, args["path"]) do
            matches =
              start
              |> walk(root)
              |> Stream.filter(fn {_full, _rel, type} -> type == :regular end)
              |> Stream.flat_map(&file_matches(&1, regex, run.secrets))
              |> Enum.take(@max_matches + 1)

            case matches do
              [] ->
                {:ok, "No matches."}

              lines when length(lines) > @max_matches ->
                {:ok,
                 Enum.join(Enum.take(lines, @max_matches), "\n") <>
                   "\n[stopped at #{@max_matches} matches]"}

              lines ->
                {:ok, Enum.join(lines, "\n")}
            end
          end
        end)
      end

    Run.result(run, result)
  end

  @spec list_files(Run.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def list_files(%Run{} = run, args) do
    result =
      with :ok <- check_args(args, [{"path", :opt_string}]) do
        locked(run, fn ->
          with {:ok, root, start} <- start_path(run, args["path"]) do
            entries =
              start
              |> walk(root)
              |> Stream.map(fn
                {_full, rel, :directory} -> rel <> "/"
                {_full, rel, :regular} -> rel
              end)
              |> Enum.take(@max_entries + 1)

            case entries do
              [] ->
                {:ok, "No files."}

              list when length(list) > @max_entries ->
                {:ok,
                 Enum.join(Enum.take(list, @max_entries), "\n") <>
                   "\n[stopped at #{@max_entries} entries]"}

              list ->
                {:ok, Enum.join(list, "\n")}
            end
          end
        end)
      end

    Run.result(run, result)
  end

  @doc false
  @spec write_atomic(String.t(), binary(), String.t(), non_neg_integer() | nil) :: :ok | :error
  def write_atomic(full, content, tmp, mode \\ nil) do
    case File.open(tmp, [:write, :exclusive, :binary]) do
      {:ok, dev} ->
        # :file.write/2 returns an error tuple where IO.binwrite/2 would raise.
        written = :file.write(dev, content)

        closed = File.close(dev)

        if written == :ok and closed == :ok and (mode == nil or File.chmod(tmp, mode) == :ok) and
             File.rename(tmp, full) == :ok do
          :ok
        else
          File.rm(tmp)
          :error
        end

      {:error, _reason} ->
        :error
    end
  end

  # -- checks ---------------------------------------------------------------

  defp check_args(_args, []), do: :ok

  defp check_args(args, [{key, kind} | rest]) do
    case check_arg(Map.fetch(args, key), kind) do
      :ok -> check_args(args, rest)
      {:error, message} -> {:error, key <> message}
    end
  end

  # A missing optional key is fine; a present key (null included) must have the type.
  defp check_arg(:error, :string), do: {:error, " must be a string."}
  defp check_arg(:error, _optional), do: :ok

  defp check_arg({:ok, value}, kind) when kind in [:string, :opt_string] and is_binary(value),
    do: :ok

  defp check_arg({:ok, _value}, kind) when kind in [:string, :opt_string],
    do: {:error, " must be a string."}

  defp check_arg({:ok, value}, :opt_pos) when is_integer(value) and value > 0, do: :ok
  defp check_arg({:ok, _value}, :opt_pos), do: {:error, " must be a positive integer."}
  defp check_arg({:ok, value}, :opt_bool) when is_boolean(value), do: :ok
  defp check_arg({:ok, _value}, :opt_bool), do: {:error, " must be true or false."}

  defp writable(%Run{read_only?: true}), do: {:error, @read_only}
  defp writable(_run), do: :ok

  defp non_empty_old(""), do: {:error, "old_string must not be empty."}
  defp non_empty_old(_old), do: :ok

  defp locked(run, fun) do
    Run.with_lock(run, fn ->
      cond do
        not match?({:ok, _}, Broker.active(Run.server_id(run))) -> {:error, @stopped}
        not Run.checkout_ok?(run) -> {:error, @not_checkout}
        true -> fun.()
      end
    end)
  end

  defp regular_target(full, path) do
    case File.lstat(full) do
      {:ok, %File.Stat{type: :regular, size: size}} -> {:ok, size}
      {:ok, _stat} -> {:error, "Not a regular file."}
      {:error, :enoent} -> {:error, "File not found: #{path}."}
      {:error, _reason} -> {:error, @unchecked}
    end
  end

  defp writable_target(full) do
    case File.lstat(full) do
      {:ok, %File.Stat{type: :regular}} -> :ok
      {:ok, _stat} -> {:error, "Not a regular file."}
      {:error, :enoent} -> :ok
      {:error, _reason} -> {:error, @unchecked}
    end
  end

  defp start_path(run, path) when path in [nil, "", ".", "./"] do
    root = Paths.root_path(run.workspace)
    {:ok, root, root}
  end

  defp start_path(run, path) do
    with {:ok, full} <- Paths.resolve(run.workspace, path, :read) do
      {:ok, Paths.root_path(run.workspace), full}
    end
  end

  defp compile(pattern) do
    case Regex.compile(pattern) do
      {:ok, regex} -> {:ok, regex}
      {:error, reason} -> {:error, "Invalid regular expression: #{inspect(reason)}."}
    end
  end

  # -- read -----------------------------------------------------------------

  defp read_whole(_run, _full, _path, size) when size > @max_bytes,
    do: {:error, "File is larger than 2 MB; use offset and limit, or search_files."}

  defp read_whole(run, full, path, _size) do
    case File.read(full) do
      {:ok, text} -> {:ok, Run.bounded_text(text, @max_bytes, @stop_note, run.secrets, false)}
      {:error, _reason} -> {:error, "Could not read #{path}."}
    end
  end

  defp read_range(run, full, path, offset, limit) do
    case File.open(full, [:read, :binary, :raw]) do
      {:ok, dev} ->
        try do
          case read_chunks(dev, offset - 1, limit, [], 0) do
            {:ok, raw, cut?} ->
              {:ok, Run.bounded_text(raw, @max_bytes, @stop_note, run.secrets, cut?)}

            :error ->
              {:error, "Could not read #{path}."}
          end
        after
          File.close(dev)
        end

      {:error, _reason} ->
        {:error, "Could not read #{path}."}
    end
  end

  defp read_chunks(dev, skip, limit, acc, size) do
    case IO.binread(dev, @chunk) do
      :eof ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), false}

      {:error, _reason} ->
        :error

      data ->
        {data, skip} = skip_lines(data, skip)
        {taken, limit} = take_lines(data, limit)
        room = @max_bytes - size

        cond do
          byte_size(taken) > room ->
            raw = [binary_part(taken, 0, room) | acc] |> Enum.reverse() |> IO.iodata_to_binary()
            {:ok, raw, true}

          limit == 0 ->
            {:ok, [taken | acc] |> Enum.reverse() |> IO.iodata_to_binary(), false}

          true ->
            read_chunks(dev, skip, limit, [taken | acc], size + byte_size(taken))
        end
    end
  end

  defp skip_lines(data, 0), do: {data, 0}

  defp skip_lines(data, n) do
    case :binary.match(data, "\n") do
      :nomatch ->
        {"", n}

      {pos, 1} ->
        skip_lines(binary_part(data, pos + 1, byte_size(data) - pos - 1), n - 1)
    end
  end

  defp take_lines(data, nil), do: {data, nil}

  defp take_lines(data, limit) do
    newlines = :binary.matches(data, "\n")

    if length(newlines) >= limit do
      {pos, 1} = Enum.at(newlines, limit - 1)
      {binary_part(data, 0, pos + 1), 0}
    else
      {data, limit - length(newlines)}
    end
  end

  # -- write and edit -------------------------------------------------------

  defp write_new(full, path, content) do
    tmp = full <> ".native-tmp-" <> Integer.to_string(System.unique_integer([:positive]))

    # A replaced regular file keeps its permission bits (an executable stays executable).
    mode =
      case File.lstat(full) do
        {:ok, %File.Stat{type: :regular, mode: m}} -> Bitwise.band(m, 0o777)
        _ -> nil
      end

    with :ok <- File.mkdir_p(Path.dirname(full)),
         :ok <- write_atomic(full, content, tmp, mode) do
      {:ok, "Wrote #{path} (#{byte_size(content)} bytes)."}
    else
      _ -> {:error, "Could not write #{path}."}
    end
  end

  defp edit(_full, _path, size, _old, _new, _all?) when size > @max_bytes,
    do: {:error, "File is larger than 2 MB; edit_file cannot change it."}

  defp edit(full, path, _size, old, new, all?) do
    case File.read(full) do
      {:ok, content} ->
        count = length(:binary.matches(content, old))
        n = if all? == true, do: count, else: 1

        cond do
          count == 0 ->
            {:error, "old_string was not found in the file."}

          count > 1 and all? != true ->
            {:error,
             "old_string matches #{count} places; pass replace_all: true or include more surrounding text."}

          byte_size(content) + n * (byte_size(new) - byte_size(old)) > @max_bytes ->
            {:error, "The edited file would be larger than 2 MB; nothing was changed."}

          true ->
            edited =
              if all? == true,
                do: :binary.replace(content, old, new, [:global]),
                else: :binary.replace(content, old, new)

            with {:ok, _text} <- write_new(full, path, edited) do
              {:ok, "Edited #{path} (#{n} replacement(s))."}
            end
        end

      {:error, _reason} ->
        {:error, "Could not read #{path}."}
    end
  end

  # -- search and list ------------------------------------------------------

  defp file_matches({full, rel, :regular}, regex, secrets) do
    with {:ok, content} <- File.read(full),
         false <-
           String.contains?(binary_part(content, 0, min(byte_size(content), @nul_window)), <<0>>) do
      content
      |> lines()
      |> Stream.with_index(1)
      |> Stream.filter(fn {line, _n} -> Regex.match?(regex, line) end)
      |> Stream.map(fn {line, n} ->
        text =
          line
          |> String.replace_invalid()
          |> Redaction.redact_term(secrets)
          |> String.slice(0, @line_chars)

        "#{rel}:#{n}: #{text}"
      end)
    else
      _ -> []
    end
  end

  # Lines one at a time, so the caller's match cap bounds the work.
  defp lines(content) do
    Stream.unfold(content, fn
      nil ->
        nil

      rest ->
        case :binary.split(rest, "\n") do
          [line, tail] -> {line, tail}
          [line] -> {line, nil}
        end
    end)
  end

  # Lazily walks `path` depth-first in sorted order without following links.
  # Yields {full, rel, :directory | :regular}; skips .git, links, other
  # non-regular files and files over 2 MB.
  defp walk(path, root) do
    if ".git" in Path.split(Path.relative_to(path, root)), do: [], else: walk_start(path, root)
  end

  defp walk_start(path, root) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        walk_dir(path, root)

      {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes ->
        [{path, Path.relative_to(path, root), :regular}]

      _ ->
        []
    end
  end

  defp walk_dir(dir, root) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Stream.reject(&(&1 == ".git"))
        |> Stream.flat_map(fn name ->
          full = Path.join(dir, name)

          case File.lstat(full) do
            {:ok, %File.Stat{type: :directory}} ->
              Stream.concat(
                [{full, Path.relative_to(full, root), :directory}],
                walk_dir(full, root)
              )

            {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes ->
              [{full, Path.relative_to(full, root), :regular}]

            _ ->
              []
          end
        end)

      {:error, _reason} ->
        []
    end
  end
end
