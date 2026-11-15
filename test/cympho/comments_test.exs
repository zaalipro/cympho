defmodule Cympho.CommentsTest do
  use Cympho.DataCase, async: true

  alias Cympho.Comments
  alias Cympho.Comments.Comment
  alias Cympho.Companies
  alias Cympho.Issues
  alias Cympho.Agents

  setup do
    {:ok, agent} =
      Agents.create_agent(%{
        name: "Test Agent",
        role: :engineer
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Test Issue",
        description: "Test description",
        status: :backlog,
        priority: :high,
        assignee_id: agent.id
      })

    %{issue: issue}
  end

  describe "list_comments/1" do
    test "returns empty list when no comments", %{issue: issue} do
      assert Comments.list_comments(issue.id) == []
    end

    test "returns comments for issue", %{issue: issue} do
      {:ok, comment1} =
        Comments.create_comment(%{
          body: "First comment",
          author_type: "user",
          author_id: "alice-123",
          issue_id: issue.id
        })

      {:ok, comment2} =
        Comments.create_comment(%{
          body: "Second comment",
          author_type: "user",
          author_id: "bob-456",
          issue_id: issue.id
        })

      comments = Comments.list_comments(issue.id)
      assert length(comments) == 2
      assert Enum.any?(comments, fn c -> c.id == comment1.id end)
      assert Enum.any?(comments, fn c -> c.id == comment2.id end)
    end
  end

  describe "ordering" do
    test "comments written in the same second are still strictly ordered", %{issue: issue} do
      # Several comments are written inside a single action batch, and the
      # receipt audit that gates delivery picks "the newest meaningful agent
      # comment", breaking ties by list position. At second precision those
      # comments tied, so the gate's verdict came down to whatever order
      # Postgres returned rows in — an agent could be told its handoff was
      # missing receipt fields because the audit read an earlier comment.
      bodies = ["first note", "second note", "third note"]

      created =
        for body <- bodies do
          {:ok, comment} =
            Comments.create_comment(%{
              body: body,
              author_type: "agent",
              author_id: "agent-1",
              issue_id: issue.id
            })

          comment
        end

      stamps = Enum.map(created, & &1.inserted_at)

      assert stamps == Enum.sort(stamps, DateTime),
             "comment timestamps must increase with insertion order"

      assert length(Enum.uniq(stamps)) == length(stamps),
             "comment timestamps must not collide within one batch"

      assert Enum.map(Comments.list_comments(issue.id), & &1.body) == bodies

      preloaded = Cympho.Repo.preload(issue, [:comments], force: true)
      assert Enum.map(preloaded.comments, & &1.body) == bodies
    end
  end

  describe "get_comment!/1" do
    test "returns comment with given id", %{issue: issue} do
      {:ok, comment} =
        Comments.create_comment(%{
          body: "Test comment",
          author_type: "user",
          author_id: "test-author",
          issue_id: issue.id
        })

      found = Comments.get_comment!(comment.id)
      assert found.id == comment.id
      assert found.body == "Test comment"
    end

    test "raises Ecto.NoResultsError for non-existent id" do
      assert_raise Ecto.NoResultsError, fn ->
        Comments.get_comment!("00000000-0000-0000-0000-000000000000")
      end
    end
  end

  describe "get_company_comment/2" do
    test "returns only comments for issues in the company" do
      {:ok, company} =
        Companies.create_company(%{
          name: "Comment Scope Co",
          slug: "comment-scope-#{System.unique_integer([:positive])}"
        })

      {:ok, other_company} =
        Companies.create_company(%{
          name: "Other Comment Scope Co",
          slug: "other-comment-scope-#{System.unique_integer([:positive])}"
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Scoped issue",
          description: "belongs here",
          company_id: company.id
        })

      {:ok, other_issue} =
        Issues.create_issue(%{
          title: "Other issue",
          description: "belongs elsewhere",
          company_id: other_company.id
        })

      {:ok, comment} =
        Comments.create_comment(%{
          body: "Visible comment",
          author_type: "user",
          author_id: "owner",
          issue_id: issue.id
        })

      {:ok, other_comment} =
        Comments.create_comment(%{
          body: "Hidden comment",
          author_type: "user",
          author_id: "owner",
          issue_id: other_issue.id
        })

      assert {:ok, found} = Comments.get_company_comment(company.id, comment.id)
      assert found.id == comment.id
      assert {:error, :not_found} = Comments.get_company_comment(company.id, other_comment.id)
      assert {:error, :not_found} = Comments.get_company_comment(nil, comment.id)
    end
  end

  describe "create_comment/1" do
    test "creates comment with valid data", %{issue: issue} do
      attrs = %{
        body: "New comment body",
        author_type: "user",
        author_id: "new-author",
        issue_id: issue.id
      }

      assert {:ok, %Comment{} = comment} = Comments.create_comment(attrs)
      assert comment.body == "New comment body"
      assert comment.author_type == "user"
      assert comment.author_id == "new-author"
      assert comment.issue_id == issue.id
    end

    test "returns error changeset for invalid data", %{issue: issue} do
      attrs = %{body: "", author_type: "", author_id: "", issue_id: issue.id}
      assert {:error, %Ecto.Changeset{}} = Comments.create_comment(attrs)
    end
  end

  describe "update_comment/2" do
    setup %{issue: issue} do
      {:ok, comment} =
        Comments.create_comment(%{
          body: "Original body",
          author_type: "user",
          author_id: "original-author",
          issue_id: issue.id
        })

      %{comment: comment}
    end

    test "updates comment with valid data", %{comment: comment} do
      attrs = %{body: "Updated body"}
      assert {:ok, updated} = Comments.update_comment(comment, attrs)
      assert updated.body == "Updated body"
    end

    test "returns error changeset for invalid data", %{comment: comment} do
      attrs = %{body: ""}
      assert {:error, %Ecto.Changeset{}} = Comments.update_comment(comment, attrs)
    end
  end

  describe "delete_comment/1" do
    setup %{issue: issue} do
      {:ok, comment} =
        Comments.create_comment(%{
          body: "To be deleted",
          author_type: "user",
          author_id: "to-delete",
          issue_id: issue.id
        })

      %{comment: comment}
    end

    test "deletes the comment", %{comment: comment} do
      assert :ok = Comments.delete_comment(comment)

      assert_raise Ecto.NoResultsError, fn ->
        Comments.get_comment!(comment.id)
      end
    end
  end

  describe "cut_stored_body/1" do
    test "keeps non-binaries and bodies up to 64 KB unchanged" do
      assert Comments.cut_stored_body(nil) == nil
      assert Comments.cut_stored_body(123) == 123
      assert Comments.cut_stored_body("") == ""
      assert Comments.cut_stored_body("short body") == "short body"

      fits = String.duplicate("a", 65_536)
      assert Comments.cut_stored_body(fits) == fits
    end

    test "keeps both ends when cutting an ASCII body" do
      marker = "\n\n[Comment cut at 64 KB for storage.]\n\n"
      body = "START" <> String.duplicate("a", 70_000) <> "END"
      expected_start = binary_part(body, 0, 32_748)
      expected_ending = binary_part(body, byte_size(body) - 32_749, 32_749)

      cut = Comments.cut_stored_body(body)

      assert cut == expected_start <> marker <> expected_ending
      assert byte_size(cut) == 65_536
    end

    test "keeps both UTF-8 ends at three-byte boundaries" do
      marker = "\n\n[Comment cut at 64 KB for storage.]\n\n"
      body = "x" <> String.duplicate("€", 30_000)
      expected_start = binary_part(body, 0, 32_746)
      expected_ending = binary_part(body, byte_size(body) - 32_751, 32_751)
      cut = Comments.cut_stored_body(body)

      assert String.valid?(cut)
      assert byte_size(cut) == 65_536
      assert String.starts_with?(cut, expected_start)
      assert String.ends_with?(cut, expected_ending)
      assert length(:binary.matches(cut, marker)) == 1
    end

    test "keeps both UTF-8 ends at four-byte boundaries" do
      marker = "\n\n[Comment cut at 64 KB for storage.]\n\n"
      body = String.duplicate("😀", 20_000)
      expected_start = binary_part(body, 0, 32_748)
      expected_ending = binary_part(body, byte_size(body) - 32_748, 32_748)
      cut = Comments.cut_stored_body(body)

      assert String.valid?(cut)
      assert byte_size(cut) == 65_535
      assert String.starts_with?(cut, expected_start)
      assert String.ends_with?(cut, expected_ending)
      assert length(:binary.matches(cut, marker)) == 1
    end

    test "preserves all delivery fields needed by the review gate" do
      body =
        "[delivery]\n" <>
          "What happened: implemented the requested change.\n" <>
          "Files changed: the comments context and its tests.\n" <>
          String.duplicate("Long evidence detail. ", 4_000) <>
          "\nEvidence produced: focused tests.\n" <>
          "Verification: the target checks pass.\n" <>
          "Risks: none known.\n" <>
          "Current state: ready for review.\n" <>
          "Next decision: owner review.\n" <>
          "Restart packet: rerun the focused checks."

      assert byte_size(body) > 65_536

      cut = Comments.cut_stored_body(body)
      normalized_cut = String.downcase(cut)

      assert Enum.all?(Cympho.AgentPromptContract.build(:engineer).required_fields, fn field ->
               String.contains?(normalized_cut, String.downcase(field))
             end)
    end
  end
end
