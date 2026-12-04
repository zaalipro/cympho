defmodule Cympho.NotificationsTest do
  use Cympho.DataCase, async: true

  alias Cympho.Notifications
  alias Cympho.Notifications.Message

  describe "Message" do
    test "creates a message with required fields" do
      msg = Message.new("Subject", "Body", "user-123")
      assert msg.subject == "Subject"
      assert msg.body == "Body"
      assert msg.user_id == "user-123"
      assert msg.metadata == %{}
    end

    test "creates a message with metadata" do
      metadata = %{issue_id: "issue-456", action: "created"}
      msg = Message.new("Subject", "Body", "user-123", metadata)
      assert msg.metadata == metadata
    end
  end

  describe "notify/3" do
    test "returns error when user not found" do
      result = Notifications.notify("Subject", "Body", "nonexistent-user-id")
      assert result == {:error, :user_not_found}
    end
  end

  describe "notify_with_retry/3" do
    test "returns error when user not found" do
      result = Notifications.notify_with_retry("Subject", "Body", "nonexistent-user-id")
      assert result == {:error, :user_not_found}
    end
  end

  describe "test_webhook/2" do
    test "returns immediately for an invalid URL" do
      resolver = fn _host, _family -> flunk("invalid URLs must not be resolved") end
      requester = fn _target, _headers, _body -> flunk("invalid URLs must not be sent") end

      assert Notifications.test_webhook("http://127.0.0.1/hook",
               resolver: resolver,
               requester: requester
             ) == {:error, :invalid_url}
    end

    test "rejects a private DNS answer without sending" do
      resolver = fn "hooks.example", family ->
        case family do
          :inet -> {:ok, [{10, 0, 0, 1}]}
          :inet6 -> {:error, :nxdomain}
        end
      end

      requester = fn _target, _headers, _body -> flunk("private targets must not be sent") end

      assert Notifications.test_webhook("https://hooks.example/hook",
               resolver: resolver,
               requester: requester
             ) == {:error, :blocked_webhook_url}
    end

    test "does not follow redirects" do
      test_pid = self()

      resolver = fn "hooks.example", family ->
        case family do
          :inet -> {:ok, [{8, 8, 8, 8}]}
          :inet6 -> {:error, :nxdomain}
        end
      end

      requester = fn target, _headers, _body ->
        send(test_pid, {:request, target})
        {:ok, 302}
      end

      assert Notifications.test_webhook("https://hooks.example/hook",
               resolver: resolver,
               requester: requester
             ) == {:error, {:http_error, 302}}

      assert_receive {:request, %{address: {8, 8, 8, 8}}}
      refute_receive {:request, _target}
    end
  end
end

defmodule Cympho.NotificationsGoalRunTest do
  @moduledoc """
  Spec 1.14: a winning finish makes at most one `goal_run_ended` hand-over
  per eligible company member. If the finish effects never run, no message
  is handed over and the cleanup re-drive does not retry it. The Dispatcher
  attempts delivery on each enabled channel that allows the event; a member
  with email and Telegram on can get both.

  There is at most one warning per run, only when a tick sees the run still
  running at or above 80 % of its spend or run limit. A run that reaches a
  limit between ticks can end without a warning.
  """
  use Cympho.DataCase, async: false

  import Mock

  alias Cympho.{
    Companies,
    GoalRuns,
    GoalRunsFixtures,
    Notifications,
    OwnerAttention,
    Users
  }

  alias Cympho.GoalRuns.GoalRun

  setup do
    ctx = GoalRunsFixtures.mission_company!(budget_monthly_cents: 200_000)
    Users.ensure_default_prefs(ctx.user.id)

    turned_off = member!(ctx.company, "turned-off")
    prefs = Users.ensure_default_prefs(turned_off.id)
    email = Enum.find(prefs, &(&1.channel_type == "email"))
    {:ok, _} = Users.update_pref_events(email.id, %{"goal_run_ended" => false})

    no_channel = member!(ctx.company, "no-channel")
    Users.ensure_default_prefs(no_channel.id)
    {:ok, _} = Users.upsert_notification_pref(no_channel.id, "email", %{enabled: false})

    Map.merge(ctx, %{turned_off: turned_off, no_channel: no_channel})
  end

  describe "the run-ended message" do
    test "a finish delivers one goal_run_ended email to an enabled recipient", ctx do
      run =
        GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{
          spend_limit_usd: Decimal.new("1250"),
          max_runs: 93
        })

      GoalRunsFixtures.spend!(hd(ctx.seed_issues), ctx.ceo, "1250.37")
      open_count = length(ctx.seed_issues)
      report_url = "#{CymphoWeb.Endpoint.url()}/goals/#{ctx.goal.id}/run"

      with_mock Notifications, [:passthrough],
        notify_async: fn subject, body, target_user_id, metadata ->
          {:ok, pid} = :meck.passthrough([subject, body, target_user_id, metadata])

          on_exit(fn ->
            ref = Process.monitor(pid)
            assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 10_000
            assert reason in [:normal, :noproc]
          end)

          {:ok, pid}
        end do
        assert {:ok, _ended} = GoalRuns.finish(run, :spend_limit)
      end

      subject = "Hands-off run ended: Stopped at the spending limit"
      body = assert_email(ctx.user, subject)

      assert String.split(body, "\n") == [
               "#{ctx.company.name}: #{ctx.goal.title}",
               "Stopped at the spending limit.",
               "Recorded spend $1,250.37 of $1,250 and used 0 of 93 runs.",
               "#{open_count} tasks under this goal are left open.",
               "Open the report: #{report_url}"
             ]

      refute_receive {:email, %{subject: ^subject}}, 300
    end

    test "enqueues once per winning finish, skips disabled members, and sends none on a second finish",
         ctx do
      test_pid = self()
      ordinary = member!(ctx.company, "ordinary")
      Users.ensure_default_prefs(ordinary.id)
      {:ok, _} = Users.upsert_notification_pref(ordinary.id, "email", %{enabled: false})
      {:ok, _} = Users.upsert_notification_pref(ordinary.id, "telegram", %{enabled: true})
      {:ok, _} = Users.upsert_notification_pref(ordinary.id, "webhook", %{enabled: true})

      other = GoalRunsFixtures.mission_company!()
      Users.ensure_default_prefs(other.user.id)

      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal)
      metadata = %{type: "goal_run_ended", goal_run_id: run.id, goal_id: ctx.goal.id}
      subject = "Hands-off run ended: Stopped on the stop date"

      with_mock Notifications, [:passthrough],
        notify_async: fn subject, body, target_user_id, metadata ->
          send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
          {:ok, self()}
        end do
        assert {:ok, _ended} = GoalRuns.finish(run, :deadline)

        for user_id <- [ctx.user.id, ordinary.id] do
          assert_received {:notify_enqueued, ^user_id, ^subject, _body, ^metadata}
        end

        refute_received {:notify_enqueued, _, _, _, _}

        assert {:error, :already_ended} = GoalRuns.finish(run, :owner_stopped)
        refute_received {:notify_enqueued, _, _, _, _}
      end
    end

    test "a flush hands over each distinct queued run once, in finish order, past a missing run",
         ctx do
      test_pid = self()
      user_id = ctx.user.id
      key = :cympho_goal_run_end_alerts

      with_mock Notifications, [:passthrough],
        notify_async: fn _subject, _body, target, metadata ->
          send(test_pid, {:notify_enqueued, target, metadata.goal_run_id})
          {:ok, self()}
        end do
        Process.put(key, [])

        try do
          first = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal)
          assert {:ok, _} = GoalRuns.finish(first, :owner_stopped)
          Process.put(key, [Ecto.UUID.generate() | Process.get(key)])
          second = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal)
          assert {:ok, _} = GoalRuns.finish(second, :owner_stopped)
          Process.put(key, [second.id | Process.get(key)])
          refute_received {:notify_enqueued, _, _}

          log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = GoalRuns.flush_end_alerts() end)

          assert log =~ "GoalRuns: could not send the run-ended alert"
          assert Process.get(key, :absent) == :absent
          assert_received {:notify_enqueued, ^user_id, sent_first}
          assert_received {:notify_enqueued, ^user_id, sent_second}
          assert [sent_first, sent_second] == [first.id, second.id]
          refute_received {:notify_enqueued, _, _}
        after
          Process.delete(key)
        end
      end
    end

    test "goal_met includes the open-task count in the label and keeps absolute link", ctx do
      test_pid = self()
      user_id = ctx.user.id

      for issue <- ctx.seed_issues do
        {:ok, _} = Cympho.Issues.transition_issue(issue, :cancelled)
      end

      GoalRunsFixtures.goal_task!(ctx.company, ctx.goal, %{status: :backlog})
      GoalRunsFixtures.goal_task!(ctx.company, ctx.goal, %{status: :blocked})

      # Origin-only exclusion control, not the run's attached planning task.
      GoalRunsFixtures.goal_task!(ctx.company, ctx.goal, %{origin_type: "backlog_planner"})

      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal)

      with_mock Notifications, [:passthrough],
        notify_async: fn subject, body, target_user_id, metadata ->
          send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
          {:ok, self()}
        end do
        assert {:ok, _ended} = GoalRuns.finish(run, :goal_met)

        assert_received {:notify_enqueued, ^user_id,
                         "Hands-off run ended: Goal met, 2 tasks left open", body, _metadata}

        assert String.split(body, "\n") == [
                 "#{ctx.company.name}: #{ctx.goal.title}",
                 "Goal met, 2 tasks left open.",
                 "Recorded spend $0 of $1,500 and used 0 of 400 runs.",
                 "2 tasks under this goal are left open.",
                 "Open the report: #{CymphoWeb.Endpoint.url()}/goals/#{ctx.goal.id}/run"
               ]
      end
    end

    test "one open task reads in the singular", ctx do
      test_pid = self()
      user_id = ctx.user.id

      for issue <- ctx.seed_issues,
          do: {:ok, _} = Cympho.Issues.transition_issue(issue, :cancelled)

      GoalRunsFixtures.goal_task!(ctx.company, ctx.goal, %{status: :backlog})
      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal)

      with_mock Notifications, [:passthrough],
        notify_async: fn subject, body, target, _metadata ->
          send(test_pid, {:notify_enqueued, target, subject, body})
          {:ok, self()}
        end do
        assert {:ok, _ended} = GoalRuns.finish(run, :goal_met)
      end

      assert_received {:notify_enqueued, ^user_id,
                       "Hands-off run ended: Goal met, 1 task left open", body}

      assert Enum.at(String.split(body, "\n"), 3) == "1 task under this goal is left open."
    end

    test "end-alert exceptions and exits are logged and do not block owner attention or run events",
         ctx do
      test_pid = self()
      user_id = ctx.user.id
      goal_id = ctx.goal.id
      company_id = ctx.company.id
      :ok = OwnerAttention.subscribe(company_id)
      :ok = GoalRuns.subscribe(company_id)

      raising_run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal)
      raising_id = raising_run.id

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_mock Notifications, [:passthrough],
            notify_async: fn _subject, _body, target, metadata ->
              send(test_pid, {:attempted, target, metadata})
              raise "boom"
            end do
            assert {:ok, _ended} = GoalRuns.finish(raising_run, :deadline)
          end
        end)

      assert_received {:attempted, ^user_id,
                       %{type: "goal_run_ended", goal_run_id: ^raising_id, goal_id: ^goal_id}}

      assert log =~ "GoalRuns: could not enqueue a run alert"
      assert_receive {:owner_attention_changed, ^company_id}
      assert_receive {:goal_run_changed, ^raising_id}

      exiting_run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal)
      exiting_id = exiting_run.id

      exit_log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_mock Notifications, [:passthrough],
            notify_async: fn _subject, _body, target, metadata ->
              send(test_pid, {:attempted, target, metadata})
              exit(:boom)
            end do
            assert {:ok, _ended} = GoalRuns.finish(exiting_run, :owner_stopped)
          end
        end)

      assert_received {:attempted, ^user_id,
                       %{type: "goal_run_ended", goal_run_id: ^exiting_id, goal_id: ^goal_id}}

      assert exit_log =~ "GoalRuns: could not enqueue a run alert"
      assert_receive {:owner_attention_changed, ^company_id}
      assert_receive {:goal_run_changed, ^exiting_id}
    end

    test "one member's failed hand-over does not stop another member's alert", ctx do
      test_pid = self()
      member = member!(ctx.company, "second")
      Users.ensure_default_prefs(member.id)

      for failure <- [:error, :exit] do
        run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal)
        event = %{type: "goal_run_ended", goal_run_id: run.id, goal_id: ctx.goal.id}
        first = :ets.new(:first_recipient, [:private])

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            with_mock Notifications, [:passthrough],
              notify_async: fn _subject, _body, target, metadata ->
                # Fail only the first actual recipient's ID, whichever ID the query gave first.
                :ets.insert_new(first, {:id, target})

                if target == :ets.lookup_element(first, :id, 2) do
                  send(test_pid, {:rejected, target, metadata})

                  case failure do
                    :error -> {:error, :unavailable}
                    :exit -> exit(:boom)
                  end
                else
                  send(test_pid, {:notify_enqueued, target, metadata})
                  {:ok, self()}
                end
              end do
              assert {:ok, _ended} = GoalRuns.finish(run, :owner_stopped)
            end
          end)

        assert log =~ "GoalRuns: could not enqueue a run alert"
        assert_received {:rejected, failed_id, ^event}
        assert_received {:notify_enqueued, healthy_id, ^event}
        assert Enum.sort([failed_id, healthy_id]) == Enum.sort([ctx.user.id, member.id])
        refute_received {:rejected, _, _}
        refute_received {:notify_enqueued, _, _}
      end
    end

    test "an unreadable preference is skipped without silencing another member", ctx do
      test_pid = self()
      user_id = ctx.user.id
      unreadable = member!(ctx.company, "unreadable")

      Repo.insert!(%Notifications.NotificationPreference{
        user_id: unreadable.id,
        channel_type: "email",
        enabled: true,
        config: %{"events" => "broken"}
      })

      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal)
      event = %{type: "goal_run_ended", goal_run_id: run.id, goal_id: ctx.goal.id}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_mock Notifications, [:passthrough],
            notify_async: fn _subject, _body, target, metadata ->
              send(test_pid, {:notify_enqueued, target, metadata})
              {:ok, self()}
            end do
            assert {:ok, _ended} = GoalRuns.finish(run, :owner_stopped)
          end
        end)

      assert log =~ "GoalRuns: skipped an unreadable alert preference"
      assert_received {:notify_enqueued, ^user_id, ^event}
      refute_received {:notify_enqueued, _, _}
    end

    test "a run pointing at another company's goal sends neither company an alert", ctx do
      test_pid = self()
      other = GoalRunsFixtures.mission_company!()
      Users.ensure_default_prefs(other.user.id)

      # The fixture inserts these IDs directly, without the normal Start checks.
      run = GoalRunsFixtures.goal_run!(ctx.company, other.goal)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_mock Notifications, [:passthrough],
            notify_async: fn _subject, _body, target, metadata ->
              send(test_pid, {:notify_enqueued, target, metadata})
              {:ok, self()}
            end do
            assert {:ok, _ended} = GoalRuns.finish(run, :owner_stopped)
          end
        end)

      assert log =~ "could not send the run-ended alert"
      refute_received {:notify_enqueued, _, _}
    end
  end

  describe "the 80 % warning" do
    test "80 % of the spend limit delivers one warning email and stays silent on stale re-ticks",
         ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      control_room_url = "#{CymphoWeb.Endpoint.url()}/goals/#{ctx.goal.id}/run"

      test_pid = self()
      user_id = ctx.user.id

      run =
        GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{
          spend_limit_usd: Decimal.new("10"),
          last_ticked_at: DateTime.add(now, -1, :second)
        })

      task = GoalRunsFixtures.goal_task!(ctx.company, ctx.goal)
      GoalRunsFixtures.spend!(task, ctx.ceo, "8")
      run_id = run.id
      goal_id = ctx.goal.id
      :ok = GoalRuns.subscribe(ctx.company.id)

      with_mocks([
        {Cympho.PubSubGuard, [:passthrough],
         [
           company_broadcast: fn
             company_id, "goal_runs", {:goal_run_changed, ^run_id} = msg ->
               result = :meck.passthrough([company_id, "goal_runs", msg])
               GoalRunsFixtures.spend!(task, ctx.ceo, "1")
               result

             company_id, suffix, msg ->
               :meck.passthrough([company_id, suffix, msg])
           end
         ]},
        {Notifications, [:passthrough],
         [
           notify_async: fn subject, body, target_user_id, metadata ->
             {:ok, pid} = :meck.passthrough([subject, body, target_user_id, metadata])

             on_exit(fn ->
               ref = Process.monitor(pid)
               assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 10_000
               assert reason in [:normal, :noproc]
             end)

             send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
             {:ok, pid}
           end
         ]}
      ]) do
        assert :ok = GoalRuns.tick(run, now)
      end

      assert_received {:notify_enqueued, ^user_id, "A hands-off run is near a limit",
                       warning_body,
                       %{type: "goal_run_ended", goal_run_id: ^run_id, goal_id: ^goal_id}}

      refute_received {:notify_enqueued, _, _, _, _}
      body = assert_email(ctx.user, "A hands-off run is near a limit")
      date = Calendar.strftime(run.stop_on, "%a %-d %b")

      expected_body =
        Enum.join(
          [
            "#{ctx.company.name}: #{ctx.goal.title}",
            "Recorded spend $8 of $10 and used 0 of 400 runs.",
            "It stops at the first of: goal met, $10 spent, 400 runs, #{date}.",
            "Open the control room: #{control_room_url}"
          ],
          "\n"
        )

      assert body == expected_body
      assert warning_body == expected_body
      assert_receive {:goal_run_changed, ^run_id}
      assert Decimal.equal?(GoalRuns.usage(run).spent, Decimal.new("9"))

      warned = Repo.get!(GoalRun, run.id)
      assert warned.status == :running
      assert warned.warned_at == now

      with_mock Notifications, [:passthrough],
        notify_async: fn subject, body, target_user_id, metadata ->
          send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
          {:ok, self()}
        end do
        # Both the original stale `run` (`warned_at: nil`) and a stale struct with matching
        # `last_ticked_at` produce zero additional enqueues.
        assert :ok = GoalRuns.tick(run, now)
        assert :ok = GoalRuns.tick(%{run | last_ticked_at: now}, now)
        later = DateTime.add(now, 60, :second)
        assert :ok = GoalRuns.tick(Repo.get!(GoalRun, run_id), later)
        fresh = Repo.get!(GoalRun, run_id)
        assert fresh.last_ticked_at == later
        assert fresh.warned_at == now
        refute_received {:notify_enqueued, _, _, _, _}
        refute_received {:goal_run_changed, _}
      end
    end

    test "a concurrent warned_at claim keeps its timestamp and sends nothing", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      earlier = DateTime.add(now, -5, :second)
      test_pid = self()
      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{spend_limit_usd: Decimal.new(10)})
      task = GoalRunsFixtures.goal_task!(ctx.company, ctx.goal)
      GoalRunsFixtures.spend!(task, ctx.ceo, "8")
      :ok = GoalRuns.subscribe(ctx.company.id)

      with_mocks([
        {GoalRuns, [:passthrough],
         [
           provider_wait_until: fn r, _now ->
             Repo.update!(Ecto.Changeset.change(Repo.get!(GoalRun, r.id), warned_at: earlier))
             send(test_pid, :warn_claim_raced)
             nil
           end
         ]},
        {Notifications, [:passthrough],
         [
           notify_async: fn subject, body, user_id, metadata ->
             send(test_pid, {:notify_enqueued, user_id, subject, body, metadata})
             {:ok, self()}
           end
         ]}
      ]) do
        assert :ok = GoalRuns.tick(run, now)
      end

      assert_received :warn_claim_raced
      assert Repo.get!(GoalRun, run.id).warned_at == earlier
      refute_received {:goal_run_changed, _}
      refute_received {:notify_enqueued, _, _, _, _}
    end

    test "80 % of the run limit enqueues once for allowed recipients and ignores disabled ones",
         ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      test_pid = self()
      user_id = ctx.user.id
      eligible = member!(ctx.company, "eligible")
      Users.ensure_default_prefs(eligible.id)
      {:ok, _} = Users.upsert_notification_pref(eligible.id, "telegram", %{enabled: true})
      slug = "other-#{System.unique_integer([:positive])}"
      {:ok, other} = Companies.create_company(%{name: "Other", slug: slug})
      outsider = member!(other, "eligible-elsewhere")
      Users.ensure_default_prefs(outsider.id)

      run =
        GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{
          started_by_user_id: ctx.user.id,
          max_runs: 5,
          spend_limit_usd: Decimal.new("1000"),
          started_at: DateTime.add(now, -3600, :second)
        })

      run_id = run.id
      task = GoalRunsFixtures.goal_task!(ctx.company, ctx.goal)
      at = task.inserted_at

      for _ <- 1..4,
          do: GoalRunsFixtures.agent_run!(ctx.ceo, task, %{started_at: at, completed_at: at})

      GoalRunsFixtures.spend!(task, ctx.ceo, "3.68")
      :ok = GoalRuns.subscribe(ctx.company.id)

      subject = "A hands-off run is near a limit"
      metadata = %{type: "goal_run_ended", goal_run_id: run.id, goal_id: ctx.goal.id}
      date = Calendar.strftime(run.stop_on, "%a %-d %b")

      body =
        Enum.join(
          [
            "#{ctx.company.name}: #{ctx.goal.title}",
            "Recorded spend $3.68 of $1,000 and used 4 of 5 runs.",
            "It stops at the first of: goal met, $1,000 spent, 5 runs, #{date}.",
            "Open the control room: #{CymphoWeb.Endpoint.url()}/goals/#{ctx.goal.id}/run"
          ],
          "\n"
        )

      tag = make_ref()
      on_exit(fn -> :telemetry.detach(tag) end)

      :ok =
        :telemetry.attach(
          tag,
          [:cympho, :repo, :query],
          fn _, _, meta, _ ->
            if self() == test_pid and meta[:source] == "goal_runs" and
                 Regex.match?(~r/^SELECT\b.*\bFOR UPDATE\b/s, meta.query) do
              send(test_pid, {tag, :locked})
            end
          end,
          nil
        )

      with_mock Notifications, [:passthrough],
        notify_async: fn s, b, user_id, m ->
          send(test_pid, {tag, {:enqueue, Repo.in_transaction?(), user_id, s, b, m}})
          {:ok, self()}
        end do
        assert :ok = GoalRuns.tick(run, now)
        # Select by tag alone: an enqueue before the lock must not be skipped over.
        assert_received {^tag, first}
        assert first == :locked

        for id <- [user_id, eligible.id] do
          assert_received {^tag, {:enqueue, true, ^id, ^subject, ^body, ^metadata}}
        end

        refute_received {^tag, {:enqueue, _, _, _, _, _}}
        assert_receive {:goal_run_changed, ^run_id}
        warned = Repo.get!(GoalRun, run_id)
        assert warned.status == :running
        assert warned.warned_at == now

        later = DateTime.add(now, 60, :second)
        assert :ok = GoalRuns.tick(warned, later)
        fresh = Repo.get!(GoalRun, run_id)
        assert fresh.last_ticked_at == later
        assert fresh.warned_at == now
        refute_received {^tag, {:enqueue, _, _, _, _, _}}
        refute_received {:goal_run_changed, _}
      end
    end

    test "under 80 % nothing is claimed or enqueued", ctx do
      test_pid = self()
      user_id = ctx.user.id
      task = GoalRunsFixtures.goal_task!(ctx.company, ctx.goal)
      prior_start = task.inserted_at
      prior_end = DateTime.add(prior_start, 1, :second)
      start = DateTime.add(prior_end, 1, :second)
      now = DateTime.add(start, 1, :second)

      GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{
        status: :ended,
        stop_reason: :owner_stopped,
        started_at: prior_start,
        idle_since: prior_start,
        last_ticked_at: prior_end,
        ended_at: prior_end,
        acknowledged_at: start,
        inserted_at: prior_start,
        updated_at: start
      })

      # This goal's lifetime spend crosses 80 %; the new run's own spend does not.
      GoalRunsFixtures.spend!(task, ctx.ceo, "0.02")
      |> Ecto.Changeset.change(inserted_at: prior_end, updated_at: prior_end)
      |> Repo.update!()

      run =
        GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{
          started_at: start,
          idle_since: start,
          last_ticked_at: start,
          inserted_at: start,
          updated_at: start,
          spend_limit_usd: Decimal.new("10")
        })

      run_id = run.id

      GoalRunsFixtures.spend!(task, ctx.ceo, "7.99")
      |> Ecto.Changeset.change(inserted_at: now, updated_at: now)
      |> Repo.update!()

      :ok = GoalRuns.subscribe(ctx.company.id)

      with_mock Notifications, [:passthrough],
        notify_async: fn subject, body, target_user_id, metadata ->
          send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
          {:ok, self()}
        end do
        assert :ok = GoalRuns.tick(run, now)
        fresh = Repo.get!(GoalRun, run_id)
        assert fresh.status == :running
        assert is_nil(fresh.warned_at)
        refute_received {:notify_enqueued, _, _, _, _}
        refute_received {:goal_run_changed, _}

        later = DateTime.add(now, 60, :second)

        GoalRunsFixtures.spend!(task, ctx.ceo, "0.02")
        |> Ecto.Changeset.change(inserted_at: later, updated_at: later)
        |> Repo.update!()

        assert :ok = GoalRuns.tick(fresh, later)

        assert_received {:notify_enqueued, ^user_id, "A hands-off run is near a limit", _,
                         %{goal_run_id: ^run_id}}

        refute_received {:notify_enqueued, _, _, _, _}
        assert_receive {:goal_run_changed, ^run_id}
        refute_received {:goal_run_changed, _}
        assert Repo.get!(GoalRun, run_id).warned_at == later
      end
    end

    test "a jump past 80 % of runs warns once even if spend crosses next", ctx do
      task = GoalRunsFixtures.goal_task!(ctx.company, ctx.goal)
      now = task.inserted_at
      later = DateTime.add(now, 60, :second)
      test_pid = self()
      user_id = ctx.user.id

      run =
        GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{
          started_at: DateTime.add(now, -3600, :second),
          max_runs: 6,
          spend_limit_usd: Decimal.new("10")
        })

      run_id = run.id

      for _ <- 1..4,
          do: GoalRunsFixtures.agent_run!(ctx.ceo, task, %{started_at: now, completed_at: now})

      :ok = GoalRuns.subscribe(ctx.company.id)

      with_mock Notifications, [:passthrough],
        notify_async: fn subject, body, target_user_id, metadata ->
          send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
          {:ok, self()}
        end do
        assert :ok = GoalRuns.tick(run, now)
        fresh = Repo.get!(GoalRun, run_id)
        assert is_nil(fresh.warned_at)
        refute_received {:goal_run_changed, _}
        refute_received {:notify_enqueued, _, _, _, _}

        GoalRunsFixtures.agent_run!(ctx.ceo, task, %{started_at: now, completed_at: later})
        assert :ok = GoalRuns.tick(fresh, later)

        assert_received {:notify_enqueued, ^user_id, "A hands-off run is near a limit", _,
                         %{goal_run_id: ^run_id}}

        refute_received {:notify_enqueued, _, _, _, _}
        assert_receive {:goal_run_changed, ^run_id}
        warned = Repo.get!(GoalRun, run_id)
        assert warned.warned_at == later

        third = DateTime.add(later, 60, :second)

        GoalRunsFixtures.spend!(task, ctx.ceo, "8.01")
        |> Ecto.Changeset.change(inserted_at: third, updated_at: third)
        |> Repo.update!()

        assert :ok = GoalRuns.tick(warned, third)
        fresh = Repo.get!(GoalRun, run_id)
        assert fresh.last_ticked_at == third
        assert fresh.warned_at == later
        refute_received {:goal_run_changed, _}
        refute_received {:notify_enqueued, _, _, _, _}
      end
    end

    test "runs warn from exactly 80 %, only this run is claimed, and the text keeps the tick's figures",
         ctx do
      task = GoalRunsFixtures.goal_task!(ctx.company, ctx.goal)
      now = task.inserted_at
      later = DateTime.add(now, 60, :second)
      test_pid = self()
      user_id = ctx.user.id
      other = GoalRunsFixtures.mission_company!()
      other_run = GoalRunsFixtures.goal_run!(other.company, other.goal)

      run =
        GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{
          started_at: DateTime.add(now, -3600, :second),
          max_runs: 24,
          stop_on: ~U[2099-01-05 12:00:00Z]
        })

      run_id = run.id

      for _ <- 1..19,
          do: GoalRunsFixtures.agent_run!(ctx.ceo, task, %{started_at: now, completed_at: now})

      GoalRunsFixtures.spend!(task, ctx.ceo, "8")
      :ok = GoalRuns.subscribe(ctx.company.id)

      # Each tick's provider look-up comes after the tick read its usage; it records one more dollar.
      with_mocks([
        {GoalRuns, [:passthrough],
         [
           provider_wait_until: fn _r, _now ->
             GoalRunsFixtures.spend!(task, ctx.ceo, "1")
             nil
           end
         ]},
        {Notifications, [:passthrough],
         [
           notify_async: fn subject, body, target_user_id, metadata ->
             send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
             {:ok, self()}
           end
         ]}
      ]) do
        # 19 of 24 runs is 79.2 %: no claim.
        assert :ok = GoalRuns.tick(run, now)
        fresh = Repo.get!(GoalRun, run_id)
        assert is_nil(fresh.warned_at)
        refute_received {:goal_run_changed, _}
        refute_received {:notify_enqueued, _, _, _, _}

        # 20 of 24 runs is 83.3 %: one warning, with the $9 this tick read.
        GoalRunsFixtures.agent_run!(ctx.ceo, task, %{started_at: now, completed_at: later})
        assert :ok = GoalRuns.tick(fresh, later)
      end

      body =
        Enum.join(
          [
            "#{ctx.company.name}: #{ctx.goal.title}",
            "Recorded spend $9 of $1,500 and used 20 of 24 runs.",
            "It stops at the first of: goal met, $1,500 spent, 24 runs, Mon 5 Jan.",
            "Open the control room: #{CymphoWeb.Endpoint.url()}/goals/#{ctx.goal.id}/run"
          ],
          "\n"
        )

      assert_received {:notify_enqueued, ^user_id, "A hands-off run is near a limit", ^body,
                       %{goal_run_id: ^run_id}}

      refute_received {:notify_enqueued, _, _, _, _}
      assert_receive {:goal_run_changed, ^run_id}
      assert Repo.get!(GoalRun, run_id).warned_at == later
      assert is_nil(Repo.get!(GoalRun, other_run.id).warned_at)
      assert Decimal.equal?(GoalRuns.usage(run).spent, Decimal.new("10"))
    end

    test "a stale running input cannot warn after a finish", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      test_pid = self()
      user_id = ctx.user.id
      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{spend_limit_usd: Decimal.new(10)})
      run_id = run.id
      GoalRunsFixtures.spend!(GoalRunsFixtures.goal_task!(ctx.company, ctx.goal), ctx.ceo, "8")

      with_mock Notifications, [:passthrough],
        notify_async: fn subject, body, target_user_id, metadata ->
          send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
          {:ok, self()}
        end do
        assert {:ok, _} = GoalRuns.finish(run, :owner_stopped)

        assert_received {:notify_enqueued, ^user_id, "Hands-off run ended: Stopped by you", _,
                         %{goal_run_id: ^run_id}}

        :ok = GoalRuns.subscribe(ctx.company.id)
        assert :ok = GoalRuns.tick(run, now)
        refute_received {:notify_enqueued, _, _, _, _}
      end

      refute_received {:goal_run_changed, _}
      assert is_nil(Repo.get!(GoalRun, run_id).warned_at)
    end

    test "finish after the running reread prevents the warning claim", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      test_pid = self()
      user_id = ctx.user.id
      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{spend_limit_usd: Decimal.new(10)})
      run_id = run.id
      GoalRunsFixtures.spend!(GoalRunsFixtures.goal_task!(ctx.company, ctx.goal), ctx.ceo, "8")
      :ok = GoalRuns.subscribe(ctx.company.id)

      with_mocks([
        {GoalRuns, [:passthrough],
         [
           provider_wait_until: fn r, _now ->
             {:ok, _} =
               Task.async(fn -> GoalRuns.finish(r.id, :owner_stopped) end) |> Task.await()

             nil
           end
         ]},
        {Notifications, [:passthrough],
         [
           notify_async: fn subject, body, target_user_id, metadata ->
             send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
             {:ok, self()}
           end
         ]}
      ]) do
        assert :ok = GoalRuns.tick(run, now)
      end

      fresh = Repo.get!(GoalRun, run_id)
      assert fresh.status == :ended
      assert is_nil(fresh.warned_at)
      assert_receive {:goal_run_changed, ^run_id}
      refute_received {:goal_run_changed, _}

      assert_received {:notify_enqueued, ^user_id, "Hands-off run ended: Stopped by you", _,
                       %{goal_run_id: ^run_id}}

      refute_received {:notify_enqueued, _, _, _, _}
    end

    test "warning is skipped if finish wins before claim or between claim and locked check",
         ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      test_pid = self()
      user_id = ctx.user.id
      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{spend_limit_usd: Decimal.new(10)})
      run_id = run.id
      GoalRunsFixtures.spend!(GoalRunsFixtures.goal_task!(ctx.company, ctx.goal), ctx.ceo, "8")
      :ok = GoalRuns.subscribe(ctx.company.id)
      fired = make_ref()

      try do
        with_mocks([
          {Cympho.PubSubGuard, [:passthrough],
           [
             company_broadcast: fn
               company_id, "goal_runs", {:goal_run_changed, ^run_id} = msg ->
                 result = :meck.passthrough([company_id, "goal_runs", msg])

                 unless Process.put(fired, true) do
                   row = Repo.get!(GoalRun, run_id)
                   send(test_pid, {:before_finish, row.status, row.warned_at})
                   {:ok, _} = GoalRuns.finish(run_id, :owner_stopped)
                 end

                 result

               company_id, suffix, msg ->
                 :meck.passthrough([company_id, suffix, msg])
             end
           ]},
          {Notifications, [:passthrough],
           [
             notify_async: fn subject, body, target_user_id, metadata ->
               send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
               {:ok, self()}
             end
           ]}
        ]) do
          assert :ok = GoalRuns.tick(run, now)
        end
      after
        Process.delete(fired)
      end

      assert_received {:before_finish, :running, ^now}
      ended = Repo.get!(GoalRun, run_id)
      assert ended.status == :ended
      assert ended.warned_at == now
      assert_receive {:goal_run_changed, ^run_id}
      assert_receive {:goal_run_changed, ^run_id}
      refute_received {:goal_run_changed, _}

      assert_received {:notify_enqueued, ^user_id, "Hands-off run ended: Stopped by you", _,
                       %{goal_run_id: ^run_id}}

      refute_received {:notify_enqueued, _, _, _, _}
    end

    test "Pause after the running reread prevents the warning claim", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      test_pid = self()
      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{spend_limit_usd: Decimal.new(10)})
      run_id = run.id
      GoalRunsFixtures.spend!(GoalRunsFixtures.goal_task!(ctx.company, ctx.goal), ctx.ceo, "8")
      :ok = GoalRuns.subscribe(ctx.company.id)

      with_mocks([
        {GoalRuns, [:passthrough],
         [
           provider_wait_until: fn r, _now ->
             {:ok, _} = Task.async(fn -> GoalRuns.pause(r, ctx.user) end) |> Task.await()
             nil
           end
         ]},
        {Notifications, [:passthrough],
         [
           notify_async: fn subject, body, target_user_id, metadata ->
             send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
             {:ok, self()}
           end
         ]}
      ]) do
        assert :ok = GoalRuns.tick(run, now)
      end

      paused = Repo.get!(GoalRun, run_id)
      assert paused.status == :paused
      assert is_nil(paused.warned_at)
      assert_receive {:goal_run_changed, ^run_id}
      refute_received {:goal_run_changed, _}
      refute_received {:notify_enqueued, _, _, _, _}
    end

    test "Pause after the warning claim suppresses the hand-over", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      test_pid = self()
      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{spend_limit_usd: Decimal.new(10)})
      run_id = run.id
      GoalRunsFixtures.spend!(GoalRunsFixtures.goal_task!(ctx.company, ctx.goal), ctx.ceo, "8")
      :ok = GoalRuns.subscribe(ctx.company.id)
      fired = make_ref()

      try do
        with_mocks([
          {Cympho.PubSubGuard, [:passthrough],
           [
             company_broadcast: fn
               company_id, "goal_runs", {:goal_run_changed, ^run_id} = msg ->
                 result = :meck.passthrough([company_id, "goal_runs", msg])

                 unless Process.put(fired, true) do
                   {:ok, _} = GoalRuns.pause(run, ctx.user)
                 end

                 result

               company_id, suffix, msg ->
                 :meck.passthrough([company_id, suffix, msg])
             end
           ]},
          {Notifications, [:passthrough],
           [
             notify_async: fn subject, body, target_user_id, metadata ->
               send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
               {:ok, self()}
             end
           ]}
        ]) do
          assert :ok = GoalRuns.tick(run, now)
        end
      after
        Process.delete(fired)
      end

      paused = Repo.get!(GoalRun, run_id)
      assert paused.status == :paused
      assert paused.warned_at == now
      assert_receive {:goal_run_changed, ^run_id}
      assert_receive {:goal_run_changed, ^run_id}
      refute_received {:goal_run_changed, _}
      refute_received {:notify_enqueued, _, _, _, _}
    end

    test "warning exceptions and exits do not stop the run broadcast or fail tick/2", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      :ok = GoalRuns.subscribe(ctx.company.id)
      task = GoalRunsFixtures.goal_task!(ctx.company, ctx.goal)
      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{spend_limit_usd: Decimal.new(10)})
      run_id = run.id
      GoalRunsFixtures.spend!(task, ctx.ceo, "8")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_mock Notifications, [:passthrough],
            notify_async: fn _subject, _body, _user_id, _metadata -> raise "boom" end do
            assert :ok = GoalRuns.tick(run, now)
          end
        end)

      assert log =~ "GoalRuns: could not enqueue a run alert"
      refute log =~ "could not send the 80 percent warning"
      assert_receive {:goal_run_changed, ^run_id}
      refute_received {:goal_run_changed, _}
      warned = Repo.get!(GoalRun, run_id)
      assert warned.status == :running
      assert warned.warned_at == now
    end

    test "an exit building the warning does not undo its broadcast or claim", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      test_pid = self()
      company_id = ctx.company.id
      goal_id = ctx.goal.id
      :ok = GoalRuns.subscribe(company_id)
      task = GoalRunsFixtures.goal_task!(ctx.company, ctx.goal)
      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{spend_limit_usd: Decimal.new(10)})
      run_id = run.id
      GoalRunsFixtures.spend!(task, ctx.ceo, "8")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_mocks([
            {Cympho.Goals, [:passthrough],
             [get_company_goal: fn ^company_id, ^goal_id -> exit(:boom) end]},
            {Notifications, [:passthrough],
             [
               notify_async: fn subject, body, user_id, metadata ->
                 send(test_pid, {:notify_enqueued, user_id, subject, body, metadata})
                 {:ok, self()}
               end
             ]}
          ]) do
            assert :ok = GoalRuns.tick(run, now)
          end
        end)

      assert log =~ "GoalRuns: 80 percent warning exited"
      assert_receive {:goal_run_changed, ^run_id}
      refute_received {:goal_run_changed, _}
      assert Repo.get!(GoalRun, run_id).warned_at == now
      refute_received {:notify_enqueued, _, _, _, _}
    end

    test "an exception building the warning is logged outside the lock and keeps its claim and refresh",
         ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      test_pid = self()
      :ok = GoalRuns.subscribe(ctx.company.id)
      task = GoalRunsFixtures.goal_task!(ctx.company, ctx.goal)
      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{spend_limit_usd: Decimal.new(10)})
      run_id = run.id
      GoalRunsFixtures.spend!(task, ctx.ceo, "8")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_mocks([
            {Cympho.Goals, [:passthrough],
             [
               get_company_goal: fn _company_id, _goal_id ->
                 send(test_pid, {:building, Repo.in_transaction?()})
                 raise "boom"
               end
             ]},
            {Notifications, [:passthrough],
             [
               notify_async: fn subject, body, user_id, metadata ->
                 send(test_pid, {:notify_enqueued, user_id, subject, body, metadata})
                 {:ok, self()}
               end
             ]}
          ]) do
            assert :ok = GoalRuns.tick(run, now)
          end
        end)

      assert_received {:building, false}
      assert log =~ "GoalRuns: could not send the 80 percent warning"
      assert_receive {:goal_run_changed, ^run_id}
      refute_received {:goal_run_changed, _}
      assert Repo.get!(GoalRun, run_id).warned_at == now
      refute_received {:notify_enqueued, _, _, _, _}
    end

    test "a failed warning broadcast still hands over the warning once", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      test_pid = self()
      user_id = ctx.user.id
      company_id = ctx.company.id
      task = GoalRunsFixtures.goal_task!(ctx.company, ctx.goal)
      run = GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{spend_limit_usd: Decimal.new(10)})
      run_id = run.id
      GoalRunsFixtures.spend!(task, ctx.ceo, "8")

      with_mocks([
        {Cympho.PubSubGuard, [:passthrough],
         [
           company_broadcast: fn
             ^company_id, "goal_runs", {:goal_run_changed, ^run_id} ->
               send(test_pid, :warning_refresh_attempt)
               raise "refresh unavailable"

             id, suffix, msg ->
               :meck.passthrough([id, suffix, msg])
           end
         ]},
        {Notifications, [:passthrough],
         [
           notify_async: fn subject, body, target_user_id, metadata ->
             send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
             {:ok, self()}
           end
         ]}
      ]) do
        log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = GoalRuns.tick(run, now) end)
        assert log =~ "goal run effect failed"
        assert_received :warning_refresh_attempt
        refute_received :warning_refresh_attempt

        assert_received {:notify_enqueued, ^user_id, "A hands-off run is near a limit", _,
                         %{goal_run_id: ^run_id}}

        refute_received {:notify_enqueued, _, _, _, _}
        warned = Repo.get!(GoalRun, run_id)
        assert warned.status == :running
        assert warned.warned_at == now

        later = DateTime.add(now, 60, :second)
        assert :ok = GoalRuns.tick(warned, later)
        fresh = Repo.get!(GoalRun, run_id)
        assert fresh.last_ticked_at == later
        assert fresh.warned_at == now
        refute_received :warning_refresh_attempt
        refute_received {:notify_enqueued, _, _, _, _}
      end
    end
  end

  defp assert_email(user, subject) do
    address = user.email

    assert_receive {:email, %{to: [{_, ^address}], subject: ^subject, text_body: body}}, 2_000

    body
  end

  defp member!(company, label) do
    unique = System.unique_integer([:positive])

    {:ok, user} =
      Users.create_user(%{email: "#{label}-#{unique}@example.com", name: "#{label} #{unique}"})

    {:ok, _} =
      Companies.create_membership(%{user_id: user.id, company_id: company.id, role: "member"})

    user
  end
end
