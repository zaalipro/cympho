# Live per-agent memory on `/monitor` — design

Date: 2026-12-18. Status: proposed, not implemented. Produced by a design workflow (muse-ember-1.1 readers; Opus 5.5 and gpt-6.3-astra designs and cross-critiques; Opus 5.5 merge; muse-ember-1.1 claim check). Checked claims: 29 confirmed, 10 corrected below, 4 unverifiable from the repo.

User requirement: in Simple mode the main view is each agent's live memory; server RAM, load and disk sit in a side area.

Paths are relative to the repo root.

## A. How can we achieve this?

Cympho already measures memory per agent. For each running local agent it adds up the memory of the process its worker launched plus everything under it (`lib/cympho/monitor/probe.ex:37-68`). Three things stop you seeing it as a live view:
- **Simple mode hides it.** The agent views only show in Advanced.
- **It is not live.** Readings are taken every 10 s, and only the latest one per minute is kept.
- **Production runs no agents.** The release is web-only, so no agent process exists there to measure.

The plan:
- The main column in both modes becomes a live list of every agent. It updates every 2 s and shows each agent's own memory, a 2-minute sparkline, and a plain state: Running, Starting, No process, No reading, Runs elsewhere, Inside Cympho, or Off.
- Server RAM, load and disk move to a narrow side panel that drops below the list on small screens.
- A single sampler measures agents every 2 s by reading `/proc` from each agent's known launch process (about 1 ms per pass). Host readings stay at 10 s.
- The sampler tells open pages when a new reading lands. A page then reads memory only; it does not query the database for it.
- Real numbers on `cympho.llmotions.com` also need an execution-enabled release on `hostkey`. That is a host change and needs your go-ahead (G1).

## B. What exists today and the precise gap

**What exists:**
- Probe: own memory per agent, summed over the agent's workers. Not-yet-launched or ambiguous workers read `nil`, never 0 (`probe.ex:37-68,128-145`).
- Sampler: one sample every 10 s; keeps the latest per minute (60) and per hour (24) in node-local ETS (`sampler.ex:18-21,53,130-137`).
- Read model: rolls hired agents up into their creator (`monitor.ex:177-199`).
- Page: polls every 10 s (`monitor_live.ex:20,150-153,388`).

**Gaps:**
1. **Simple shows no agents.** The tabs and both panels carry `ui-advanced-only` (`monitor_live.html.heex:53,84,90`), which CSS hides in Simple (`assets/css/app.css:410-414`). The agent panel also only renders when `@tab == :agents` (`heex:84`). Going Advanced → Storage → Simple would leave it blank even without the class.
2. **Not live.** A 10 s probe, then the page re-reads the same per-minute bucket.
3. **One starting or finishing job blanks the whole agent.** A worker still launching has no root (`probe.ex:128-130`). A worker whose port just closed fails the re-check (`:63`). Either one makes the agent's total `nil` (`:143-145`). Agents run 3 jobs at once by default (`agents/agent.ex:51`); the harness slider allows 1–10 (`agents/harness_setup.ex:701`) and the API only requires >0 (`agent.ex:152,210`).
4. **An idle agent reads "Unavailable".** It cannot be told apart from a failed reading (`readings.ex:552-556`).
5. **The creator tree hides your team.** A hire approval stores the requester as `created_by_agent_id` (`agents.ex:750`). So the CEO row can absorb CTO, PM and the engineers, and children only show when expanded (`readings.ex:422-426`).
6. **`ps` is never checked by deploy.** The provisioning check does not look for it (`deploy.sh:1887-1891`). If it is missing, every agent silently reads `nil` (`probe.ex:164-169,89`).
7. **Wrong "execution off" source.** It comes from `Dispatcher.enabled?` (`monitor.ex:44`). It ignores web-only mode and a missing bubblewrap; `Chat.runs_enabled?` (`lib/cympho/chat.ex:30-33`) and `LocalSandbox.missing_prerequisite/0` (`lib/cympho/adapters/local_sandbox.ex:49-56`) cover those.
8. **Chat records the configured adapter, not the one running.** The tag uses `agent.adapter` (`lib/cympho/chat/turn.ex:312`), so a fallback harness is mislabelled.

**Production blocker:**
- A web-only build sets `orchestrator enabled: false` (`config/prod.exs:26-36`).
- `Bubblewrap.binary/0` then returns nil, so every local launch is refused (`lib/cympho/adapters/bubblewrap.ex:9-11`).
- The deploy expects exactly "local agents: disabled" (`deploy.sh:2607-2608,2617-2621`; string from `lib/cympho/release.ex:73`).
- So production has nothing to measure. No app-only change fixes this.
- I did not look at `hostkey` itself. The web-only status comes from the project memory note and fits your screenshot.

## C. What each row shows, and honesty rules

| Runtime / state | Row shows |
|---|---|
| Local CLI (`claude_code`, `codex`, `cursor`, `process`) with its process launched | Memory of the launched process and everything under it, summed over the agent's running jobs |
| Worker registered, launch not yet confirmed | "Starting…" (added to a running value as "+1 starting") |
| Port already closed, worker not yet unregistered | Skipped; does not blank the agent |
| Ambiguous port, or `/proc` read failed | "No reading" (nil) |
| Local agent, no worker | "No process" (not "Idle", which would contradict the team rail's "Working" during preparation) |
| Gateway adapter (`http`, `openai_chat`, `openclaw`, `agrenting`, `mock`; unregistered custom adapters default to local, `adapter.ex:53,68,78`) | "Runs elsewhere" |
| Native agent | "Inside Cympho" (not measured; G3) |
| Gateway agent running on a local fallback | Measured; caption "Codex · fallback" |
| Runs off, or bubblewrap missing | "Off", with a panel explaining why |

- **Simple shows each agent's own value.** No roll-up into the creator; the creator appears as a "hired by CEO" caption. The Advanced history ledger keeps the tree and its roll-up.
- **Metric: resident memory (RSS).**
  - It includes the sandbox wrapper. Measured here: bash 3.9 MiB, two bwrap processes 2.1 + 1.8 MiB, output relay 2.1 MiB, about 10 MiB in total. The critique measured 13–18 MiB with a perl or python relay.
  - Shared libraries are counted in every process.
  - PSS and per-run cgroups are rejected for now: PSS has unverified read permissions inside the sandbox, and cgroups need host changes.
- **Honesty rules:**
  - 0 is shown only when 0 was measured; nil is always words, never a number.
  - Live readings older than 10 s switch the header from "Live" to "Last reading HH:MM:SS".
  - The 90 s host stale rule is unchanged.
  - Simple footer: "Memory of each agent's processes, including the sandbox (about 10–18 MiB per job). Shared libraries count in every agent, so rows can add up to more than the server uses. Jobs shorter than 2 s may not appear."
- **Detached child processes are not lost on Linux.** Every Linux launch runs inside the sandbox with its own process namespace. I checked locally: a detached `sleep` was re-parented to the inner bwrap and still found from the launch root. Only the unsandboxed non-Linux paths can lose such children (`lib/cympho/agent_runner.ex:482`, `lib/cympho/adapters/process_adapter.ex:71`); Cursor and Codex have no unsandboxed path.

## D. Measurement and live delivery

**Probe:**
- On Linux, walk `/proc/<pid>/task/*/children` down from each launch root, stopping at any other agent's root, and sum `VmRSS` from `/proc/<pid>/status`.
  - Measured on this machine: 8 processes in 0.77 ms, read from the host straight into the sandbox.
  - `PortKiller` already relies on the same children file on Linux (`lib/cympho/port_killer.ex:5-8,432-462`).
- Off Linux, keep the existing `ps` path (`probe.ex:73-99,164-169`).
- Result: production no longer depends on `ps` (procps), and the deploy-check debate goes away.
- Add load: the first field of `/proc/loadavg` plus `:erlang.system_info(:logical_processors_available)`, falling back to `System.schedulers_online()` (`:online_processors` is not a valid item and raises on OTP 28); nil off Linux.
  - Cost: one small file read every 10 s.
  - Not CPU %. CPU % would need `/proc/stat` differences kept between samples; rejected.

**Sampler — one self-scheduled timer, so ticks never stack or go stale:**
- A tick every 2 s, scheduled with `Process.send_after` after the previous one finishes.
- If 10 s have passed since the last full sample, take a full sample (host + agents, as today). Otherwise take an agents-only sample.
- Every agents reading also goes into a 60-slot list covering 2 minutes, stored under its own ETS key `:live`.
- The per-minute and per-hour history and `current` still come only from full samples. So host timestamps, the stale flag and the cleanup freshness check (`monitor_live.ex:259-268`) keep their meaning.
- After each store: `Phoenix.PubSub.local_broadcast(Cympho.PubSub, "monitor:live", {:monitor_live, at})`. The message carries only a timestamp, so no company data goes on the bus.
- The Sampler only exists when operators are configured and never in the test env (`lib/cympho/application.ex:155-161`); when it exists, it runs whether or not anyone watches. With no agents running, a tick is one `active_sessions` call plus an ETS write. With agents running, add about 1 ms of `/proc` reads. That means no viewer list, and the 2-minute history is already full when a page opens.
- Nothing calls into the Sampler synchronously, so its existing 5 s wait for a probe (`sampler.ex:79`) cannot block a page.

**Page:**
- Subscribes when connected.
- On `{:monitor_live, _}` it rebuilds `@live` from the agent list it already holds plus `Sampler.live/2` from ETS. No database query for the data.
- The existing access re-check still runs on every message (`lib/cympho_web/monitor_access.ex:39,58-67`): two indexed lookups per 2 s per open operator tab. Kept, because the docs promise access is checked on every update (`docs/OBSERVABILITY.md:155`).
- The existing 10 s `:refresh` reloads the agent list, host readings and review expiry.
- Only `@live` changes on a live tick, so only the live list goes over the wire. The server still re-evaluates the template, including the Advanced ledger; if that shows up in profiling, move the live list into a LiveComponent.
- No `aria-live` on the numbers.

**Not subscribing to run events.** `:run_started` fires before the worker exists (`lib/cympho/orchestrator.ex:1482` vs `:1524`). The 2 s tick plus the Starting state covers start and stop.

**Cadence summary:**
| What | Rate |
|---|---|
| Agents | 2 s |
| Host (RAM, disk, load) | 10 s |
| Live list window | 60 slots × 2 s |
| History | unchanged (60 × 1 min, 24 × 1 h) |
| Live "Last reading" after | 10 s |
| Host stale after | 90 s |
| Run start or exit visible within | about 2–4 s |

**Peak:** Advanced keeps "highest sample shown". A per-run peak is deferred; it would need `run_id` added to the agent tag (`lib/cympho/adapter_sessions.ex:617-636`).

## E. UI

**Desktop (≥1181 px):**
- Full width at the top: only the "Readings delayed" notice. The disk ≥80% Next step moves into the side panel with the disk metric, so no server callout sits in the main column.
- Below them, `.mon-layout`, a grid of `minmax(0,1fr) minmax(300px,340px)` with a 16 px gap.

**Main column, both modes — live list card:**
- Header: "Agent memory", a "Live" dot, and "Updated 12:04:31".
- Summary: "2 running here · 1.1 GiB". When nothing runs: "No agent is running here now. Memory appears while an agent works."
- One flat row per agent:
  - Avatar tile (reuses `.mon-av`).
  - Name, with a caption line: harness · "hired by CEO" · "+1 starting".
  - 2-minute sparkline (60 slots × 2 s), all rows on one shared scale from `agent_axis/1` (`readings.ex:1055-1064`). Drawn only if the window has a value.
  - The value or state word, right-aligned in mono.
- Order: running, starting and no-reading agents first, then no process, then elsewhere and native. Alphabetical inside each group, so rows do not jump every 2 s.
- No disclosure buttons and no detail.
- When runs are off: a panel at the top of the card, "Agent execution is off on this server — this release runs the web app only." All rows read "Off". This is what production shows today.
- When bubblewrap is missing: "Local agents can't start: bubblewrap is not installed." Local rows read "Off"; gateway rows are unaffected.
- Footer: the caveat from C.

**Advanced** additionally shows, below the card, the existing tabs: Agent RAM history ledger (tree, hour/day history, peak, detail, breakdown fold) and Storage & sessions. Both are unchanged.

**Side panel** (`<aside class="mon-side" aria-label="This server">`, sticky at top 76 px like r3's `.aside`, with `max-height: calc(100dvh - 92px); overflow: auto` so open history cannot overflow):
1. The server line: state badge, time, and in Simple only the History toggle.
2. RAM, using the existing compact `strip_metric` (`readings.ex:220-242`).
3. Load: "Load 0.4 · 4 cores · 1-min average", with a compact ruler at load ÷ cores (clamped). "Load: no reading" off Linux.
4. Disk, using the compact metric. In Simple, the Rescan and Review cleanup pills move here from the old disk band (`:134-160`), keeping `#monitor-rescan`, `#monitor-review-cache` and the focus target id `mon-band-disk`.
5. Simple history, when toggled, opens inside the side panel using the narrow (phone) layout.

The big Simple bands (`band/1`, `device/1`, `@chips/@pins`) are removed; nothing else uses them.

**Responsive:**
- ≤1180 px: one column. The main column comes first in the page, so the side panel falls below the list.
- ≤640 px: rows become `minmax(0,1fr) 64px 84px`; the sparkline stays. The side panel uses the existing phone strip rules.

## F. Ordered steps

**1. Probe** — `lib/cympho/monitor/probe.ex`
- `port_root` (`:132-141`) returns `{:ok, {port, os_pid}} | :none | :ambiguous`.
- `measure` (`:37-68`) sorts each worker into starting (`start_pending?` true), ended (`:none` before or after the snapshot: skipped), ambiguous (nil), or measured. It sums only measured workers and also returns a `starting` count per agent.
- `:57` goes through a new `tree_rss/1` using `/proc` on Linux, and the existing `ps` + `attribute` path otherwise.
- `sample/0` (`:21-34`) gains `load` and `starting`. A new `agents_sample/0` returns `%{at, agents, active, runtimes, starting}` with no host reads.
- Update the moduledoc (`:2-13`).
- Tests in `test/cympho/monitor/probe_test.exs`:
  - Update the sample-key contract (`:254-265`).
  - With real Ports (the `start_worker` helper at `:277-347`): a starting worker next to a running one does not blank it; a closed port is skipped; on Linux the `/proc` total matches `ps` for the same tree; loadavg parsing.

**2. Sampler** — `lib/cympho/monitor/sampler.ex`
- Add `@live_every 2_000`, `@live_slots 60` and the topic (`:18-21`).
- `init` (`:49-64`): remove `:timer.send_interval` (`:53`). State gains `live_every`, `live_probe`, `last_full` (monotonic) and `recent`.
- `handle_info(:tick)` (`:70`): choose a full or agents-only sample, then `push_recent` (cap 60, drop anything beyond 2 minutes or ahead of the clock), `:ets.insert(table, {:live, recent})`, broadcast, and schedule the next tick.
- `normalize` (`:114-124`), `gap` (`:167-177`) and `scope` (`:179-194`) carry `load` and `starting`.
- Add `live/2` (empty when the Sampler is absent) and `subscribe/0`. `@empty` and `read/3` are unchanged.
- Tests in `test/cympho/monitor/sampler_test.exs`:
  - Add a `live_probe` option (today only `probe:` exists, `sampler.ex:57`); existing tests (`sampler_test.exs:225,253`) gain a stub `live_probe` so they stay deterministic.
  - New, with `live_every: 50`: cap and order of the list, company scoping, the broadcast arrives, the full sample still follows `every:`, and a slow probe causes no burst of ticks.

**3. Read model** — `lib/cympho/monitor.ex`
- `read/2` (`:39-47`): `enabled?` from `Chat.runs_enabled?()`, plus `local_ready?` from `LocalSandbox.missing_prerequisite() == nil`, plus `roster` (the agent maps from `:117-122` with `remote?`).
- Add a pure `live(roster, live, now)` that builds flat rows: `id, name, adapter, runtime, hired_by, status, ram (own), starting, points`, sorted as in E, plus `at` and `stale?` (older than 10 s).
- Tests in `test/cympho/monitor_test.exs`: every status; own value excludes hires; fallback; starting next to running; stale; empty; order stays put when byte values change.

**4. LiveView** — `lib/cympho_web/live/monitor_live.ex`
- Connected mount (`:57-62`): `Sampler.subscribe()`.
- `read_data` (`:293-296`) also assigns `:live`.
- New `handle_info({:monitor_live, _})` placed above the catch-all (`:155-156`), rebuilding `:live` from `data.roster` with no database query.

**5. UI**
- `lib/cympho_web/live/monitor_live/readings.ex`:
  - New `alerts/1`, taken from `:91-130`.
  - `overview/1` (`:53-180`) becomes the side panel: server line, two `strip_metric`s with no mode gate, a load line, the Simple disk review pills, and history.
  - Delete `band/1` (`:182-218`), `device/1` (`:809-849`) and `@chips/@pins` (`:36-41`).
  - New `live/1` and `live_row/1`, reusing `.mon-who`, `.mon-av`, `harness/1` (`:586-602`) and `plot … mini`.
  - `place/3` (`:999-1024`) gains `:live` → `{60, 2}`.
  - Update the moduledoc (`:2-12`).
- `lib/cympho_web/live/monitor_live.html.heex` (`:44-100`): alerts, then `.mon-layout` containing `.mon-main` (live list, then tabs and panels which keep `ui-advanced-only`) and `aside.mon-side` (overview). `Files.dialog` stays where it is.
- `assets/css/r3-pages/monitor.css`:
  - `.mon-layout`, `.mon-main`, `.mon-side` (sticky).
  - `.mon-lrow` grid `minmax(0,1.4fr) minmax(80px,2fr) minmax(96px,auto)`.
  - Under `@media (min-width:1181px)`, `.mon-side`-scoped copies of the strip and history narrow rules (`:195-207`).
  - Collapse inside the existing ≤1180 block (`:154`); phone row rules at `:212`.
  - Remove the `.mon-band*` and `.mon-device` rules (`:21,34-45,155-159,176,180-194`).
  - Every selector keeps the `.cy-r3 [data-page="monitor"]` prefix and uses tokens only.
- Tests:
  - `test/cympho_web/components/monitor_readings_test.exs`: move the Next step and stale assertions to `alerts`; turn band assertions into strip assertions; add `live` tests (state words, never "0 B", the off panel, the bubblewrap panel). The `agents/1` off test (`:563-569`) stays.
  - `test/cympho_web/live/monitor_live_test.exs` (`:339-360`): `.mon-main .mon-live`, `aside.mon-side #monitor-server`, and the Advanced→Storage→Simple path still shows the list.
  - Also run `test/cympho_web/live/monitor_access_test.exs`, `test/cympho_web/live/native_settings_monitor_live_test.exs`, `test/cympho_web/r3_css_contract_test.exs` and `mix compile --warnings-as-errors`.

**6. Chat tag** — `lib/cympho/chat/turn.ex:312`
- Change `owner` to `{agent.company_id, agent.id, runtime.module}`. AdapterSessions maps the module to its adapter key (`adapter_sessions.ex:631-640`), so the harness label shows what actually runs.
- Add a test asserting the worker's `monitor_tag` uses the resolved adapter.

**7. Docs** — `docs/OBSERVABILITY.md`
- §6 (`:141`), host requirements (`:155-157`: Linux reads `/proc`; `ps` only off Linux; `/proc/loadavg`), §6.3 (`:168-172`: the states and the Off and bubblewrap panels), §6.4 (`:174-178`: 2 s agents, 2-minute live window, 10 s host).
- Verify with `mix test test/cympho/documentation_surface_test.exs`.

**Browser smoke test with Ego Lite**, after steps 4–5:
- Run `CYMPHO_MONITOR_OPERATOR_IDS=<dev user> mix phx.server` (port 4329; `mix` comes from the mise shims, and without operator ids the Sampler never starts). Ego Lite is not on PATH here; locate it first.
- At 1440×900 and 390×844, in Simple and in Advanced: the list is in the main column, the server panel is on the side (or below it on the phone), and there is no horizontal scroll.
- Run a real Process agent: `/usr/bin/python3 -c "import time; b=b'x'*(300<<20); time.sleep(90)"` (bwrap is at `/bin/bwrap` here). Expect "Starting…", then "Running ≈310 MiB" with the sparkline filling within about 4 s, then "No process" about 2–4 s after it exits.
- Take screenshots at both widths.

## G. Open decisions (max 3)

1. **Enable agent runs on `hostkey`?** It needs bubblewrap installed on the host and a deploy without `--web-only`, which runs the existing preflight at `deploy.sh:1846-1872`. The agents' CLIs and their credentials must also work there. This is a host change.
   - Recommendation: yes, if you want real numbers on the public app. Otherwise ship the UI and production will honestly show "Agent execution is off".
2. **Load average or CPU %?**
   - Recommendation: 1-minute load ÷ cores. One file read per 10 s, no extra state.
   - CPU % needs `/proc/stat` differences kept between samples; add it later only if load reads as unclear.
3. **Show Native agents' in-Cympho memory?** It would sum `:erlang.process_info(pid, :memory)` over the worker and its sagents tree. It is the only per-agent number possible in production without a deploy change, but it cannot be compared with CLI memory.
   - Recommendation: not in v1.

## H. Decision log

| Topic | Opus 5.5 design | gpt-6.3-astra design / critiques | Chosen | Why |
|---|---|---|---|---|
| Who samples | One Sampler | One Sampler | One Sampler | `Probe.command` allows one helper at a time; a second caller gets `:busy` and blanks every agent (`probe.ex:171-191,57,89`) |
| When the 2 s tick runs | Only while a page watches (viewer list) | Viewer list + AdapterSessions hooks | Always, agents-only | About 1 ms per pass, 2-minute history already full on open, no viewer list; a hook in AdapterSessions could crash launches when the Sampler is absent |
| How agents are read at 2 s | Full `ps -A` | Profile first | `/proc` walk on Linux, `ps` elsewhere | 0.77 ms measured vs ~50 ms; removes the procps dependency, which also settles the "deploy warning vs fail the check" debate |
| Content of the fast sample | Full (host too) | Agents only | Agents only | Host timestamp and cleanup freshness stay tied to the 10 s sample |
| Timer | Aligned `send_after` + cancel | Single in-flight probe | One timer, rescheduled after each tick | No stacked or stale ticks (astra critique #9), no synchronous calls into the Sampler (opus critique #5) |
| Delivery to the page | PubSub, then full `Monitor.read` | Per-company messages | Timestamp-only PubSub + ETS read from the cached agent list | No database query for the data and no lag behind the sample (astra critique #3); the topic survives a Sampler restart |
| Access re-check | Kept | Bounded interval | Kept on every message | Documented guarantee; costs 2 indexed lookups per 2 s per tab |
| Starting / ending jobs | Not handled | Hooks + Starting state | Per-worker states inside Probe | Fixes blanking without touching the launch path (opus critique #2) |
| Run-event subscription | No | Yes, as a trigger | No | `:run_started` fires before the worker exists |
| List shape | Tree, one parent expanded | Indented tree + group totals | Flat, own values, "hired by" caption | Hires set `created_by_agent_id` (`agents.ex:750`), so the CEO would swallow the team |
| Sort order | By memory | By memory | Running first, then by name | Rows do not jump every 2 s |
| One list or two | Separate Simple list | Separate component | One live list in both modes; Advanced keeps its history ledger | Meets "not only in Advanced"; avoids the blank-on-Storage-tab problem; only `@live` re-renders |
| Side panel content | Bands + copied phone CSS | Compact rail | Compact strip in both modes; bands and device removed | Reuses an existing component; less CSS (reversible if you want the device artwork back) |
| Load display | "on N CPUs" | Raw value | ÷ cores + ruler, labelled "not CPU %" | 1.53 on this 64-core machine is idle |
| "Off" source | `enabled?` | Dispatcher | `Chat.runs_enabled?` + sandbox check | Also covers web-only and a missing bubblewrap (opus critique #12) |
| Deploy changes | `ps` warning | Mandatory checks | None | `/proc` reader removes the need; production enablement is G1 |
| Detached children | Listed as a limitation | Limitation | Narrowed to non-Linux | Verified: the sandbox keeps them under the launch root |
| Sandbox overhead | Not mentioned | Not mentioned | Included and disclosed | Tree shape differs per adapter; measured about 10–18 MiB |
| Per-run peak, PSS, cgroups | Deferred | Deferred | Deferred | Needs a host change or `run_id` in the tag |

The root `Dockerfile` without procps (no longer needed on Linux) and the operator id missing from the provisioning template (`deploy.sh:2188-2201`, set by hand on `hostkey`) are noted but not changed, since neither blocks this feature.

## I. Notes from the claim check

- Unverified from the repo: whether `hostkey` runs web-only today (this comes from project notes), the 0.77 ms `/proc` walk time, and the 10–18 MiB sandbox overhead. Re-measure the walk time in BEAM during step 1.
- Chat turns never emit `:run_started` (`Chat.invoke` bypasses `HeartbeatEngine.start_run`). The 2 s tick is what makes chat agents appear, which is one more reason not to rely on run events.
- `local_broadcast` is node-local, like the existing Sampler (docs §6.2). A page served by another node gets no ticks. Accepted: Cympho runs on one node.
