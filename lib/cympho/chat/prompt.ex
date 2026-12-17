defmodule Cympho.Chat.Prompt do
  @moduledoc """
  The read-only prompt of a private chat turn: fixed system words, the agent's
  own records (`Cympho.Chat.Records.digest/2`) and this one conversation.

  It never carries task comments, documents, secrets, other users' chats or
  other agents' tasks. Native and OpenAI-chat agents get `system` and `user` as
  two messages; any other runtime gets `to_text/1` as its prompt.
  """

  alias Cympho.Agents.Agent

  @doc """
  Builds `%{system, user}` from the agent, its company, the writing user, the
  records digest and `%{history: [Message], new: [Message]}` (both oldest first).
  """
  @spec build(Agent.t(), map(), map(), map(), %{history: list(), new: list()}) ::
          %{system: String.t(), user: String.t()}
  def build(%Agent{} = agent, company, user, digest, %{history: history, new: new}) do
    name = user_name(user)

    %{
      system: system(agent, company, name),
      user: user_text(digest, history, new, name, DateTime.utc_now())
    }
  end

  @doc "The prompt as one text: the system words, a blank line, then the records and messages."
  @spec to_text(%{system: String.t(), user: String.t()}) :: String.t()
  def to_text(%{system: system, user: user}), do: system <> "\n\n" <> user

  defp system(agent, company, name) do
    Enum.join(
      [
        "You are #{agent.name}, the #{Agent.role_label(agent.role)} at #{company.name}. " <>
          "#{name} is writing to you in a private chat that only the two of you can see.",
        "Answer only from the records below. If the records do not say, say you don't know. " <>
          "Never invent tasks, numbers, results or dates.",
        "This chat cannot change any work. Nothing you write here runs as an action, so do not " <>
          "write a cympho-actions block. If something should change, tell #{name} to do it on the task.",
        "Write plain sentences: no markdown, lists or headings, at most 120 words. " <>
          "Name tasks by their ID, for example LLM-7."
      ],
      "\n"
    )
  end

  defp user_text(digest, history, new, name, now) do
    today = digest.today

    records = [
      "Records from Cympho, #{Calendar.strftime(now, "%a %d %b %H:%M")} UTC. " <>
        ~s("Today" means the last 24 hours.),
      "Today: #{today.done} done · #{today.in_progress} in progress · #{today.to_do} to do · " <>
        "#{today.runs} task runs.",
      "Your open tasks:"
      | lines_or_none(digest.tasks, &task_line/1)
    ]

    done = ["Done in the last 24 hours:" | lines_or_none(digest.done_recent, &done_line/1)]

    conversation =
      case history do
        [] ->
          []

        rows ->
          [["Conversation so far (oldest first):" | Enum.map(rows, &history_line(&1, name))]]
      end

    new_messages = ["New message(s) from #{name}:", Enum.map_join(new, "\n\n", & &1.body)]

    ([records ++ done] ++ conversation ++ [new_messages])
    |> Enum.map_join("\n\n", &Enum.join(&1, "\n"))
  end

  defp lines_or_none([], _fun), do: ["none"]
  defp lines_or_none(rows, fun), do: Enum.map(rows, fun)

  defp task_line(task) do
    to_close = if task.to_close == [], do: "nothing", else: Enum.join(task.to_close, ", ")

    "- #{task.identifier} · #{task.stage} · #{priority_word(task.priority)} · " <>
      ~s("#{task.title}" · runs #{task.runs} · #{task.run_minutes} min · ) <>
      "$#{money(task.cost)} · questions waiting #{task.questions} · " <>
      "results #{task.results} · to close: #{to_close}"
  end

  defp done_line(task) do
    ~s(- #{task.identifier} · "#{task.title}" · done #{hh_mm(task.completed_at)})
  end

  defp history_line(%{role: "agent", body: body}, _name), do: "You: #{body}"
  defp history_line(%{body: body}, name), do: "#{name}: #{body}"

  defp priority_word(nil), do: "No priority"
  defp priority_word(priority), do: priority |> to_string() |> String.capitalize()

  defp money(%Decimal{} = cost), do: cost |> Decimal.round(2) |> Decimal.to_string(:normal)
  defp money(_cost), do: "0.00"

  defp hh_mm(%DateTime{} = at), do: Calendar.strftime(at, "%H:%M")
  defp hh_mm(_at), do: "today"

  defp user_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp user_name(_user), do: "The user"
end
