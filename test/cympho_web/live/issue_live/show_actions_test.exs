defmodule CymphoWeb.IssueLive.ShowActionsTest do
  @moduledoc """
  The task sheet's server side (Rooms spec 04, package A9): the handlers that
  changed for the sheet (PR link or number, attach without a kind, the answers
  map, other requests, the Start picker, one open form, legacy gate links) and
  the facts `assign_task/1` keeps fresh at event time.

  Not async: the Start picker test switches agent runs on for the app.
  """
  use CymphoWeb.LiveCase, async: false

  alias Cympho.{Agents, Comments, Documents, IssueThreadInteractions, Issues, Projects, Repo}
  alias Cympho.Wakes.AgentWake
  alias Cympho.WorkProducts

  setup %{current_company: company} do
    {:ok, agent} =
      Agents.create_agent(%{
        company_id: company.id,
        name: "Ravi",
        role: :engineer,
        status: :idle
      })

    %{company: company, agent: agent}
  end

  defp issue!(company, attrs) do
    {:ok, issue} =
      Issues.create_issue(
        Map.merge(
          %{company_id: company.id, title: "Ship the pricing page", priority: :medium},
          attrs
        )
      )

    issue
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns
  defp doc(view), do: view |> render() |> Floki.parse_fragment!()
  defp keys(blockers), do: Enum.map(blockers, & &1.key)

  defp question!(issue, agent, questions) do
    {:ok, interaction} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: issue.id,
        kind: :ask_user_questions,
        created_by_agent_id: agent.id,
        payload: %{"questions" => questions}
      })

    interaction
  end

  # An in-review task waiting on the owner (a final-review wake), so the sheet
  # shows the review card with its fix rows.
  defp review!(company, agent, attrs) do
    issue = issue!(company, Map.merge(%{status: :in_review, assignee_id: agent.id}, attrs))

    Repo.insert!(%AgentWake{
      agent_id: agent.id,
      issue_id: issue.id,
      reason: "final_review_required",
      status: "pending",
      triggered_by_type: "system",
      triggered_by_id: issue.id
    })

    issue
  end

  defp project!(company) do
    letters =
      System.unique_integer([:positive])
      |> Integer.digits(26)
      |> Enum.map_join(&<<?A + &1>>)

    prefix = String.slice("Q" <> letters, 0, 8)

    {:ok, project} =
      Projects.create_project(%{
        company_id: company.id,
        name: "Sheet project #{prefix}",
        prefix: prefix,
        repo_url: "https://github.com/acme/app"
      })

    project
  end

  describe "pull request link or number (R-A43)" do
    test "a PR number saves as the number", %{conn: conn, company: company} do
      issue = issue!(company, %{status: :in_progress, project_id: project!(company).id})
      {:ok, view, _html} = live(conn, "/issues/#{issue.id}")

      render_click(view, "resolve_review_gate", %{"action" => "code_reference"})
      assert assigns(view).show_pr_form

      render_submit(view, "set_github_pr_url", %{"url" => "#42"})

      saved = Issues.get_issue!(issue.id)
      assert saved.github_pr_number == 42
      assert saved.github_pr_url == nil
      refute assigns(view).show_pr_form

      # Zero is not a PR number: it is refused as a link and keeps #42.
      render_submit(view, "set_github_pr_url", %{"url" => "0"})
      assert Issues.get_issue!(issue.id).github_pr_number == 42
    end

    test "a PR URL in the project repo saves as the URL", %{conn: conn, company: company} do
      issue = issue!(company, %{status: :in_progress, project_id: project!(company).id})
      {:ok, view, _html} = live(conn, "/issues/#{issue.id}")

      html =
        render_submit(view, "set_github_pr_url", %{"url" => "https://github.com/acme/app/pull/4"})

      assert html =~ "PR link saved."
      saved = Issues.get_issue!(issue.id)
      assert saved.github_pr_url == "https://github.com/acme/app/pull/4"
      assert saved.github_pr_number == nil
    end
  end

  test "attach without kind becomes url or document", %{conn: conn, company: company} do
    issue = issue!(company, %{status: :in_progress})
    {:ok, view, _html} = live(conn, "/issues/#{issue.id}")

    render_submit(view, "attach_work_product", %{
      "work_product" => %{"title" => "Pricing PR", "url" => "https://example.com/pr/1"}
    })

    render_submit(view, "attach_work_product", %{
      "work_product" => %{"title" => "Notes", "url" => "", "kind" => ""}
    })

    kinds = issue.id |> WorkProducts.list_work_products() |> Map.new(&{&1.title, &1.kind})
    assert kinds == %{"Pricing PR" => "url", "Notes" => "document"}
  end

  test "multi-question answer posts one comment with both answers", %{
    conn: conn,
    company: company,
    agent: agent
  } do
    issue = issue!(company, %{status: :in_progress, assignee_id: agent.id})

    question =
      question!(issue, agent, [
        %{"question" => "Which plan first?", "options" => ["Pro", "Team"]},
        %{"question" => "Launch when?", "options" => ["Monday", "Friday"]}
      ])

    {:ok, view, _html} = live(conn, "/issues/#{issue.id}")
    assert [_] = Floki.find(doc(view), "form#ns-answer[data-iid='#{question.id}']")
    before = length(Issues.get_issue!(issue.id) |> Repo.preload(:comments) |> Map.get(:comments))

    html =
      view
      |> element("form#ns-answer")
      |> render_submit(%{
        "answers" => %{
          "0" => %{"response" => "Pro"},
          "1" => %{"response" => "own", "own_response" => "After the beta"}
        }
      })

    assert html =~ "Answer sent."
    assert IssueThreadInteractions.get_interaction!(question.id).status == :responded

    comments = Issues.get_issue!(issue.id) |> Repo.preload(:comments) |> Map.get(:comments)
    assert length(comments) == before + 1
    body = Enum.max_by(comments, & &1.inserted_at, DateTime).body
    assert body =~ "Which plan first? — Pro"
    assert body =~ "Launch when? — After the beta"
    assert Floki.find(doc(view), "form#ns-answer") == []
  end

  test "save_description refreshes close blockers in the same render", %{
    conn: conn,
    company: company,
    agent: agent
  } do
    issue = review!(company, agent, %{description: nil})
    {:ok, view, _html} = live(conn, "/issues/#{issue.id}")

    assert :owner_request in keys(assigns(view).close_blockers)
    assert [_] = Floki.find(doc(view), "#dc-r li.fxr[data-k='owner_request']")

    render_click(view, "start_editing", %{"field" => "description"})

    # The handler's own reply: the `{:issue_updated, _}` broadcast it causes is
    # handled only after this render.
    html =
      render_submit(view, "save_description", %{"description" => "Ship the new pricing tiers."})

    assert Floki.find(Floki.parse_fragment!(html), "li.fxr[data-k='owner_request']") == []
    refute :owner_request in keys(assigns(view).close_blockers)
  end

  describe "other requests (R-A56)" do
    test "a second pending question opens, answers, and the card falls back", %{
      conn: conn,
      company: company,
      agent: agent
    } do
      issue = issue!(company, %{status: :in_progress, assignee_id: agent.id})
      first = question!(issue, agent, [%{"question" => "Which plan first?"}])
      second = question!(issue, agent, [%{"question" => "Which region?"}])

      {:ok, view, _html} = live(conn, "/issues/#{issue.id}")
      assert [_] = Floki.find(doc(view), "form#ns-answer[data-iid='#{first.id}']")
      assert [_] = Floki.find(doc(view), "ul.others button[phx-value-id='#{second.id}']")

      render_click(view, "select_request", %{"id" => second.id})
      assert assigns(view).selected_interaction_id == second.id
      assert [_] = Floki.find(doc(view), "form#ns-answer[data-iid='#{second.id}']")

      view
      |> element("form#ns-answer")
      |> render_submit(%{"answers" => %{"0" => %{"own_response" => "EU first"}}})

      assert IssueThreadInteractions.get_interaction!(second.id).status == :responded
      assert IssueThreadInteractions.get_interaction!(first.id).status == :pending
      assert assigns(view).selected_interaction_id == nil
      assert [_] = Floki.find(doc(view), "form#ns-answer[data-iid='#{first.id}']")
    end

    test "an empty id clears the selection; a foreign or answered id is refused", %{
      conn: conn,
      company: company,
      agent: agent
    } do
      issue = issue!(company, %{status: :in_progress, assignee_id: agent.id})
      first = question!(issue, agent, [%{"question" => "Which plan first?"}])
      second = question!(issue, agent, [%{"question" => "Which region?"}])
      other = issue!(company, %{status: :in_progress, assignee_id: agent.id})
      foreign = question!(other, agent, [%{"question" => "Elsewhere?"}])

      {:ok, view, _html} = live(conn, "/issues/#{issue.id}")
      render_click(view, "select_request", %{"id" => second.id})
      render_click(view, "select_request", %{"id" => ""})
      assert assigns(view).selected_interaction_id == nil

      view
      |> element("form#ns-answer[data-iid='#{first.id}']")
      |> render_submit(%{"answers" => %{"0" => %{"own_response" => "Pro first"}}})

      assert IssueThreadInteractions.get_interaction!(first.id).status == :responded
      assert render_click(view, "select_request", %{"id" => first.id}) =~ "Request not found"
      assert assigns(view).selected_interaction_id == nil

      render_click(view, "select_request", %{"id" => foreign.id})
      assert assigns(view).selected_interaction_id == nil
    end
  end

  describe "Start picker (R-A58)" do
    setup do
      original = Application.get_env(:cympho, :orchestrator, [])
      Application.put_env(:cympho, :orchestrator, Keyword.put(original, :enabled, true))
      on_exit(fn -> Application.put_env(:cympho, :orchestrator, original) end)
    end

    test "the verification gate opens it; closing is idempotent", %{
      conn: conn,
      company: company,
      agent: agent
    } do
      issue = issue!(company, %{status: :todo, assignee_id: agent.id})
      {:ok, view, _html} = live(conn, "/issues/#{issue.id}")

      html = render_click(view, "resolve_review_gate", %{"action" => "verification"})

      assert html =~ "Pick an agent to start the check."
      assert assigns(view).show_agent_panel
      assert_push_event(view, "rooms:open", %{id: "pop-start"})
      [pop] = Floki.find(doc(view), "#pop-start")
      assert Floki.attribute(pop, "hidden") == []
      assert [_] = Floki.find(pop, "form#start-f input[name='agent_id'][value='#{agent.id}']")

      render_click(view, "toggle_agent_panel", %{})
      render_click(view, "toggle_agent_panel", %{})
      refute assigns(view).show_agent_panel
      assert [pop] = Floki.find(doc(view), "#pop-start")
      assert Floki.attribute(pop, "hidden") != []
    end
  end

  test "with runs off the verification gate opens the picker with the reason (R-A58)", %{
    conn: conn,
    company: company,
    agent: agent
  } do
    issue = issue!(company, %{status: :todo, assignee_id: agent.id})
    {:ok, view, _html} = live(conn, "/issues/#{issue.id}")

    html = render_click(view, "resolve_review_gate", %{"action" => "verification"})

    refute html =~ "Pick an agent to start the check."
    [pop] = Floki.find(Floki.parse_fragment!(html), "#pop-start")
    assert Floki.attribute(pop, "hidden") == []
    assert Floki.text(pop) =~ "Agent runs are off on this server."
    assert Floki.find(pop, "form#start-f") == []
  end

  test "editing the pinned plan makes its confirmation stale without a remount (R-A63)", %{
    conn: conn,
    company: company,
    agent: agent
  } do
    issue = issue!(company, %{status: :in_progress, assignee_id: agent.id})

    {:ok, document} =
      Documents.create_document(%{
        issue_id: issue.id,
        key: "plan",
        title: "Plan",
        format: "markdown",
        body: "# Plan\n\nVersion one"
      })

    {:ok, confirmation} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: issue.id,
        kind: :request_confirmation,
        created_by_agent_id: agent.id,
        payload: %{"message" => "Approve this plan?", "target_document_id" => document.id}
      })

    {:ok, view, _html} = live(conn, "/issues/#{issue.id}")
    assert assigns(view).stale_confirm_ids == MapSet.new()
    assert [_] = Floki.find(doc(view), "#ns-confirm .pw")

    {:ok, _} = Documents.update_document(document, %{body: "# Plan\n\nVersion two"})

    wait_until(fn ->
      assert assigns(view).stale_confirm_ids == MapSet.new([confirmation.id])
    end)

    assert [_] = Floki.find(doc(view), "#ns-confirm p.stale")
    assert Floki.find(doc(view), "#ns-confirm .pw") == []
  end

  test "opening the attach form closes the brief editor: one open form (R-A70)", %{
    conn: conn,
    company: company,
    agent: agent
  } do
    issue = review!(company, agent, %{description: nil})
    {:ok, view, _html} = live(conn, "/issues/#{issue.id}")
    assert [_] = Floki.find(doc(view), "#dc-r li.fxr[data-k='work_product']")

    render_click(view, "start_editing", %{"field" => "description"})
    assert [_] = Floki.find(doc(view), "form#fx-brief")

    render_click(view, "resolve_review_gate", %{"action" => "work_product"})

    page = doc(view)
    assert Floki.find(page, "form#fx-brief") == []
    assert [_] = Floki.find(page, "form#fx-result")
    assert [pw] = Floki.find(page, ".pw")
    assert [_] = Floki.find(page, "form#fx-result .pw")
    assert Floki.attribute(pw, "type") == ["submit"]
    assert assigns(view).editing == nil
  end

  describe "legacy gate links keep their anchors (R-A67)" do
    test "?gate=work_product opens the attach form with the old anchor", %{
      conn: conn,
      company: company
    } do
      issue = issue!(company, %{status: :in_progress})
      {:ok, view, _html} = live(conn, "/issues/#{issue.id}?gate=work_product")

      assert_push_event(view, "issue:replace_url", %{
        url: "/issues/" <> _ = url
      })

      assert url =~ "#issue-work-product-form"
      page = doc(view)
      assert [_] = Floki.find(page, "form#attach-result")
      assert [_] = Floki.find(page, "#issue-work-product-form")
    end

    test "?gate=owner_update fills the composer through the hook", %{
      conn: conn,
      company: company
    } do
      issue = issue!(company, %{status: :in_progress})
      {:ok, view, _html} = live(conn, "/issues/#{issue.id}?gate=owner_update")

      scope = "task:#{issue.id}"
      assert_push_event(view, "composer:fill", %{scope: ^scope, text: text})
      assert text =~ "[owner_update]"
      assert [_] = Floki.find(doc(view), "#issue-comments")
    end
  end

  test "a posted update clears the composer; a template fills it (§S6)", %{
    conn: conn,
    company: company
  } do
    issue = issue!(company, %{status: :in_progress})
    {:ok, view, _html} = live(conn, "/issues/#{issue.id}")
    scope = "task:#{issue.id}"

    view
    |> element("form#task-composer")
    |> render_submit(%{"comment" => %{"body" => "Pricing copy is final."}})

    assert_push_event(view, "composer:sent", %{scope: ^scope})
    assert Enum.any?(Comments.list_comments(issue.id), &(&1.body == "Pricing copy is final."))

    render_click(view, "use_comment_template", %{"template" => "blocked"})
    assert_push_event(view, "composer:fill", %{scope: ^scope, text: "[blocked]" <> _})
  end
end
