defmodule CymphoWeb.NextStepTest do
  use ExUnit.Case, async: false

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias Cympho.Goals.Goal
  alias Cympho.GoalRuns.GoalRun
  alias CymphoWeb.NextStep

  defp doc(html), do: Floki.parse_fragment!(html)
  defp text(doc, selector), do: doc |> Floki.find(selector) |> Floki.text() |> squish()
  defp squish(text), do: text |> String.replace(~r/\s+/u, " ") |> String.trim()

  describe "answer_from_params/1" do
    test "a chosen option is the answer" do
      assert NextStep.answer_from_params(%{"_id" => "q1", "response" => " Email first "}) ==
               {:ok, "q1", "Email first"}
    end

    test "the own row sends the written answer" do
      params = %{"_id" => "q1", "response" => "own", "own_response" => " Retry once "}
      assert NextStep.answer_from_params(params) == {:ok, "q1", "Retry once"}
    end

    test "a written answer without a chosen row is sent" do
      params = %{"_id" => "q1", "response" => "", "own_response" => "Retry once"}
      assert NextStep.answer_from_params(params) == {:ok, "q1", "Retry once"}
    end

    test "nothing chosen and nothing written is refused" do
      assert NextStep.answer_from_params(%{"_id" => "q1"}) == {:error, :empty}

      assert NextStep.answer_from_params(%{
               "_id" => "q1",
               "response" => "own",
               "own_response" => " "
             }) ==
               {:error, :empty}

      assert NextStep.answer_from_params(%{"response" => "Email first"}) == {:error, :empty}
    end

    test "answers map: one answer is its text" do
      chosen = %{"0" => %{"q" => "Which channel?", "response" => " Email first "}}

      assert NextStep.answer_from_params(%{"_id" => "q1", "answers" => chosen}) ==
               {:ok, "q1", "Email first"}

      # A question without options is a free-text step: no response field at all.
      free = %{"0" => %{"q" => "Anything else?", "own_response" => " Retry once "}}

      assert NextStep.answer_from_params(%{"_id" => "q1", "answers" => free}) ==
               {:ok, "q1", "Retry once"}
    end

    test "several answers become question — answer lines" do
      answers = %{
        "1" => %{"q" => " Which day? ", "response" => "own", "own_response" => " Friday "},
        "0" => %{"q" => "Which channel?", "response" => "Email first"},
        "10" => %{"q" => "Who signs off?", "response" => "", "own_response" => "Ada"},
        "2" => %{"q" => "  ", "response" => "Yes"},
        "note" => %{"q" => "Ignored", "response" => "not a step"}
      }

      assert NextStep.answer_from_params(%{"_id" => "q1", "answers" => answers}) ==
               {:ok, "q1",
                "Which channel? — Email first\nWhich day? — Friday\nQuestion 3 — Yes\nWho signs off? — Ada"}
    end

    test "an empty step refuses" do
      answers = %{
        "0" => %{"q" => "Which channel?", "response" => "Email first"},
        "1" => %{"q" => "Which day?", "response" => "own", "own_response" => "  "}
      }

      assert NextStep.answer_from_params(%{"_id" => "q1", "answers" => answers}) ==
               {:error, :empty}

      missing = %{"0" => %{"q" => "Which day?"}}

      assert NextStep.answer_from_params(%{"_id" => "q1", "answers" => missing}) ==
               {:error, :empty}

      assert NextStep.answer_from_params(%{"_id" => "q1", "answers" => %{}}) == {:error, :empty}

      forged = %{"0" => %{"response" => %{"x" => "y"}, "own_response" => ["a"]}}

      assert NextStep.answer_from_params(%{"_id" => "q1", "answers" => forged}) ==
               {:error, :empty}
    end

    test "a zero-question payload is one free-text step under the message" do
      answers = %{"0" => %{"q" => "Ship the draft as is?", "own_response" => "Yes, ship it"}}

      assert NextStep.answer_from_params(%{"_id" => "q1", "answers" => answers}) ==
               {:ok, "q1", "Yes, ship it"}
    end

    test "the Home and Inbox shape is unchanged beside the answers map" do
      legacy = %{"_id" => "q1", "response" => "own", "own_response" => " Retry once "}
      assert NextStep.answer_from_params(legacy) == {:ok, "q1", "Retry once"}

      # Without an answers map the flat fields are read as before.
      flat = %{"_id" => "q1", "answers" => "not a map", "response" => "Email first"}
      assert NextStep.answer_from_params(flat) == {:ok, "q1", "Email first"}
    end
  end

  describe "a paused agent" do
    test "Open {agent} goes to its Overview tab, joining from with &" do
      agent = %Cympho.Agents.Agent{id: Ecto.UUID.generate(), name: "Mira", role: :engineer}

      issue = %{
        id: Ecto.UUID.generate(),
        identifier: "NW-10",
        title: "Ship it",
        assignee_id: agent.id
      }

      item = %{
        kind: :agent_paused,
        agent: agent,
        issue: issue,
        title: "Resume Mira",
        summary: "Mira stopped after 3 failed attempts — timed out.",
        runs: [],
        target_path: "/agents/#{agent.id}",
        inserted_at: DateTime.utc_now()
      }

      overview = "/agents/#{agent.id}?tab=dashboard"

      pair = doc(render_component(&NextStep.pair/1, %{item: item, from: "/inbox"}))
      assert text(pair, ~s(a[href="#{overview}&from=/inbox"])) == "Open Mira"

      row = doc(render_component(&NextStep.row/1, %{item: %{item | issue: nil}, n: 1, from: "/"}))
      assert Floki.attribute(row, "a.go", "href") == ["#{overview}&from=/"]
    end
  end

  describe "the company-wide pairs" do
    test "all clear: Nothing needs you, with New task as the one primary" do
      html = render_component(&NextStep.all_clear/1, %{})
      doc = doc(html)

      assert text(doc, ".paper .eyebrow") == "All clear"
      assert text(doc, ".paper .nt") == "Nothing needs you"

      # The heading says "After you add it" once; the effect row does not repeat it.
      assert text(doc, ".ink .ink-h") == "After you add it"

      assert text(doc, ".ink .conseq li") ==
               "Cympho gives it to an agent with the right role, or keeps it in Later if nobody is free."

      assert length(String.split(Floki.text(doc), "After you add it")) == 2

      assert [primary] = Floki.find(doc, ".pw")
      assert Floki.text(primary) =~ "New task"
      assert Floki.attribute(primary, "href") == ["/issues/new"]
      assert Floki.attribute(primary, "data-quick-create-trigger") != []
    end

    test "agents off: Turn agents on, answered by a disclosure" do
      doc = doc(render_component(&NextStep.server_off_step/1, %{}))

      assert text(doc, ".paper .eyebrow") =~ "Agents off"
      assert text(doc, ".paper .nt") == "Turn agents on"
      assert text(doc, ".ink .ink-h") == "Until it changes"
      assert [summary] = Floki.find(doc, ".ink details.howto > summary.pw")
      assert Floki.text(summary) =~ "How to turn agents on"

      assert text(doc, ".ink details.howto p") ==
               "Whoever runs this server turns the orchestrator on; agents then pick up work again."
    end

    test "paused at the limit names the limit and its window" do
      spending = %{spent: Decimal.new("300"), limit: Decimal.new("300"), days: 30, percent: 100.0}
      # The fields every OwnerAttention budget item carries.
      item = %{
        kind: :budget_incident,
        event_type: "budget_exceeded",
        title: "Company budget needs immediate attention",
        summary: "Spending has reached a configured limit.",
        target_path: "/budgets",
        issue: nil,
        agent: nil,
        inserted_at: DateTime.utc_now()
      }

      doc = doc(render_component(&NextStep.pair/1, %{item: item, from: "/", spending: spending}))

      assert text(doc, ".paper .nt") == "Raise the spending limit"

      assert text(doc, ".paper .obj") ==
               "Agents stopped: the $300 limit for the last 30 days was reached."

      assert [_] = Floki.find(doc, ".paper .tk.full")
      assert text(doc, ".paper .tk-legend") == "agents stop"
    end
  end

  describe "an ended hands-off run" do
    setup do
      Cympho.GoalRunsFixtures.enable_goal_run_activation!()
      :ok
    end

    @tag :goal_activation_gate
    test "when activation is off, limit pairs and rows ask for review instead of changing limits" do
      Application.put_env(:cympho, :goal_run_activation_enabled?, false)

      for reason <- [:spend_limit, :run_limit, :deadline] do
        item = run_item(reason)
        pair = doc(render_component(&NextStep.pair/1, %{item: item}))
        row = doc(render_component(&NextStep.row/1, %{item: item, n: 1, from: "/"}))

        assert text(pair, ".paper .nt") == "Review the stopped run"
        assert text(row, ".rt") == "Review the stopped run"
      end
    end

    test "run_title/1 names a verb-first next step for each of the ten stop reasons" do
      assert Map.new(GoalRun.stop_reasons(), &{&1, NextStep.run_title(&1)}) == %{
               goal_met: "Review the finished goal",
               spend_limit: "Raise this goal's spending limit",
               run_limit: "Raise the run limit",
               deadline: "Set a new stop date",
               stalled: "See why work stalled",
               no_capacity: "Free memory on the server",
               ceo_unrecoverable: "Fix the CEO",
               provider_limit: "Check the model provider",
               company_spend_limit: "Raise the company's spending limit",
               owner_stopped: "Choose what happens next"
             }
    end

    test "stopped run shows reason, spend and Open the report as primary" do
      item = run_item(:spend_limit)
      goal_id = item.run.goal_id
      doc = doc(render_component(&NextStep.pair/1, %{item: item}))

      assert text(doc, ".paper .eyebrow") =~ "Run ended"
      assert text(doc, ".paper .eyebrow") =~ "Sat 21 Nov, 11:05"
      assert text(doc, ".paper .nt") == "Raise this goal's spending limit"

      assert text(doc, ".paper .obj.pn-wrap") ==
               "Win rate is 31% over the last 50 deals, up from 22%."

      assert text(doc, ".paper p.meta") == "$412.60 of $1,500 spent on this goal"
      assert Floki.find(doc, ".paper p.meta .sr") == []
      assert Floki.find(doc, ".paper .tk-legend .a") == []
      assert text(doc, ".paper .tk-legend .w") == "80%"
      assert text(doc, ".paper .tk-legend") == "80%"
      assert ["width:27.51%;" <> _] = Floki.attribute(doc, ".paper .tk .tk-fill", "style")
      assert [_] = Floki.find(doc, ".paper .tk")
      assert Floki.find(doc, ".paper .tk.full") == []

      assert text(doc, ".ink .ink-h") == "Until you choose"

      assert Enum.map(Floki.find(doc, ".ink .conseq li"), &squish(Floki.text(&1))) == [
               "This hands-off run has ended.",
               "9 tasks under this goal are still open."
             ]

      assert [primary] = Floki.find(doc, ".pw")
      assert Floki.find(doc, ".ink .pw") == [primary]
      assert squish(Floki.text(primary)) == "Open the report"
      assert Floki.attribute(primary, "href") == ["/goals/#{goal_id}/run?from=/"]

      assert [goal_link] = Floki.find(doc, ".paper .pf a.ul")
      assert squish(Floki.text(goal_link)) == "Open the goal"
      assert Floki.attribute(goal_link, "href") == ["/goals/#{goal_id}?from=/"]
    end

    test "from Inbox the report link comes back to Inbox" do
      item = run_item(:deadline, %{quote: nil})
      doc = doc(render_component(&NextStep.pair/1, %{item: item, from: "/inbox"}))

      assert text(doc, ".paper .obj") == "Stopped on the stop date."
      assert [primary] = Floki.find(doc, ".pw")
      assert Floki.attribute(primary, "href") == ["/goals/#{item.run.goal_id}/run?from=/inbox"]
      goal_href = "/goals/#{item.run.goal_id}?from=/inbox"
      assert text(doc, ~s(.paper .pf a.ul[href="#{goal_href}"])) == "Open the goal"
    end

    test "one open task reads in the singular; with none the row is left out" do
      item_one = run_item(:stalled, %{open_count: 1})
      one = doc(render_component(&NextStep.pair/1, %{item: item_one}))

      assert Enum.map(Floki.find(one, ".ink .conseq li"), &squish(Floki.text(&1))) == [
               "This hands-off run has ended.",
               "1 task under this goal is still open."
             ]

      item_none = run_item(:stalled, %{open_count: 0})
      none = doc(render_component(&NextStep.pair/1, %{item: item_none}))

      assert Enum.map(Floki.find(none, ".ink .conseq li"), &squish(Floki.text(&1))) == [
               "This hands-off run has ended."
             ]
    end

    test "with no words from the CEO the card names the stop reason" do
      evidence = "ACM-49 put the pricing page live."
      base = run_item(:goal_met, %{quote: evidence, open_count: 3})

      for words <- [nil, "", "   "] do
        item = %{base | quote: words}
        doc = doc(render_component(&NextStep.pair/1, %{item: item, from: "/"}))

        assert text(doc, ".paper .nt") == "Review the finished goal"
        assert text(doc, ".paper .obj") == "Goal met, 3 tasks left open."
      end

      supplied = "ACM-52 shipped the switch guide."
      item = %{base | quote: supplied}
      doc = doc(render_component(&NextStep.pair/1, %{item: item}))

      assert text(doc, ".paper .obj") == supplied
      assert text(doc, ".paper .pf") == "Open the goal"
      assert [link] = Floki.find(doc, ".paper .pf a")
      assert Floki.attribute(link, "href") == ["/goals/#{item.run.goal_id}?from=/"]
    end

    test "at the limit the spend meter is full and says so" do
      for {limit, spent, width, full?, visible} <- [
            {"1500", "1200", 80, false, "$1,200 of $1,500 spent on this goal"},
            {"1500", "1499.999", 100, false, "$1,500 of $1,500 spent on this goal"},
            {"1500", "1500", 100, true, "$1,500 of $1,500 spent on this goal"},
            {"1500", "1501", 100, true, "$1,501 of $1,500 spent on this goal"},
            {"1e-309", "1", 100, true, "$1 of $0 spent on this goal"},
            {"999999999.99", "1", 0, false, "$1 of $999,999,999.99 spent on this goal"},
            {"100", "1e-309", 0, false, "$0 of $100 spent on this goal"}
          ] do
        item = run_item(:deadline, %{spent: Decimal.new(spent)})
        run = %{item.run | spend_limit_usd: Decimal.new(limit)}
        doc = doc(render_component(&NextStep.pair/1, %{item: %{item | run: run}}))

        assert [style] = Floki.attribute(doc, ".paper .tk .tk-fill", "style")
        assert List.first(String.split(style, ";")) == "width:#{width}%"
        assert Floki.find(doc, ".paper .tk-legend .a") == []
        assert text(Floki.filter_out(doc, ".sr"), ".paper p.meta") == visible

        if full? do
          assert [_] = Floki.find(doc, ".paper .tk.full")
          assert text(doc, ".paper .tk-legend") == "limit reached"
          assert text(doc, ".paper .tk-legend .z.st") == "limit reached"

          accessible = Floki.filter_out(doc, ~s([aria-hidden="true"]))
          assert text(accessible, ".paper p.meta .sr") == "; the limit is reached"
          assert text(accessible, ".paper p.meta") == visible <> "; the limit is reached"
        else
          assert Floki.find(doc, ".paper .tk.full") == []
          assert text(doc, ".paper .tk-legend") == "80%"
          assert text(doc, ".paper .tk-legend .w") == "80%"
          assert text(doc, ".paper p.meta") == visible
          assert Floki.find(doc, ".paper p.meta .sr") == []
        end
      end
    end

    test "a closed row says Run ended, names the goal and opens the report" do
      item = run_item(:deadline)
      doc = doc(render_component(&NextStep.row/1, %{item: item, n: 1, from: "/"}))

      assert text(doc, ".rt") == "Set a new stop date"
      assert text(doc, ".rm") =~ "Run ended"
      assert text(doc, ".rm .pn-wrap") == "Make Acme the most competitive company in its market"
      assert [go] = Floki.find(doc, "a.go")
      assert squish(Floki.text(go)) == "Open"
      assert Floki.attribute(go, "href") == ["/goals/#{item.run.goal_id}/run?from=/"]
    end

    test "the report adds its own footer link through foot_extra" do
      assigns = %{run: run_item(:goal_met, %{quote: nil}).run}

      doc =
        doc(
          rendered_to_string(~H"""
          <NextStep.run_problem_card
            run={@run}
            spent={Decimal.new("1184.20")}
            quote={nil}
            open_count={0}
            from="/"
          >
            <:foot_extra><a class="ul" href="#close">Close report</a></:foot_extra>
          </NextStep.run_problem_card>
          """)
        )

      assert text(doc, ".nt") == "Review the finished goal"
      assert text(doc, ".obj") == "Goal met."
      assert text(doc, ~s(.pf a.ul[href="#close"])) == "Close report"

      assert Enum.map(Floki.find(doc, ".pf a.ul"), &squish(Floki.text(&1))) == [
               "Open the goal",
               "Close report"
             ]
    end
  end

  # The fields NextStep renders from Task 7.4's hydrated :goal_run_ended item.
  defp run_item(reason, overrides \\ %{}) do
    goal = %Goal{
      id: "6f2b9c1e-4d7a-4b1f-9a3e-2c8d5e7f1a90",
      company_id: "07976da2-e0da-469e-90bc-a0df12578cec",
      title: "Make Acme the most competitive company in its market"
    }

    open_count = Map.get(overrides, :open_count, 9)
    quote = Map.get(overrides, :quote, "Win rate is 31% over the last 50 deals, up from 22%.")

    run = %GoalRun{
      id: "0c3f8a52-9e61-4f0d-b7a4-5d2e1c9b8a71",
      company_id: goal.company_id,
      goal_id: goal.id,
      goal: goal,
      status: :ended,
      stop_reason: reason,
      spend_limit_usd: Decimal.new("1500"),
      max_runs: 400,
      started_at: ~U[2026-11-13 09:12:00Z],
      ended_at: ~U[2026-11-21 11:05:00Z],
      summary: if(reason == :goal_met, do: quote)
    }

    Map.merge(
      %{
        id: "goal-run-#{run.id}",
        kind: :goal_run_ended,
        run: run,
        stop_reason: reason,
        title: GoalRun.reason_label(reason, open_count),
        summary: goal.title,
        target_path: "/goals/#{goal.id}/run",
        issue: nil,
        agent: nil,
        inserted_at: run.ended_at,
        spent: Decimal.new("412.60"),
        open_count: open_count,
        quote: quote
      },
      overrides
    )
  end
end
