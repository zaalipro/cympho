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

      assert {:ok, _ended} = GoalRuns.finish(run, :spend_limit)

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
