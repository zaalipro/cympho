# Home Paper & Ink Redesign Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Show the next real decision once, followed by the same priority queue in both modes, with operational detail available on demand.

**Architecture:** DashboardLive.Index keeps its existing scoped snapshots, event handlers and refresh subscriptions. NextStep remains authoritative for decisions and actions; Home opts into presentation changes only. Server-rendered summaries and disclosures remain usable without enhancement; a scoped hook manages transient interaction state.

**Tech Stack:** Phoenix LiveView, HEEx, Elixir, PostgreSQL, r3 CSS, vanilla JS, LiveViewTest and Floki.

**Spec:** `/home/nick/.config/claude/cympho/.superpowers/brainstorm/3887828-1797506588/state/` (`P`): `home-shell.tpl:53–127`, `home-study.css` composition, `home-study.js` interaction intent, `stack.svg` exact artwork. Read together; no prototype runtime dependency.

## Global Constraints

- One fresh `muse-ember-1.1` maximum-effort worker per task, serial on `feature/home-paper-ink-redesign`. Review each diff and RED/GREEN evidence before handoff. No git state changes, deployments or infrastructure work.
- No new queries, dependencies, permissions, routes, fabricated data, preview panels, replacement shell or duplicate controls. Preserve scoped events, confirmations, pending locks and return paths.
- Scope CSS to `.cy-r3 [data-page=home]` in C; existing tokens only, both themes, 1180px/640px breakpoints, 44px phone targets, visible focus, forced colors and reduced motion. Incorporate styling in each slice.
- Use authenticated LiveView mounts and real records/events, no mocks. Adapt obsolete copy/structure assertions only; retain exact role, counts, destinations, ordering and mutation checks.
- Repository-relative file keys: H/L = `lib/cympho_web/live/dashboard_live/index.html.heex` / `lib/cympho_web/live/dashboard_live/index.ex`; N = `lib/cympho_web/live/next_step.ex`; C = `assets/css/r3-pages/home.css`; J = `assets/js/app.js`; K = `assets/js/home.js`; D/S = `test/cympho_web/live/dashboard_live_test.exs` / `test/cympho_web/live/simple_mode_copy_test.exs`.
- From checkout root define `check() { bash .superpowers/home-checks/run-tests "test/cympho_web/live/dashboard_live_test.exs:$1"; }`. Set `n` to each affected test's current declaration line. RED must fail on the stated behavior before implementation; GREEN repeats every selected line, nonzero cases, zero failures. Setup failures are not RED.

## Review Focus

1. A stall overlaps a signoff or failed run: the winning interaction must remain actionable (T1).
2. Viewer switches modes while a manager pauses work: no leaked controls or reordered decisions (T2).
3. Active work coexists with impaired dispatch; today's spend differs from budget usage (T3).
4. Zero slots or thousands of tasks cannot yield misleading percentages or unbounded DOM (T4).
5. A patch lands during typing, help or tab navigation: no lost draft, stale submission or hidden focus (T5–6).

---

### Task 1: Deliver the illustrated blocker decision end to end

**Files:** Modify H:38–42, N `pair/1` and generic rendering, C, D; create `priv/static/images/home-blocker.svg` (A).

**Interfaces:** `NextStep.pair/1` gains `attr :home, :boolean, default: false`; only H passes `home={true}`. Consume `@next_item`, existing view/action tuples, agents and spending.

- [ ] Add D “only overdue blocked navigation leads show artwork”: mount a fresh blocked issue, then age its update 45 minutes without an active run and remount. Assert one `.next`, actual escaped title, ticket, “Blocked over 30 min”, `.next .ink a.pw[href='/issues/#{issue.id}?from=/']` labeled “Review blocker”, `.nub`, and decorative image. Refute art on fresh, failed, nonblocked and signoff cases.
- [ ] Pin the navigation contract in D with `assert [_] = Floki.find(main_doc(view), ".next .ink a.pw[href='/issues/#{issue.id}?from=/'] .nub")` and `assert has_element?(view, ".next img[src='/images/home-blocker.svg'][alt=''][aria-hidden=true]")`.
- [ ] RED: `check "$n"` fails on missing illustrated lead.
- [ ] Copy `stack.svg` from P to A unchanged. For Home's blocked `:stuck_issue` with navigation primary only, render the spec note, title, reason, existing target and `alt="" aria-hidden="true"` art. Unify paper/ink into one inverse surface; art right at 36%, max 200px, 157px Advanced, 78px phone without overlap. Preserve actual reasons for other problems.
- [ ] GREEN: `check "$n"`; rerun question/options, approval, verification, resume, spending-stop, stopped, ended-run, server-off and all-clear cases. **Accept:** one primary where actionable, original outcomes and hotkey selector; no changed non-Home defaults.

### Task 2: Share the header and priority queue across modes

**Files:** H:1–71, N `row/1`, C, D. Read J's mode contract.

**Interfaces:** `#home-mode[data-ui-mode-switch]` with `data-ui-mode-option="simple|advanced"`; `NextStep.row/1` adds `home` default false. Consume `@needs`, `@needs_more`, `@runtime_controls_allowed`.

- [ ] Add D “every role switches; only managers control power”. Assert exactly two options per existing sidebar and new Home switch, one live region, unchanged manager events/denials. Extend ordered queue tests: one `#ny-t`, four distinct destinations in source order, count `length(@needs) + @needs_more`, exact Inbox overflow, no lead repetition or empty card.
- [ ] RED: `check "$n"` fails on missing switch/count.
- [ ] Make `:header_end` unconditional; gate only Advanced company controls. Keep live date/time. Reuse existing pressed-state synchronization, `cympho-ui-mode`, U and Ctrl/Cmd+Enter. Render “Also needs you” once with Inbox link, status tiles, real title/identifier, available agent/time and existing verbs. Preserve hands-off placement and controls with and without queue.
- [ ] GREEN: `check "$n"` including role, queue and hands-off regressions. **Accept:** same decisions in both modes, no secondary inbox or altered ranking.

### Task 3: Combine Work now, rolling day and automatic-start advice

**Files:** H `.lower` and day, L `assign_metrics/1`, C, D, S.

**Interfaces:** `#home-summary` wraps `#work-t` and `#day-t`; private `start_notice(company, services) -> nil | :disabled | :not_running | :degraded` uses existing operations snapshot.

- [ ] Add D “work counts status independently of dispatch”: one each in-progress, todo, in-review, blocked, backlog, done yields 1/2/1, total 4. Check disabled starts with running work, no false outage for unrelated gaps, independent rolling/budget values, no-limit and unpriced states. S retains exact safe links and excludes `/operations#*` from Simple.
- [ ] RED: `check "$n"` fails on missing summary.
- [ ] Render plain Running/Queued/Blocked counts; link real issue filters, disclosing todo and in_review separately. Show “Automatic starts need attention” only for actual dispatcher/required-service trouble, explain next steps and separate company pause. No company means no warning.
- [ ] Link Finished and Spent to `/activity` and `/costs`; retain `@day_start`–`@now`, `@finished`, `@spent_today`, separate `@spending` window, limits and meter in disclosure. Queue:summary 1.37:1, stack by 1180px, span lone summary.
- [ ] GREEN: `check "$n"` and `bash .superpowers/home-checks/run-tests test/cympho_web/live/simple_mode_copy_test.exs`. **Accept:** no mixed windows, fake filters or implied halt.

### Task 4: Add bounded Advanced work and capacity detail

**Files:** L, H Work now, C, D.

**Interfaces:** `capacity_used(%{running_runs: r, total_slots: s}) -> 0..100 | nil`; Advanced-only `#home-distribution`, `#home-capacity`.

- [ ] Add D “capacity measures runs, not configured slot mix”: idle six slots 0%, one run 17%, no slots no meter. Assert zero tasks no marks, three tasks three marks, >60 tasks at most three segments.
- [ ] RED: `check "$n"` fails on absent distribution/meter.
- [ ] Draw one mark per task through 60, then proportional nonempty buckets; keep exact labeled counts. Clamp rounded `100*r/s` to meter bounds, expose raw ratio, pressure and `/operations#runtime-capacity`; zero slots show “No capacity configured”. Tighten Advanced gaps/rows to 13/60px versus 16/70px Simple.
- [ ] GREEN: `check "$n"`. **Accept:** no division by zero, phantom marks or Simple diagnostics.

### Task 5: Replace the operator wall with three live panels

**Files:** H Advanced region, L presentation helpers, C, J, create K, D.

**Interfaces:** `Home` hook on `#home-tray`; `#home-operations.ui-advanced-only`, `home-tab-{issues,readiness,activity}` control corresponding `home-panel-*` IDs.

- [ ] Add D “Operations routes exceptions and updates scoped Activity”: assert three linked tabs, exact exception-row count, runtime/failure links, real readiness score, CEO command only when ready, company-only PubSub entry and `/operations` link. Retain existing action/diagnostic assertions.
- [ ] RED: `check "$n"` fails on missing panels.
- [ ] Render Issues from start notice, recent failures and guide gaps; Readiness from checks, CEO brief, signoff context and goals; Activity from latest three live entries with timestamps and `/activity`. Include honest empty states. Move setup/later actions, execution, patrol, throughput, routines, costs and organization details into deliberate links/disclosures; remove duplicate cards, not access.
- [ ] Register K in J. Enhance server sections into tabs, Issues initially selected; click, Left/Right wrap, Home/End, roving tabindex, hidden inactive panels. Reapply selection without stealing focus on `updated`; clean listeners on `destroyed`. Never ignore live content.
- [ ] GREEN: `check "$n"`. **Accept:** diagnostics reachable once, CEO safeguards intact, feed stays live.

### Task 6: Complete progressive help, patch safety and phone layout

**Files:** H, N Home question/lead, K, C, D.

**Interfaces:** Stable `#home-help-{next,queue,work,day,ops}` disclosures, keyed question controls inside `#ns-answer`, `details#home-team.team-m`.

- [ ] Add D “help and team survive decision changes”: assert labeled explanations, roster links/unread chips, one form and changed interaction ID after real answer submission.
- [ ] RED: `check "$n"` fails on missing disclosures.
- [ ] Explain real priority, queue, counts, windows and Operations. Enhance native help for hover/focus, press/tap, outside dismissal and Escape; preserve open state across patches. Restore visible focus when mode hides controls. Preserve same-question drafts; reset on identity change. Place phone team after Operations; wrap long text and tabs.
- [ ] GREEN: `check "$n"`. **Accept:** keyboard/touch parity, no stale inputs or duplicate IDs.

### Task 7: Verify the integrated redesign

**Files:** Read-only all mapped files and P. **Interfaces:** Consume six workers’ evidence; return command results and visual gaps.

- [ ] RED gate: missing evidence or regression blocks acceptance; reproduce via `check "$n"` before returning to owner.
- [ ] GREEN: `bash .superpowers/home-checks/run-tests --max-cases 12`; `mise exec -- mix compile --warnings-as-errors`; `mise exec -- mix format --check-formatted`; `mise exec -- mix credo --strict`; `mise exec -- mix assets.build`; `git diff --check`.
- [ ] Ego Lite only if available: compare both modes/themes at 1440/1180/640/390/320px; verify role gates, U persistence, single shortcut, live patches during typing/help/Activity, Escape, focus and phone team. **Accept:** zero command failures; report unavailable browser checks explicitly, never substitute another browser.
