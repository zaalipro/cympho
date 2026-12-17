defmodule CymphoWeb.IssueLive.SimpleThreadTest do
  @moduledoc """
  Simple mode must always show the issue thread (comment bodies), pending
  interaction resolve controls, and the deliverables — without relying on the
  Advanced-only activity timeline.

  Rooms: the thread is `#thread` with the `#task-composer`, the results are
  `#deliverables` (with its "Attach result" / "Set PR link" pills, R-A55), runs
  live in the inspector and the pending request is the decision card `.dc`;
  the server renders Simple and Advanced together (CSS picks), so the same
  behaviours are asserted on the new markup.
  """
  use CymphoWeb.LiveCase, async: true

  import Phoenix.LiveViewTest

  alias Cympho.Agents
  alias Cympho.Comments
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.IssueThreadInteractions
  alias Cympho.Issues
  alias Cympho.Issues.IssueThreadInteraction
  alias Cympho.Repo
  alias Cympho.WorkProducts

  defp create_agent(attrs), do: Agents.create_agent(scoped_attrs(attrs))
  defp create_issue(attrs), do: Issues.create_issue(scoped_attrs(attrs))

  setup do
    {:ok, agent} =
      create_agent(%{
        name: "Thread Agent",
        role: :engineer,
        status: :idle,
        adapter: :process,
        config: %{"command" => "echo"}
      })

    {:ok, issue} =
      create_issue(%{
        title: "Simple thread issue",
        description: "Owners from Inbox need to read comments and answer interactions.",
        status: :in_progress,
        priority: :high,
        assignee_id: agent.id
      })

    %{issue: issue, agent: agent}
  end

  test "simple markup shows comment bodies, proof chips, and interaction resolve controls", %{
    issue: issue,
    agent: agent
  } do
    {:ok, _comment} =
      Comments.create_comment(%{
        issue_id: issue.id,
        author_type: "agent",
        author_id: agent.id,
        body: "Owner-visible note about the launch plan."
      })

    Repo.insert!(%Run{
      agent_id: agent.id,
      issue_id: issue.id,
      company_id: issue.company_id,
      status: "completed",
      adapter: "process",
      continuation_summary: "Finished draft."
    })

    {:ok, _wp} =
      WorkProducts.create_work_product(%{
        issue_id: issue.id,
        title: "Launch notes",
        kind: "url",
        url: "https://example.com/launch-notes",
        created_by_agent_id: agent.id
      })

    {:ok, confirmation} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: issue.id,
        kind: :request_confirmation,
        created_by_agent_id: agent.id,
        payload: %{"message" => "Approve shipping the draft?"}
      })

    {:ok, questions} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: issue.id,
        kind: :ask_user_questions,
        created_by_agent_id: agent.id,
        payload: %{
          "message" => "Need a decision:",
          "questions" => [%{"question" => "Ship this week?"}]
        }
      })

    {:ok, view, html} = live(conn(), "/issues/#{issue.id}")

    # The thread and results are the page itself (both modes); runs sit in the inspector.
    assert has_element?(view, "#insp .rl .run2", "Run 1")
    assert html =~ "Finished draft."
    assert html =~ "Launch notes"
    # Deliverables with URLs are clickable links (not inert spans).
    assert has_element?(view, "#deliverables a[href='https://example.com/launch-notes']")

    # Comment bodies are readable outside the advanced timeline.
    assert has_element?(view, "#thread .mb", "Owner-visible note about the launch plan.")
    assert has_element?(view, "#thread .mh", "Thread Agent")

    # The oldest pending interaction is the decision card, with its resolve controls;
    # the next one waits in "Other requests" and becomes the card after it.
    assert has_element?(view, "#ns-confirm", "Approve shipping the draft?")

    assert has_element?(
             view,
             "#ns-confirm button.pw[phx-value-id='#{confirmation.id}'][phx-value-status='accepted']",
             "Confirm"
           )

    # Decline is an inline confirm: the server event sits on its Yes only.
    assert has_element?(view, "#dc-decline-t", "Decline")

    assert has_element?(
             view,
             "#dc-decline-c button.ic-y[phx-click*='#{confirmation.id}'][phx-click*='rejected']"
           )

    assert has_element?(view, "ul.others li.oth-r", "Ship this week?")

    view
    |> element("#ns-confirm button.pw[phx-value-status='accepted']")
    |> render_click()

    assert has_element?(view, "#ns-answer legend.qq", "Ship this week?")
    assert has_element?(view, "#ns-answer input[name='_id'][value='#{questions.id}']")
    # A question without options is one free-text step (R-A62).
    assert has_element?(view, "#ns-answer textarea[name='answers[0][own_response]']")
    assert has_element?(view, "#ns-answer .pw", "Send answer")

    # The composer stays available in both modes.
    assert has_element?(view, "#thread form.cmp[phx-submit='add_comment']")
    refute has_element?(view, ".ui-advanced-only #task-composer")
  end

  test "user comments show the person's name, not their id", %{issue: issue} do
    conn = conn()
    user_id = Plug.Conn.get_session(conn, :user_id)
    {:ok, user} = Cympho.Users.get_user(user_id)

    {:ok, _comment} =
      Comments.create_comment(%{
        issue_id: issue.id,
        author_type: "user",
        author_id: user.id,
        body: "Owner follow-up from Simple mode."
      })

    {:ok, view, html} = live(conn, "/issues/#{issue.id}")

    assert html =~ "Owner follow-up from Simple mode."
    assert html =~ user.name
    # r3: the thread names people by first name, as the mockups do.
    assert has_element?(view, "#thread .mh b", hd(String.split(user.name)))
    # The draft key carries the user id by design (§S1); the thread never shows it.
    refute view |> element("#thread .tl") |> render() =~ user.id
  end

  test "advanced-only panels stay gated; the r3 page shows in both modes", %{issue: issue} do
    {:ok, view, html} = live(conn(), "/issues/#{issue.id}")

    # The Task page itself is not mode-gated; the operator pieces are.
    assert has_element?(view, "[data-ui-complex-page] #thread")
    refute has_element?(view, ".ui-advanced-only #thread")
    assert has_element?(view, ".ui-advanced-only #task-menu")
    assert html =~ ~r/class="[^"]*ui-advanced-only[^"]*"/
  end

  test "resolve_interaction from simple confirmation card accepts and clears pending", %{
    issue: issue,
    agent: agent
  } do
    {:ok, interaction} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: issue.id,
        kind: :request_confirmation,
        created_by_agent_id: agent.id,
        payload: %{"message" => "Confirm the simple-card path?"}
      })

    {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

    # The confirmation is the decision card.
    selector = "#ns-confirm button[phx-value-id='#{interaction.id}'][phx-value-status='accepted']"
    assert has_element?(view, selector)

    view
    |> element(selector, "Confirm")
    |> render_click()

    reloaded = Repo.get!(IssueThreadInteraction, interaction.id)
    assert reloaded.status == :accepted
    refute has_element?(view, "#ns-confirm")
    assert has_element?(view, "#thread .tm.sys", "asked you to confirm · Accepted")
  end

  test "resolve_interaction from simple card can reject", %{issue: issue, agent: agent} do
    {:ok, interaction} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: issue.id,
        kind: :suggest_tasks,
        created_by_agent_id: agent.id,
        payload: %{
          "message" => "Proposed follow-ups",
          "tasks" => [%{"title" => "Write follow-up", "description" => "Owner-visible task"}]
        }
      })

    {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

    # The task proposal is the decision card; Reject is an inline confirm whose Yes rejects.
    assert has_element?(view, "#ns-tasks", "Write follow-up")
    assert has_element?(view, "#dc-reject-t", "Reject")

    view
    |> element("#dc-reject-c button.ic-y")
    |> render_click()

    reloaded = Repo.get!(IssueThreadInteraction, interaction.id)
    assert reloaded.status == :rejected
    assert has_element?(view, "#thread .tm.sys", "proposed tasks · Rejected")
    refute has_element?(view, "#ns-tasks")
  end

  test "respond_questions from simple card stores the response", %{issue: issue, agent: agent} do
    {:ok, interaction} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: issue.id,
        kind: :ask_user_questions,
        created_by_agent_id: agent.id,
        payload: %{
          "message" => "Quick question",
          "questions" => [%{"question" => "Which market first?"}]
        }
      })

    {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

    # The question is the decision card's answer form.
    assert has_element?(view, "form#ns-answer input[name='_id'][value='#{interaction.id}']")

    html =
      view
      |> form("#ns-answer", %{
        "answers" => %{"0" => %{"own_response" => "Start with the US market."}}
      })
      |> render_submit()

    reloaded = Repo.get!(IssueThreadInteraction, interaction.id)
    assert reloaded.status == :responded
    # Response is posted as a thread comment (not written onto payload).
    assert Enum.any?(Comments.list_comments(issue.id), &(&1.body == "Start with the US market."))
    assert html =~ "Start with the US market."
    assert has_element?(view, "#thread .tm.sys", "asked: “Which market first?”")
  end

  test "simple attach-proof gate opens form and attaches work product", %{issue: issue} do
    {:ok, issue} =
      Issues.update_issue(issue, %{
        description: "Owner request is clear.",
        status: :in_progress
      })

    {:ok, view, html} = live(conn(), "/issues/#{issue.id}")

    assert has_element?(view, "#deliverables #res-attach", "Attach result")
    assert html =~ "Attach result"

    html =
      view
      |> element("#res-attach")
      |> render_click()

    assert html =~ "Work product form opened"
    assert has_element?(view, "#deliverables #issue-work-product-form")
    assert has_element?(view, "#deliverables form#attach-result")

    html =
      view
      |> form("#attach-result", %{
        "work_product" => %{
          "title" => "Simple Proof Bundle",
          "url" => "https://example.com/simple-proof",
          "description" => "Owner-visible proof from Simple mode."
        }
      })
      |> render_submit()

    assert html =~ "Work product attached"
    assert html =~ "Simple Proof Bundle"

    assert has_element?(view, "#deliverables a[href='https://example.com/simple-proof']")

    [wp] = WorkProducts.list_work_products(issue.id)
    assert wp.title == "Simple Proof Bundle"
    assert wp.url == "https://example.com/simple-proof"
  end

  test "simple set-PR gate opens form, saves URL, and proof chip links to PR", %{issue: issue} do
    {:ok, project} =
      Cympho.Projects.create_project(
        scoped_attrs(%{
          name: "Simple thread PR project",
          prefix: "STPR",
          repo_url: "https://github.com/acme/app"
        })
      )

    {:ok, _issue} =
      Issues.update_issue(issue, %{
        description: "Owner request is clear.",
        status: :in_progress,
        assigned_role: "engineer",
        project_id: project.id
      })

    # A code change without a link makes the PR the missing proof, so Results
    # offers "Set PR link".
    {:ok, _wp} =
      WorkProducts.create_work_product(%{
        issue_id: issue.id,
        title: "Checkout change",
        kind: "code_change"
      })

    {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

    refute has_element?(view, ".ui-advanced-only #res-pr-b")
    html = view |> element("#res-pr-b", "Set PR link") |> render_click()

    assert html =~ "Set the pull request URL below"
    assert has_element?(view, "#deliverables #issue-github-pr")
    assert has_element?(view, "#deliverables form#res-pr")
    refute has_element?(view, ".ui-advanced-only form#res-pr")

    pr_url = "https://github.com/acme/app/pull/99"

    html =
      view
      |> form("#res-pr", %{"url" => pr_url})
      |> render_submit()

    assert html =~ "PR link saved"
    assert has_element?(view, "#deliverables a[href='#{pr_url}']", "PR")

    reloaded = Issues.get_issue!(issue.id)
    assert reloaded.github_pr_url == pr_url
  end
end
