defmodule Cympho.Native.Todos do
  @moduledoc """
  Shows the sagents to-do list as the issue document `native-todos` and keeps
  the saved sagents state in step with it (Requirements 12.1, 12.4).
  """

  alias Cympho.Native.{Run, Sessions}
  alias Cympho.Secrets.Redaction

  @key "native-todos"
  @title "To-do (Native agent)"

  @spec to_markdown([Sagents.Todo.t()]) :: String.t()
  def to_markdown([]), do: "No open to-dos."

  def to_markdown(todos) do
    Enum.map_join(todos, "\n", fn todo ->
      line(Map.get(todo, :content), Map.get(todo, :status))
    end)
  end

  defp line(text, :pending), do: "- [ ] #{text}"
  defp line(text, :in_progress), do: "- [ ] #{text} (in progress)"
  defp line(text, :completed), do: "- [x] #{text}"
  defp line(text, :cancelled), do: "- [x] ~~#{text}~~ (cancelled)"

  @spec publish(binary(), [Sagents.Todo.t()], [String.t()]) ::
          {:ok, String.t()} | {:error, term()}
  def publish(issue_id, todos, secrets) do
    md = todos |> to_markdown() |> Redaction.redact_term(secrets)

    case Cympho.Documents.upsert_document(issue_id, @key, %{
           "title" => @title,
           "body" => md,
           "format" => "markdown"
         }) do
      {:ok, _document} -> {:ok, md}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec sync(Run.t(), [Sagents.Todo.t()]) :: :ok
  def sync(%Run{} = run, todos) do
    id = Run.server_id(run)
    exported = Sagents.AgentServer.export_state(id)
    maps = Enum.map(todos, &Sagents.Todo.to_map/1)

    if exported["state"]["todos"] != maps do
      updated = put_in(exported, ["state", "todos"], maps)
      Sagents.AgentServer.restore_state(id, updated)
      if run.options.resume, do: Sessions.persist_state(Sessions.scope(run), updated, nil)
    end

    :ok
  end
end
