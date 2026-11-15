defmodule Cympho.Comments do
  @moduledoc """
  The Comments context for managing comments on issues.
  """
  import Ecto.Query, warn: false
  alias Cympho.Repo
  alias Cympho.Comments.Comment
  alias Cympho.Issues.Issue
  alias Cympho.Activities
  alias Cympho.Wakes
  alias Cympho.IssueReadStates

  @doc """
  Returns the list of comments for a given issue.
  """
  def list_comments(issue_id) do
    Comment
    |> where(issue_id: ^issue_id)
    |> order_by([c], asc: c.inserted_at)
    |> Repo.all()
  end

  @doc """
  Gets a single comment by id.
  """
  def get_comment(id) do
    case Repo.get(Comment, id) do
      nil -> {:error, :not_found}
      comment -> {:ok, comment}
    end
  end

  def get_company_comment(company_id, id) when is_binary(company_id) do
    comment =
      Repo.one(
        from c in Comment,
          join: i in Issue,
          on: i.id == c.issue_id,
          where: i.company_id == ^company_id and c.id == ^id
      )

    case comment do
      nil -> {:error, :not_found}
      comment -> {:ok, comment}
    end
  end

  def get_company_comment(_company_id, _id), do: {:error, :not_found}

  def get_comment!(id), do: Repo.get!(Comment, id)

  @doc """
  Creates a comment for an issue.
  After creation, triggers Wakes.notify_comment to wake the assigned agent if applicable.
  """
  def create_comment(attrs \\ %{}) do
    case %Comment{}
         |> Comment.changeset(attrs)
         |> Repo.insert() do
      {:ok, comment} ->
        if Process.get(:cympho_agent_actions_defer_terminal_effects, false) do
          Cympho.HeartbeatEngine.defer_post_commit(fn -> publish_comment_effects(comment) end)
        else
          publish_comment_effects(comment)
        end

        {:ok, comment}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc false
  def publish_comment_effects(comment) do
    Activities.log_activity(%{
      issue_id: comment.issue_id,
      actor_type: comment.author_type,
      actor_id: comment.author_id,
      action: "comment_added",
      metadata: %{comment_id: comment.id}
    })

    case Repo.get(Issue, comment.issue_id) do
      nil ->
        :ok

      issue ->
        issue = Repo.preload(issue, :comments)

        Cympho.PubSubGuard.company_broadcast(
          issue.company_id,
          "comments",
          {:comment_created, %{issue | actor_user_id: user_author_id(comment)}}
        )
    end

    CymphoWeb.Events.broadcast_comment(comment, :comment_created)
    _ = IssueReadStates.notify_new_comment(comment.issue_id, comment.id)
    _ = Wakes.notify_comment(comment)
    maybe_reconcile_review_nudges(comment)
    :ok
  end

  # The user who wrote the comment, if a user did: the {:comment_created, issue}
  # broadcast names them, as a newer comment may already be on the issue.
  defp user_author_id(%Comment{author_type: "user", author_id: author_id}), do: author_id
  defp user_author_id(_comment), do: nil

  @doc """
  Updates a comment.
  """
  def update_comment(%Comment{} = comment, attrs) do
    case comment
         |> Comment.changeset(attrs)
         |> Repo.update() do
      {:ok, comment} ->
        case Repo.get(Issue, comment.issue_id) do
          nil ->
            :ok

          issue ->
            issue = Repo.preload(issue, :comments)

            Cympho.PubSubGuard.company_broadcast(
              issue.company_id,
              "comments",
              {:comment_updated, issue}
            )
        end

        CymphoWeb.Events.broadcast_comment(comment, :comment_updated)

        {:ok, comment}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Deletes a comment.
  """
  def delete_comment(%Comment{} = comment) do
    issue_id = comment.issue_id

    Repo.transaction(fn ->
      persisted_comment = Repo.get!(Comment, comment.id)

      _users = IssueReadStates.repoint_deleted_comment(persisted_comment)

      case Repo.delete(persisted_comment) do
        {:ok, deleted_comment} -> deleted_comment
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
    |> case do
      {:ok, _comment} ->
        case Repo.get(Issue, issue_id) do
          nil ->
            :ok

          issue ->
            issue = Repo.preload(issue, :comments)

            Cympho.PubSubGuard.company_broadcast(
              issue.company_id,
              "comments",
              {:comment_deleted, issue}
            )
        end

        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Subscribes to issue updates for real-time comment updates.
  """
  def subscribe(company_id) when is_binary(company_id) and company_id != "" do
    Phoenix.PubSub.subscribe(Cympho.PubSub, "company:#{company_id}:comments")
  end

  def subscribe(_company_id), do: :ok

  defp maybe_reconcile_review_nudges(comment) do
    unless auto_nudge_system_comment?(comment) do
      _ = Cympho.ReviewNudges.reconcile_issue(comment.issue_id)
    end

    :ok
  end

  defp auto_nudge_system_comment?(%Comment{author_type: "system", body: body})
       when is_binary(body) do
    String.starts_with?(body, "Auto-nudge ")
  end

  defp auto_nudge_system_comment?(_comment), do: false

  @max_stored_comment_bytes 65_536
  @comment_cut_marker "\n\n[Comment cut at 64 KB for storage.]\n\n"

  @doc """
  Cuts the middle of stored comment text to at most 64 KB (marker included),
  keeping both ends on UTF-8 boundaries.
  """
  def cut_stored_body(body)
      when is_binary(body) and byte_size(body) > @max_stored_comment_bytes do
    budget = @max_stored_comment_bytes - byte_size(@comment_cut_marker)
    start_size = utf8_boundary(body, div(budget, 2))
    ending_at = utf8_suffix_boundary(body, byte_size(body) - (budget - start_size))
    start = binary_part(body, 0, start_size)
    ending = binary_part(body, ending_at, byte_size(body) - ending_at)

    start <> @comment_cut_marker <> ending
  end

  def cut_stored_body(body), do: body

  # A cut at `at` splits a character when the byte at `at` is a UTF-8
  # continuation byte (0x80..0xBF): step back to the character's first byte.
  defp utf8_boundary(body, at) when at > 0 do
    case :binary.at(body, at) do
      byte when byte in 0x80..0xBF -> utf8_boundary(body, at - 1)
      _byte -> at
    end
  end

  defp utf8_boundary(_body, at), do: at

  defp utf8_suffix_boundary(body, at) when at < byte_size(body) do
    case :binary.at(body, at) do
      byte when byte in 0x80..0xBF -> utf8_suffix_boundary(body, at + 1)
      _byte -> at
    end
  end

  defp utf8_suffix_boundary(_body, at), do: at
end
