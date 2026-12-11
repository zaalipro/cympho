defmodule CymphoWeb.GithubControllerTest do
  use CymphoWeb.ConnCase, async: true

  import Ecto.Query

  alias Cympho.Issues
  alias Cympho.Projects
  alias Cympho.Agents
  alias Cympho.PullRequestContract
  alias Cympho.ReviewNudges
  alias Cympho.Wakes

  setup do
    {:ok, company} =
      Cympho.Companies.create_company(%{
        name: "Github Test Co",
        slug: "github-test-#{System.unique_integer([:positive])}"
      })

    # Create a project with a webhook secret
    {:ok, project} =
      Projects.create_project(%{
        name: "Test Project",
        prefix: "TEST",
        github_webhook_secret: "test-webhook-secret",
        repo_url: "https://github.com/owner/repo",
        company_id: company.id
      })

    # Create an agent to act as the creator
    {:ok, agent} =
      Agents.create_agent(%{
        name: "Test Agent",
        role: :engineer,
        status: :idle,
        company_id: company.id
      })

    # Create an issue with a GitHub PR URL linked
    {:ok, issue} =
      Issues.create_issue(%{
        title: "GitHub Linked Issue",
        description: "Issue with PR linked",
        status: :in_progress,
        priority: :high,
        project_id: project.id,
        company_id: company.id,
        github_pr_url: "https://github.com/owner/repo/pull/123"
      })

    %{project: project, agent: agent, issue: issue}
  end

  describe "webhook authentication" do
    test "project A signature cannot update project B's linked PR", %{
      conn: conn,
      project: project,
      issue: issue
    } do
      {:ok, other_project} =
        Projects.create_project(%{
          name: "Other Project",
          prefix: "OTHER",
          github_webhook_secret: "other-secret",
          repo_url: "https://github.com/other/repo",
          company_id: project.company_id
        })

      {:ok, other_issue} =
        Issues.create_issue(%{
          title: "Other repository issue",
          status: :in_progress,
          project_id: other_project.id,
          company_id: project.company_id,
          github_pr_url: "https://github.com/other/repo/pull/91"
        })

      payload = build_pr_payload("opened", other_issue.github_pr_url)
      delivery_id = "cross-pr-#{System.unique_integer([:positive])}"

      conn =
        post_signed_webhook_with_delivery(
          conn,
          payload,
          project.github_webhook_secret,
          delivery_id
        )

      assert response(conn, :unauthorized) == ""
      assert Issues.get_issue!(other_issue.id).status == :in_progress
      assert Cympho.Comments.list_comments(other_issue.id) == []

      # A rejected delivery must not consume its dedup key.
      valid_payload = build_pr_payload("opened", "https://github.com/owner/repo/pull/123")

      valid_conn =
        post_signed_webhook_with_delivery(
          build_conn(),
          valid_payload,
          project.github_webhook_secret,
          delivery_id
        )

      assert response(valid_conn, :ok) == ""
      assert Issues.get_issue!(issue.id).status == :in_review
    end

    test "project A signature cannot submit a review for project B's linked PR", %{
      conn: conn,
      project: project
    } do
      {:ok, other_project} =
        Projects.create_project(%{
          name: "Review Target Project",
          prefix: "RVT",
          github_webhook_secret: "review-target-secret",
          repo_url: "https://github.com/review-target/repo",
          company_id: project.company_id
        })

      {:ok, other_issue} =
        Issues.create_issue(%{
          title: "Review target issue",
          status: :in_review,
          project_id: other_project.id,
          company_id: project.company_id,
          github_pr_url: "https://github.com/review-target/repo/pull/92"
        })

      payload =
        build_pr_payload("submitted", other_issue.github_pr_url)
        |> Map.put("review", %{
          "id" => 92,
          "state" => "changes_requested",
          "body" => "Cross-project review",
          "user" => %{"login" => "reviewer"}
        })

      conn = post_signed_webhook(conn, payload, project.github_webhook_secret)

      assert response(conn, :unauthorized) == ""
      assert Issues.get_issue!(other_issue.id).status == :in_review
      assert Cympho.Comments.list_comments(other_issue.id) == []
    end

    test "signed base repository cannot act on an issue linked under another project", %{
      conn: conn,
      project: project
    } do
      {:ok, other_project} =
        Projects.create_project(%{
          name: "Mislinked Project",
          prefix: "MIS",
          github_webhook_secret: "mislinked-secret",
          repo_url: "https://github.com/other/repo",
          company_id: project.company_id
        })

      {:ok, other_issue} =
        Issues.create_issue(%{
          title: "Legacy mislinked issue",
          status: :in_progress,
          project_id: other_project.id,
          company_id: project.company_id
        })

      # Deliberately model a pre-existing corrupt link without using the public context.
      other_issue =
        Cympho.Repo.update!(
          Ecto.Changeset.change(other_issue,
            github_pr_url: "https://github.com/owner/repo/pull/201"
          )
        )

      payload = build_pr_payload("opened", other_issue.github_pr_url)
      conn = post_signed_webhook(conn, payload, project.github_webhook_secret)

      assert response(conn, :unauthorized) == ""
      assert Issues.get_issue!(other_issue.id).status == :in_progress
      assert Cympho.Comments.list_comments(other_issue.id) == []
    end

    test "fork PR is authenticated against its base repository", %{
      conn: conn,
      issue: issue,
      project: project
    } do
      {:ok, _fork_project} =
        Projects.create_project(%{
          name: "Fork Project",
          prefix: "FORK",
          github_webhook_secret: "fork-secret",
          repo_url: "https://github.com/contributor/repo",
          company_id: project.company_id
        })

      payload =
        build_pr_payload("opened", issue.github_pr_url, %{
          "head" => %{
            "ref" => "feature",
            "repo" => %{"html_url" => "https://github.com/contributor/repo"}
          }
        })

      conn = post_signed_webhook(conn, payload, project.github_webhook_secret)

      assert response(conn, :ok) == ""
      assert Issues.get_issue!(issue.id).status == :in_review
    end

    test "returns 401 when signature is missing", %{conn: conn, issue: issue} do
      payload = build_pr_payload("opened", issue.github_pr_url)

      conn =
        conn
        |> put_req_header("x-hub-signature-256", "")
        |> post("/api/github/webhook", payload)

      assert response(conn, :unauthorized) == ""
    end

    test "returns 401 when signature is invalid", %{conn: conn, issue: issue, project: _project} do
      payload = build_pr_payload("opened", issue.github_pr_url)

      conn =
        conn
        |> put_req_header("x-hub-signature-256", "sha256=invalidsignature")
        |> post("/api/github/webhook", payload)

      assert response(conn, :unauthorized) == ""
    end

    test "invalid signature does not create a comment or set github_pr_url", %{conn: conn} do
      {:ok, company} =
        Cympho.Companies.create_company(%{
          name: "HMAC Guard Co",
          slug: "hmac-guard-#{System.unique_integer([:positive])}"
        })

      {:ok, project} =
        Projects.create_project(%{
          name: "HMAC Guard Project",
          prefix: "HG",
          github_webhook_secret: "hmac-guard-secret",
          repo_url: "https://github.com/hmac-guard/repo",
          company_id: company.id
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Unsigned auto-link target",
          description: "Must stay unlinked without HMAC",
          status: :todo,
          priority: :medium,
          project_id: project.id
        })

      assert is_nil(issue.github_pr_url)

      pr_url = "https://github.com/hmac-guard/repo/pull/88"
      branch = "#{issue.identifier}/forged-slug"
      payload = build_autolink_payload("opened", pr_url, branch, project.repo_url)

      conn =
        conn
        |> put_req_header("x-hub-signature-256", "sha256=deadbeef")
        |> post("/api/github/webhook", payload)

      assert response(conn, :unauthorized) == ""

      reloaded = Issues.get_issue!(issue.id)
      assert is_nil(reloaded.github_pr_url)
      assert Cympho.Comments.list_comments(issue.id) == []
    end
  end

  describe "webhook PR actions" do
    test "PR opened transitions issue to in_review", %{conn: conn, issue: issue, project: project} do
      payload = build_pr_payload("opened", issue.github_pr_url)
      conn = post_signed_webhook(conn, payload, project.github_webhook_secret)

      assert response(conn, :ok) == ""

      # Verify issue was transitioned to in_review
      updated_issue = Issues.get_issue!(issue.id)
      assert updated_issue.status == :in_review
    end

    test "PR opened for issue in backlog transitions backlog -> in_progress -> in_review", %{
      conn: conn,
      project: project
    } do
      {:ok, backlog_issue} =
        Issues.create_issue(%{
          title: "Backlog Issue",
          description: "Issue in backlog",
          status: :backlog,
          priority: :medium,
          project_id: project.id,
          company_id: project.company_id,
          github_pr_url: "https://github.com/owner/repo/pull/124"
        })

      payload = build_pr_payload("opened", backlog_issue.github_pr_url)
      conn = post_signed_webhook(conn, payload, project.github_webhook_secret)

      assert response(conn, :ok) == ""

      # Verify issue was transitioned through in_progress to in_review
      updated_issue = Issues.get_issue!(backlog_issue.id)
      assert updated_issue.status == :in_review
    end

    test "PR opened for issue in todo transitions todo -> in_progress -> in_review", %{
      conn: conn,
      project: project
    } do
      {:ok, todo_issue} =
        Issues.create_issue(%{
          title: "Todo Issue",
          description: "Issue in todo",
          status: :todo,
          priority: :medium,
          project_id: project.id,
          company_id: project.company_id,
          github_pr_url: "https://github.com/owner/repo/pull/125"
        })

      payload = build_pr_payload("opened", todo_issue.github_pr_url)
      conn = post_signed_webhook(conn, payload, project.github_webhook_secret)

      assert response(conn, :ok) == ""

      # Verify issue was transitioned through in_progress to in_review
      updated_issue = Issues.get_issue!(todo_issue.id)
      assert updated_issue.status == :in_review
    end

    test "PR synchronize adds a system comment", %{conn: conn, issue: issue, project: project} do
      payload =
        build_pr_payload("synchronize", issue.github_pr_url, %{
          "head" => %{"ref" => "feature-branch"}
        })

      conn = post_signed_webhook(conn, payload, project.github_webhook_secret)

      assert response(conn, :ok) == ""

      # Verify a system comment was added
      updated_issue = Issues.get_issue!(issue.id)
      assert length(updated_issue.comments) > 0
    end

    test "PR synchronize refreshes quality state and clears queued PR nudges", %{
      conn: conn,
      issue: issue,
      agent: agent,
      project: project
    } do
      {:ok, issue} =
        Issues.update_issue(issue, %{
          assignee_id: agent.id,
          monitor_state: %{
            "pr_quality" => %{
              "status" => "attention",
              "summary" => "1 PR contract gap needs fixes.",
              "gaps" => [
                %{"label" => "Task List checkboxes", "detail" => "Task List needs checkboxes."}
              ]
            }
          }
        })

      assert {:ok, _queued} =
               ReviewNudges.execute_contract_gap(issue, "pr_quality", agents: [agent])

      assert [_pending] = Wakes.list_review_nudges([issue.id])

      payload =
        build_pr_payload("synchronize", issue.github_pr_url, %{
          "title" => PullRequestContract.title(issue),
          "body" => PullRequestContract.body_template(issue),
          "head" => %{"ref" => PullRequestContract.branch_name(issue)},
          "number" => 123,
          "state" => "open"
        })

      conn = post_signed_webhook(conn, payload, project.github_webhook_secret)

      assert response(conn, :ok) == ""

      updated_issue = Issues.get_issue!(issue.id)
      assert updated_issue.monitor_state["pr_quality"]["status"] == "ready"
      assert updated_issue.monitor_state["pr_quality"]["passed"] == true

      assert updated_issue.monitor_state["pr_quality"]["checked_source"] ==
               "github_webhook:synchronize"

      assert updated_issue.monitor_state["pr_quality"]["missing_fields"] == []

      assert [] = Wakes.list_review_nudges([issue.id])
      assert [_cleared] = Wakes.list_review_nudges([issue.id], statuses: ["consumed"])
    end

    test "duplicate delivery (same X-GitHub-Delivery) is short-circuited and runs side effects only once",
         %{conn: conn, issue: issue, project: project} do
      payload =
        build_pr_payload("synchronize", issue.github_pr_url, %{
          "head" => %{"ref" => "feature-branch"}
        })

      delivery_id = "delivery-" <> Integer.to_string(System.unique_integer([:positive]))

      conn1 =
        post_signed_webhook_with_delivery(
          conn,
          payload,
          project.github_webhook_secret,
          delivery_id
        )

      assert response(conn1, :ok) == ""
      first_count = length(Issues.get_issue!(issue.id).comments)

      # Re-deliver the exact same payload + delivery id; the controller must
      # ack with 200 but skip the side effect.
      conn2 =
        post_signed_webhook_with_delivery(
          build_conn(),
          payload,
          project.github_webhook_secret,
          delivery_id
        )

      assert response(conn2, :ok) == ""
      assert length(Issues.get_issue!(issue.id).comments) == first_count
    end

    test "PR merged transitions issue to :in_review for CEO sign-off (not :done)", %{
      conn: conn,
      issue: issue,
      project: project
    } do
      payload = build_pr_payload("closed", issue.github_pr_url, %{"merged" => true})
      conn = post_signed_webhook(conn, payload, project.github_webhook_secret)

      assert response(conn, :ok) == ""

      # New behavior: merged PRs go to :in_review, not :done. The CEO must
      # explicitly emit `approve_issue` to close the work — this preserves
      # the ensure_approval_quality gate that the auto-:done path bypassed.
      updated_issue = Issues.get_issue!(issue.id)
      assert updated_issue.status == :in_review
    end

    test "a merged PR leaves the running run's planning task out of review", %{
      issue: issue,
      project: project,
      agent: agent
    } do
      company = Cympho.Repo.get!(Cympho.Companies.Company, issue.company_id)
      {:ok, goal} = Cympho.Goals.create_goal(%{title: "Hands-off goal", company_id: company.id})

      {:ok, planning} =
        Issues.update_issue(issue, %{goal_id: goal.id, assignee_id: agent.id, status: :todo})

      Cympho.GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})

      {:ok, control} =
        Issues.create_issue(%{
          title: "Same-goal work",
          status: :in_progress,
          priority: :high,
          project_id: project.id,
          company_id: company.id,
          goal_id: goal.id,
          assignee_id: agent.id,
          github_pr_url: "https://github.com/owner/repo/pull/124"
        })

      for url <- [planning.github_pr_url, control.github_pr_url] do
        payload = build_pr_payload("closed", url, %{"merged" => true})

        assert build_conn()
               |> post_signed_webhook(payload, project.github_webhook_secret)
               |> response(:ok) == ""
      end

      assert Issues.get_issue!(planning.id).status == :todo

      refute Cympho.Repo.exists?(
               from w in Cympho.Wakes.AgentWake,
                 where: w.issue_id == ^planning.id and w.reason == "final_review_required"
             )

      refute Cympho.Repo.exists?(
               from c in Cympho.Comments.Comment,
                 where: c.issue_id == ^planning.id and like(c.body, "[review] PR merged%")
             )

      assert Issues.get_issue!(control.id).status == :in_review

      assert Cympho.Repo.exists?(
               from w in Cympho.Wakes.AgentWake,
                 where: w.issue_id == ^control.id and w.reason == "final_review_required"
             )

      assert Cympho.Repo.exists?(
               from c in Cympho.Comments.Comment,
                 where: c.issue_id == ^control.id and like(c.body, "[review] PR merged%")
             )

      unmerged = build_pr_payload("closed", planning.github_pr_url, %{"merged" => false})

      assert build_conn()
             |> post_signed_webhook(unmerged, project.github_webhook_secret)
             |> response(:ok) == ""

      assert Issues.get_issue!(planning.id).status == :blocked
    end

    test "PR closed without merge transitions issue to blocked", %{
      conn: conn,
      issue: issue,
      project: project
    } do
      payload = build_pr_payload("closed", issue.github_pr_url, %{"merged" => false})
      conn = post_signed_webhook(conn, payload, project.github_webhook_secret)

      assert response(conn, :ok) == ""

      # Verify issue was transitioned to blocked
      updated_issue = Issues.get_issue!(issue.id)
      assert updated_issue.status == :blocked
    end
  end

  describe "webhook non-PR events" do
    test "returns 200 for non-PR payloads without error", %{conn: conn} do
      payload = %{"action" => "created", "ref" => "refs/heads/main"}

      conn = post(conn, "/api/github/webhook", payload)

      assert response(conn, :ok) == ""
    end

    test "returns 200 for unlinked PR", %{conn: conn, project: project} do
      # Use a PR URL that is not linked to any issue
      payload = build_pr_payload("opened", "https://github.com/owner/repo/pull/999")
      conn = post_signed_webhook(conn, payload, project.github_webhook_secret)

      # Should return 200 but take no action (no issue linked)
      assert response(conn, :ok) == ""
    end
  end

  describe "branch-based auto-link" do
    setup do
      {:ok, company} =
        Cympho.Companies.create_company(%{
          name: "Autolink Co",
          slug: "autolink-co-#{System.unique_integer([:positive])}"
        })

      {:ok, project} =
        Projects.create_project(%{
          name: "Autolink Project",
          prefix: "AL",
          github_webhook_secret: "autolink-secret",
          repo_url: "https://github.com/autolink-org/repo",
          company_id: company.id
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Auto-link target",
          description: "PR opened with no set_pr_url",
          status: :todo,
          priority: :medium,
          project_id: project.id,
          company_id: company.id
        })

      # Sanity: identifier was generated and PR is not linked yet.
      assert issue.identifier =~ ~r/^AL-\d+$/
      assert is_nil(issue.github_pr_url)

      %{project: project, issue: issue}
    end

    test "PR opened on convention branch auto-links the issue", %{
      conn: conn,
      project: project,
      issue: issue
    } do
      pr_url = "https://github.com/autolink-org/repo/pull/77"
      branch = "#{issue.identifier}/some-slug"

      payload =
        build_autolink_payload(
          "opened",
          pr_url,
          branch,
          project.repo_url
        )

      conn = post_signed_webhook(conn, payload, project.github_webhook_secret)

      assert response(conn, :ok) == ""

      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.github_pr_url == pr_url
      assert reloaded.status == :in_review

      comments = Cympho.Comments.list_comments(issue.id)

      assert Enum.any?(comments, fn c ->
               c.author_type == "system" and
                 String.contains?(c.body, "[auto-link]") and
                 String.contains?(c.body, branch)
             end)
    end

    test "refuses to overwrite an issue already linked to a different PR", %{
      conn: conn,
      project: project,
      issue: issue
    } do
      {:ok, _} =
        Issues.update_issue(issue, %{
          github_pr_url: "https://github.com/autolink-org/repo/pull/40"
        })

      other_pr_url = "https://github.com/autolink-org/repo/pull/77"
      branch = "#{issue.identifier}/colliding-slug"

      payload =
        build_autolink_payload("opened", other_pr_url, branch, project.repo_url)

      conn = post_signed_webhook(conn, payload, project.github_webhook_secret)

      assert response(conn, :ok) == ""

      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.github_pr_url == "https://github.com/autolink-org/repo/pull/40"
    end
  end

  # Helper functions

  defp build_pr_payload(action, pr_url, extra_pr_attrs \\ %{}) do
    repo_url = "https://github.com/owner/repo"

    pr_attrs =
      Map.merge(
        %{
          "html_url" => pr_url,
          "title" => "Test PR",
          "merged" => false,
          "head" => %{"ref" => "test-branch", "repo" => %{"html_url" => repo_url}},
          "base" => %{"repo" => %{"html_url" => repo_url}}
        },
        extra_pr_attrs
      )

    %{
      "action" => action,
      "pull_request" => pr_attrs,
      "repository" => %{
        "full_name" => "owner/repo"
      }
    }
  end

  defp build_autolink_payload(action, pr_url, branch, project_repo_url) do
    %{
      "action" => action,
      "pull_request" => %{
        "html_url" => pr_url,
        "title" => "Auto-link Test PR",
        "merged" => false,
        "head" => %{
          "ref" => branch,
          "repo" => %{"html_url" => project_repo_url}
        },
        "base" => %{
          "ref" => "main",
          "repo" => %{"html_url" => project_repo_url}
        }
      },
      "repository" => %{"full_name" => "autolink-org/repo"}
    }
  end

  defp compute_signature(payload, secret) do
    payload_json = Jason.encode!(payload)

    :crypto.mac(:hmac, :sha256, secret, payload_json)
    |> Base.encode16(case: :lower)
    |> then(&"sha256=#{&1}")
  end

  defp post_signed_webhook(conn, payload, secret) do
    payload_json = Jason.encode!(payload)
    signature = compute_signature(payload, secret)

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-hub-signature-256", signature)
    |> post("/api/github/webhook", payload_json)
  end

  defp post_signed_webhook_with_delivery(conn, payload, secret, delivery_id) do
    payload_json = Jason.encode!(payload)
    signature = compute_signature(payload, secret)

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-hub-signature-256", signature)
    |> put_req_header("x-github-delivery", delivery_id)
    |> post("/api/github/webhook", payload_json)
  end
end
