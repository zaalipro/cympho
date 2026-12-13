# Handoff (2026-12-12)

Local working note. Untracked on purpose: the repository is public, so do not commit this file, and keep private host names, addresses, ports and keys out of anything that is committed.

## Goal

Cympho is an AI agent orchestration platform (Elixir/Phoenix, see `AGENTS.md`). This stretch of work had three aims:

1. Close a security defect: on Linux, local agent CLIs could read the server's secrets through `/proc`. Fix: every local adapter launches inside a bubblewrap sandbox.
2. Raise autonomy: "hands-off goal runs" stage 1 (the owner sets a goal and four limits; the CEO agent runs it unattended and the run ends with one named reason).
3. Get both live in production and finish the known leftovers.

Aims 1 and 2 are merged. Aim 3 has not started: **nothing from this stretch is deployed.**

## Current state

Done and on `main` (`7bd1443b`, CI green on Linux, `origin/main` equals local):

| What | Merge commit |
|---|---|
| Sandbox for local agent CLIs on Linux, deploy-time isolation check, container image check | `f66973f1` |
| `deploy.sh` stop-signal fix (cleanup ran twice; a just-started step could be left running) | `5d225fce` |
| Hands-off goal runs, stage 1 | `d674159c` |
| Removal of stray planning reports, ignore rule for `.superpowers/` | `7bd1443b` |

Not done:

- **Production deploy.** The server still runs an October revision (my notes say `7071bfad`; not re-checked). Deploys now refuse to continue unless bubblewrap is installed on the host.
- **24-hour soak** of hands-off goal runs. Never run.
- **Four known defects**, reported, not fixed (see Next steps 2).
- **Codex on the server.** Never set up; also needs code (see Next steps 4).

Partially done — the "what is left" spec:

- `.specs/08_finish_remaining_work_spec.md` is **draft v1 and known to be wrong in places.** An independent review found 79 problems in it (12 blockers). Do not hand it to an implementer as it is.
- The per-area parts in `.specs/08_working/final/` are **newer than the draft**: the first review's findings are applied there (86 accepted, 1 rejected).
- A second review of those parts found 66 more problems (9 blockers). They are **not settled**. Findings: `.specs/08_working/check/aN-recheck.md`.
- Area a3's parts were being edited when the work was stopped (10:45–10:50 on 2026-12-12). Treat `final/a3-*.md` as possibly inconsistent with each other; `spec-v1.md` holds the last complete version of that area.
- The owner stopped this spec work because it kept growing. Do not restart the review loop without asking.

Working tree (none of this is mine to change): `.gitignore` has a staged line adding `.specs/`; `.specs/01`–`07` are deleted in the working tree but still tracked; `spec.md` and `progress.md` are untracked files of the owner.

Branches: `main`, plus `ci/isolation-probe` (dead; its PR was closed unmerged; safe to delete once the owner says so). No worktrees. No open PRs.

## Key decisions (do not undo by accident)

- **Isolation fails closed.** On Linux a local agent runs only through `Cympho.Adapters.LocalSandbox`, and only in the issue's own checkout (`Cympho.Workspace.workspace_path/1`). A missing launcher, an agent `cwd`, or a workspace from the issue or project means the run is refused, never run unsandboxed. Never loosen this to make something pass.
- **`test/cympho/security_1_proc_environ_test.exs` is the proof of the security fix.** Never weaken, skip, tag off or rewrite it.
- **The deploy checks isolation in the new release before migrations** (`deploy.sh`, step "Checking local agent isolation in the new release"). A failed check rolls back. Keep it before migrations.
- **`cleanup_local` in `deploy.sh` returns at once outside the main script** (`BASH_SUBSHELL` / `BASHPID` guard), and `handle_deploy_signal` holds a signal while `DEPLOY_ACTIVE_OP_STARTING=1`. This works around a bash bug (fixed upstream in bash 5.3 patch 12; CI runs 5.3.9 without it). Removing either brings back a real double-restore.
- **Redesign round 2 is dropped** (Advanced views and root overlays in the new look). Owner's decision, 2026-12-11. Do not restore or re-propose it. Its branches and all other pre-December branches were deleted on purpose.
- **`.superpowers/` was deleted for good** on the owner's word. Old notes that point into it are history only.
- **Server changes need the owner's separate approval, one step at a time** (inventory, install, deploy). This includes changing the service unit to `Restart=always`, which is why that change is a runbook item and not a coding task.
- **Hands-off run in a project with a live workspace (Linux):** chosen fix is to refuse "Start run" up front with a message naming the workspace. Rejected: passing `cwd` for goal tasks, or an eleventh stop reason.
- **Codex through a gateway:** a key and its base URL are resolved as a pair. An agent's own key never goes to the server's gateway; the server key never goes to a URL an agent or company chose. Plain "first one found wins" precedence was rejected because it leaks keys.
- **Scope rule for the spec:** a weakness that already exists on `main`, and that the planned tasks neither cause nor worsen, goes on the open-decisions list. It does not become new tasks.
- **Working agreement:** each change goes to the owner uncommitted; commit and push only on their word. Exception given on 2026-12-11 and already used up: merge PRs 69 and 72 on green.

## Files

| Path | What it is |
|---|---|
| `AGENTS.md` | Project instructions, architecture, commands |
| `lib/cympho/adapters/local_sandbox.ex`, `lib/cympho/adapters/bubblewrap.ex` | The sandbox; `LocalSandbox.required?/0` is true on Linux |
| `lib/cympho/runtime.ex`, `lib/cympho/runtime_preflight.ex` | The checkout rule and its refusal messages |
| `lib/cympho/release.ex` | `check_local_cli_isolation!/0`, run by the deploy |
| `deploy.sh` | Deploy script. Local signal handling: `handle_deploy_signal`, `run_owned_op`, `cleanup_local`. Remote step wrapper: `operation_fence_command`. Remote script runners: `run_remote_script*` |
| `test/shell/*.sh`, `test/cymphoctl_script_test.exs` | Shell tests for the deploy scripts; the `.exs` file runs them inside `mix test` |
| `lib/cympho/goal_runs.ex`, `lib/cympho/goal_runs/goal_run.ex` | Hands-off goal runs |
| `lib/cympho/onboarding/readiness.ex` | The agent CLI "Signed in" check (has an open defect) |
| `lib/cympho/adapters/codex_adapter.ex` | Native Codex adapter |
| `docs/OPERATIONS.md` | Operations guide (sections 2.4 isolation check, 2.5 container image, 11.3 pre-start checks) |
| `.specs/08_finish_remaining_work_spec.md` | Spec draft v1 (stale, see above) |
| `.specs/08_working/final/aN-*.md` | Current per-area spec parts: a1 remote side of `deploy.sh`, a2 sign-in check, a3 goal runs and the checkout rule, a4 Codex gateway, a5 operations guide and owner runbook, a6 spending note and hardening notes |
| `.specs/08_working/check/` | `findings.json` (first review), `aN-rulings.md` (what was changed and why), `aN-recheck.md` (second review, unsettled) |
| `.specs/08_working/final/a5-ownersteps.md` | Owner runbook: inventory, bubblewrap install, deploy, canary, rollback, soak. Has three unsettled blockers (see Gotchas) |
| `.specs/08_working/reference/` | The two original plan texts for the server steps and the soak (line references in them are stale) |
| `.specs/08_working/join_v1.py`, `workflows/` | Script that joined the parts into the draft (needs adapting), and the review workflow scripts |
| `.specs/08_working/*.md` (top level) | First scouting notes per area; superseded by `final/` |

## How to run and test

```bash
mix setup                                   # deps, database, migrations, seeds
mix phx.server                              # dev server, port 4329
mix format --check-formatted
mix compile --warnings-as-errors
mix test test/path/to_test.exs              # one file
env -u OPENAI_API_KEY -u OPENAI_BASE_URL mix test   # whole suite, 8-15 min, run it alone
bash test/shell/deploy_lock_fencing_test.sh # one shell test (about 20 s)
```

- Tool versions are pinned in `.tool-versions` (Elixir 1.19.5 / OTP 28). If `mix` is not on `PATH`, prefix with `mise exec --`.
- Never run `mix ecto.reset` or `mix ecto.drop`: the dev database holds the owner's data.
- Shell tests need bash 4 or later first on `PATH`. macOS `/bin/bash` 3.2 fails one older case in `deploy_lock_fencing_test.sh` for an unrelated reason.
- Linux-only behaviour runs only in CI (`.github/workflows/ci.yml`, job "Format, compile & test", including the real-sandbox tests). To reproduce a Linux-only checkout-rule failure on a Mac, temporarily make `LocalSandbox.required?/0` return `true`, run the test, then restore it and confirm `git diff -- lib` is empty.
- Deploy (owner only, never from an agent without approval): `deploy.sh` reads `CYMPHO_DEPLOY_HOST`, `CYMPHO_DEPLOY_USER`, `CYMPHO_DEPLOY_PORT`, `CYMPHO_DB_PORT`. **Set all four explicitly**; the built-in default host is dead and the default database port is not the production one. It refuses a dirty checkout, so deploy from a clean worktree at the reviewed commit and run the whole suite there first.

## Gotchas

- **Deploys now need bubblewrap on the host.** Without it the release check prints `local isolation launcher: bubblewrap not found` and the deploy stops and rolls back.
- **"Unexpected restore order" in `deploy_lock_fencing_test.sh` was a real defect, not a flaky test.** It is fixed on `main`. A repeat after `5d225fce` is new information.
- **Some tests time out when the machine is busy** (orchestrator lifecycle, Codex adapter, one onboarding LiveView test). Rerun the file alone before believing a single failure. Never run heavy parallel test loops on this Mac; an earlier attempt drove the load average above 200.
- **The owner runbook draft has unsettled blockers** (`check/a5-recheck.md`): its recovery step could start a release that `deploy.sh` rejected as untrusted; its inventory could approve one database while the deploy migrates another (the migration reads only the main environment file); its server-key decision drops the gateway's port and path. Until fixed, treat each of those points as "stop and ask the owner".
- **The spec's Codex area grew the most and has the hardest open findings** (`check/a4-recheck.md`, `check/a2-recheck.md`): paths where a provider key could travel without its destination, including the sign-in check off Linux and unreadable stored secrets. Do not implement area a4 from the current parts without settling those.
- **Review loops do not converge on their own.** Two rounds produced 79 and then 66 findings, many about weaknesses that predate this work. Apply the scope rule above and stop.
- **Background agents sometimes die with an API 400** (`Unexpected value(s) ... anthropic-beta`). Retry; it is not caused by the prompt.
- **The shell here is zsh:** an unquoted `$VAR` holding several words is one argument, and an unquoted `?` or `*` is a glob. `grep` is a wrapper that searches files in parallel, so multi-file output order changes between runs; pipe through `LC_ALL=C sort`.
- **A hands-off run in a project that has a live workspace cannot progress on Linux:** every task is refused, the planner retries about every 15 minutes, and the run ends after 180 minutes as "no progress". Archive the workspace first (only `DELETE /api/workspaces/:id` does that; there is no button).

## Next steps (in priority order)

1. **Deploy what is on `main`.** The security fix is the reason to hurry. Order: read-only server inventory → install bubblewrap and run the namespace pre-check → deploy → short canary. Each step on the owner's word. Use `.specs/08_working/final/a5-ownersteps.md` as the draft and apply the three holds from Gotchas. None of the coding work below blocks this.
2. **Fix the small defects, one small PR each**, working straight from the matching parts in `.specs/08_working/final/` and reading the matching `check/aN-recheck.md` as review notes:
   - a2: the "Signed in" check passes when the CLI exits 0 and prints nothing (`lib/cympho/onboarding/readiness.ex`).
   - a3: refuse "Start run" when the run's tasks would inherit a project workspace on Linux (`lib/cympho/goal_runs.ex`).
   - a1: the remote step wrapper in `deploy.sh` has the same two stop-signal faults as the local side had, and the `run_remote_script*` runners send a script file without checking it was fully written.
3. **Run the 24-hour soak** locally (macOS, fake CLI; procedure in `a5-ownersteps.md` and `reference/`). The fake CLI must never be committed. It has never been run end to end, so do its preflight first.
4. **Codex on the server** (area a4): code for a server-level gateway and key, then the owner steps. Largest item; settle its open findings first.
5. **Operations guide additions** (a5 tasks: bubblewrap install and pre-check in section 2.4, an upgrade note on what Linux local agents now refuse) and the one-sentence spending note (a6).
6. **Housekeeping on the owner's word:** delete `ci/isolation-probe` (local and remote, tip `a4b1f481`), decide what to do with the staged `.gitignore` line and the deleted `.specs/01`–`07`.
7. **Only if the owner still wants one finished spec document:** settle `check/aN-recheck.md` per area under the scope rule, renumber tasks (letter-suffixed ones exist: 12a, 18a, 21a, 21b, 27a, 28a; tasks 32–34 were removed; the spending note is Requirement 14), rejoin with an adapted `join_v1.py`, add the final "run the whole suite" task.

## Open questions (owner)

- When may the server steps run, and in which window? Is sharing the network between sandboxed agents and the host acceptable (the sandbox does not isolate the network)?
- May Claude Code run in hands-off runs at all? A Claude turn killed before it reports its cost adds nothing to the run's spending limit. Options are written out in `.specs/08_working/final/a6-cannot.md`.
- The second hardening round (ownership fences, pause preservation, launch gates, supported-config gate) has no surviving written definition. The code already covers most of it (`a6-cannot.md` lists what). Is a fresh hardening review wanted?
- A company pause clears the assignee of tasks in progress, and tests pin that. Keep it?
- Should `/workspaces/:id` get an Archive button, and should a run that hits a workspace mid-run end with its own named reason?
- If the server environment already holds an OpenAI key: after the Codex gateway change it would pay for every company's Codex agents. Decide before that release first starts.
- Change the service unit to `Restart=always`? Raise the production stall timeout (only if a live check records a five-minute stall)?
- Is one finished spec document still wanted, or is working from the per-area parts enough?

## Leftovers checklist (second sweep, 2026-12-12)

Everything known to be undone, including items older than this stretch. "Checked" means read in the code at `7bd1443b`; "from notes" means it comes from earlier session notes and was not re-verified.

### A. Server items for hands-off goal runs — none is on `main` (checked)

These three were planned as owner-approved server changes for goal runs and are easy to miss because the code merged without them:

- [ ] **Task workspaces live under `/tmp`.** `lib/cympho/workspace.ex:11` defaults `:workspace_root` to `/tmp/cympho/workspaces`, the service unit sets `PrivateTmp=true` (`deploy/cympho.service:40`), and `lib/cympho/retention.ex` has no workspace sweep. Every service restart (and every deploy) discards all task checkouts. The earlier plan for a persistent root with a seven-day sweep predates the sandbox work and must be redone: the new root has to be added to the unit's `ReadWritePaths` **and** mirrored in the deploy's isolation check and its shell test.
- [ ] **Stall timeout is 5 minutes in production.** `lib/cympho/agent_runner.ex:20` defaults to `300_000` ms and no config file overrides it. A real CLI turn that prints nothing for five minutes is killed. Planned value: 59 minutes in `config/prod.exs`, but only after a live check records an actual stall.
- [ ] **`Restart=on-failure`** in `deploy/cympho.service:33`, `install.sh:1722`, `deploy_example.sh:201`. A clean exit of the app leaves the service down. Planned: `Restart=always` (owner approval; takes effect at the next deploy).

### B. Never verified on a real system

- [ ] The sandbox has only ever run in CI (88 tests on Ubuntu). It has **not** run on the production host: kernel, AppArmor policy and bubblewrap version there are unknown until the inventory and pre-check.
- [ ] The Linux acceptance fixture in `test/shell/deploy_lock_fencing_test.sh` (`CYMPHO_RUN_LINUX_FIXTURE=1`, needs an approved host) was never run after the stop-signal fix.
- [ ] Hands-off goal runs have never run against a real model end to end, and never on Linux under the sandbox. The planned soak is macOS with a fake CLI, so it does not cover the sandbox either.
- [ ] Whether the installed Claude CLI resumes a conversation after a service restart (fresh private home per run) is unknown.
- [ ] Before the new release first starts on the server: privately check what earlier unsandboxed runs could have written in the service home (provider file, Git config, SSH directory) and the upload directory for links. `docs/OPERATIONS.md` section 11.3 describes it.

### C. Deliberately left out of the security fix (know these before calling it "done")

- No network isolation: sandboxed agents share the host network and can reach loopback services.
- Claude Code, Cursor and Codex still receive the shared provider credentials passed to them; there is no credential proxy for Claude.
- Host-side Git still reads repository metadata an agent can edit (the three inspections have a deadline; clone and fetch have none).
- No separate OS user for agents; no per-company workspace roots; `/etc/cympho.env` mode unchanged.

### D. Smaller code items

- [ ] `CODEX_API_KEY` is offered in the UI text (`lib/cympho_web/live/issue_live/components/sidebar.ex:1710`, hire and secrets pages) but nothing reads it at run time (checked: no other reference in `lib/`). Either read it or stop offering it.
- [ ] `ProcessAdapter.run_health_check_command/2` reports a generic process runtime healthy for any exit code. Works as its comment says; decide whether that is wanted.
- [ ] No Archive control for a project workspace in the UI, although two messages tell the owner to "Archive that workspace".
- [ ] `project_workspaces` rows are selected by `project_id` only; a legacy row whose company differs from its project's company would be shown to the wrong company by any new code that names the workspace (found while reviewing area a3).
- [ ] `lib/cympho/skills/hot_reloader.ex:299` has the only `TODO` in `lib/` (plugin log entry).
- [ ] `test/js/*.mjs` tests exist but CI does not run them (checked: no node step in `.github/workflows/ci.yml`).
- [ ] Credo runs in CI as non-blocking; Dialyzer does not run in CI. The CI comment at line 148 still says `CLAUDE.md`; the project file is `AGENTS.md`.
- [ ] Mail delivery: Swoosh is configured with a client, but no production mail adapter is set in `config/runtime.exs` or `config/prod.exs` (checked by grep). Email notifications outside tests are unverified.
- [ ] `AGENTS.md` barely mentions the sandbox or goal runs (2 matching lines). A fresh agent will not learn the Linux checkout rule from it. Worth a short section.
- [ ] `docs/superpowers/plans/2026-09-03-…`, `plans/2026-09-23-…` and `reports/2026-09-23-…` point at `.superpowers/` paths that no longer exist.

### E. Flaky tests (from notes, causes found but not fixed)

A lone failure in one of these is usually not your change. Rerun the file alone; rerun the whole suite alone before a merge.

- `Cympho.UsersTest` setup (seen at least five times).
- Tests that write and run a temp script: PortKiller, AgentRunner, Cursor adapter.
- `test/cympho/orchestrator/dispatcher_test.exs` cases that leave the Dispatcher busy.
- `CymphoWeb.OnboardingLiveTest` "no check runs on mount; Check runs it once and unlocks Continue".
- `CymphoWeb.McpControllerTest` and `Cympho.Mcp.ServerMutationThrottleTest` flood cases.
- `test/cympho/orchestrator_adapter_lifecycle_test.exs` and `test/cympho/adapters/codex_adapter_test.exs` time out when the machine is busy.

### F. Product and design decisions never taken (from notes; the reports that listed them were deleted)

- Redesign leftovers that stay as they are because round 2 was dropped: the Advanced views of Home, Spending, Board, Task, Inbox, Team and Agent keep the old look; the quick-create, command palette and shortcuts overlays keep the old look; dialogs have no focus trap; **Spending in Advanced mode overflows about 210 px sideways on a phone** (a real bug, not a style choice).
- October rounds: phone sign-out placement; whether votes show while a ballot is open; toast placement; wording when you pause yourself; an RBAC exemption for Settings › Company; "for you" rows in the closed rail; small nits (Team labels wrapping at 1024 px, a typo "need" on Board votes, "Approval history 0").
- Goal runs: whether "still open" counts blocked tasks; wording between the two dates on the Result line; the Goal page pill's company filter and what non-managers see; Home's run line at 390 px; the Advanced "Goals overview" card was never checked; Telegram notifications for runs were left undecided.

### G. Housekeeping

- [ ] Deleted branches can be recovered by commit hash only until git prunes them (about 2026-12-25). The one that held real unmerged work is redesign round 2: `0d382e53e00811bfe0a14f25eebe268988c20d2c`. It is dropped by decision; this is only a deadline for changing that decision.
- [ ] Local test databases created by earlier worktrees may still exist (`cympho_test_isolation`, `cympho_test_goalruns`, `cympho_test_sigfix`; not verified, `psql` is not on `PATH` here). Dropping them is the owner's call.
- [ ] About 46 scratch folders from this work sit in `/tmp` (`a1-…`, `cympho-…`, `lockrace`, `bashsrc`, …). Safe to delete; everything worth keeping is in `.specs/08_working/`.
- [ ] `spec08-working-material.tgz` in this project's folder under `~/.claude/projects/` is an older copy of `.specs/08_working/`; delete it or refresh it.
- [ ] The production gateway's default model is an expensive one (from notes); set the model per agent or change the default before real unattended runs.
