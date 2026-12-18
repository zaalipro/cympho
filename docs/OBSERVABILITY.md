# Observability & Diagnostics

Cympho provides comprehensive observability spanning Erlang/BEAM runtime telemetry, live process introspection, crash reporting, cryptographic tool-call audit logs, and distributed OpenTelemetry (OTLP) trace exports.

---

## 1. Observability Architecture Overview

Cympho approaches observability across five distinct layers:

1. **BEAM Introspection (`/beam`)**: In-app Phoenix LiveDashboard exposing process mailboxes, ETS table memory, garbage collection, and database pool health.
2. **Error & Crash Tracking (Sentry)**: Captures uncaught exceptions, GenServer crashes, and critical logger events with automated secret scrubbing.
3. **Cryptographic Tool-Call Traces (`/tool-call-traces`)**: Immutable SHA-256 hash-chained ledger recording every tool executed by AI agents.
4. **OpenTelemetry Protocol (OTLP)**: Opt-in distributed tracing exporting short, correlated spans to collectors such as Honeycomb, Datadog, Grafana Tempo, or Jaeger.
5. **Headroom Monitor (`/monitor`)**: Opt-in operator page for host RAM and disk headroom, per-agent memory history and reviewed cleanup of disposable local agent files.

---

## 2. BEAM Introspection LiveDashboard (`/beam`)

Cympho mounts `Phoenix.LiveDashboard` at `/beam` to give node operators real-time visibility into the Erlang VM.

### 2.1 Operator Authentication
Because `/beam` provides node-wide metrics across all tenants, access is gated by HTTP Basic Authentication and is strictly separated from company roles.

Configure operator credentials via environment variables:
```bash
CYMPHO_DASHBOARD_USER=admin
CYMPHO_DASHBOARD_PASSWORD=super-secret-password-here
```
> If credentials are unset, the route returns HTTP 404 to avoid advertising the endpoint.

### 2.2 Available Metrics & Diagnostics
- **Metrics**: Real-time graphs for Phoenix endpoint response times, LiveView render latency, Ecto query duration, and queue depth defined in `Cympho.Telemetry.Metrics`.
- **Processes**: Live process browser showing PID, reductions, memory, and mailbox size (vital for detecting blocked agent GenServers).
- **ETS Tables**: Memory usage and row counts for tables such as `Cympho.EventStore` and rate-limiter caches.
- **System Memory**: Breakdown of atom memory, binary heap allocations, process memory, and code space.
- **Ecto Database**: Connection pool status, checked-out connections, and slow queries.

---

## 3. Error Tracking & Crash Reporting (Sentry)

Cympho integrates Sentry via `sentry-elixir` to capture uncaught crashes and fatal process exits.

### 3.1 Handler Initialization
Sentry registers its Erlang logger handler (`Sentry.LoggerHandler`) during `Cympho.Application.start/2` before supervision children boot, ensuring early-boot crashes are captured.

### 3.2 Configuration
In production releases, configure Sentry via environment variables:
```bash
SENTRY_DSN=https://your-dsn@o0.ingest.sentry.io/0
SENTRY_ENVIRONMENT=production
RELEASE_ENV=production
```

### 3.3 Secret Scrubbing & Privacy
- Sensitive headers (`authorization`, `x-api-key`, `cookie`, `x-cympho-signature`) are scrubbed before transmission.
- Agent instructions, prompt inputs, and database credentials are excluded from crash payloads.

---

## 4. Cryptographic Tool-Call Traces

Cympho provides an in-app audit ledger for all agent tool executions at `/tool-call-traces`.

### 4.1 SHA-256 Hash Chaining
Every tool invocation (whether originated by an internal agent or an external model via the MCP server) creates a row in `Cympho.ToolCallTraces`.
- **Chain Integrity**: Each trace row computes a cryptographic SHA-256 digest over its payload and the previous trace's hash:
  ```text
  hash = SHA-256(previous_hash + tool_name + actor_id + status + timestamp + redacted_args)
  ```
- **Tamper Detection**: An automated content-and-chain verifier runs across the trace ledger. If any row is deleted or modified in PostgreSQL, the chain is broken and alerted on `/tool-call-traces`.

### 4.2 Argument Redaction
All tool arguments and results pass through strict redaction rules before being written to disk:
- Passwords, API keys, tokens, and authorization credentials are replaced with `"[REDACTED]"`.
- Traces retain the execution status (`"success"`, `"error"`, `"rate_limited"`), error message, tool name, and invoking actor ID.

---

## 5. Distributed OpenTelemetry (OTLP) Traces

Cympho supports optional OpenTelemetry (OTLP) trace export. Tracing is **opt-in** and completely dormant when no endpoint is configured.

### 5.1 Enabling OTLP Export
Set a collector endpoint before launching the application:
```bash
OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318 \
OTEL_SERVICE_NAME=cympho \
RELEASE_ENV=production \
mix phx.server
```

For production releases:
```bash
OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318 \
OTEL_SERVICE_NAME=cympho \
bin/cympho start
```

### 5.2 Configuration Options
| Variable | Default | Purpose |
|---|---|---|
| `OTEL_EXPORTER_OTLP_ENDPOINT` | unset | Enables tracing. Appends `/v1/traces` in `http_protobuf` mode. |
| `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` | unset | Full URL to the traces endpoint (overrides base endpoint). |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `http_protobuf` | `http_protobuf`, `http/protobuf`, or `grpc`. |
| `OTEL_EXPORTER_OTLP_HEADERS` | unset | Collector authentication headers (e.g., `x-honeycomb-team=...`). |
| `OTEL_SERVICE_NAME` | `cympho` | Service identifier reported to trace backends. |
| `RELEASE_ENV` | current Mix env | Exported as `deployment.environment.name`. |

### 5.3 Trace Spans & Correlation Identifiers
Cympho generates focused, low-overhead spans:
- **HTTP Request Spans**: Method, route template (e.g., `/api/issues/:id`), and response status.
- **Issue Creation Spans**: Company, project, issue UUID, status, and priority. Bridges external HTTP requests to long-lived autonomous runs.
- **Dispatch Spans**: Company, issue, agent, role, attempt count, and backoff delay.
- **Run Lifecycle Spans**: Issue, agent, run UUID, adapter type (`claude_code`, `codex`, `process`, `agrenting`), elapsed duration, and exit status.
- **Routing Spans**: Role classification duration and selected agent.
- **Tool Spans**: MCP tool name, status, and duration.

#### Key Correlation Attributes
Correlate events across distributed processes using these standard attributes:
- `cympho.issue.id`: Unique issue identifier.
- `cympho.agent.id`: Assigned agent identifier.
- `cympho.run.id`: Autonomous execution run identifier.
- `cympho.company.id`: Tenant company identifier.

### 5.4 Redaction contract
To ensure zero accidental leakage of proprietary business context, the exported attribute map is an allowlist. Cympho does **not** export:
- Prompt text, instruction files, or playbook content.
- LLM response completions, thoughts, or raw output streams.
- Request or response bodies.
- Authorization, cookie, or API key headers.
- Query strings or raw database statements.
- Tool arguments and return payloads.

Only route templates and sanitized metadata attributes are exported.

---

## 6. Headroom Monitor (`/monitor`)

Monitor shows, for the company you have selected, how much RAM and disk the host has left, how much memory each local agent uses over time, and how much space Cympho's own files take. It can remove reviewed, disposable agent files. It never stops runs or changes agent settings.

Per-agent memory is resident memory (RSS) of each agent's processes, including the Linux sandbox around a local job (about 10–18 MiB per job). Shared libraries count in every agent that maps them, so rows can add up to more than the server uses; the numbers are for spotting a heavy agent, not for accounting. Nothing measured — no PID, path or command — leaves the probe module for the browser.

### 6.1 Operator enrollment
Monitor is off by default. Access is granted per signed-in user, by user UUID, at deploy time. Put the user's real id in place of this example:
```bash
CYMPHO_MONITOR_OPERATOR_IDS=6f1c2a4e-9b3d-4c57-8e21-0d4a7b9c3e15
```
- List several operators separated by commas: `CYMPHO_MONITOR_OPERATOR_IDS=6f1c2a4e-9b3d-4c57-8e21-0d4a7b9c3e15,0b8e7d21-5a4c-4f19-9d3e-7c2b6a1f8e40`. Spaces around commas are ignored, and letter case is ignored (ids are stored lowercase).
- With the variable unset or empty, nobody sees Monitor: no Team link, no phone link, and `/monitor` turns every request away. Any entry that is not a UUID stops the release at boot with an error, so a typo is never silently ignored.
- The value is read at boot. Restart the release after changing it.
- No company role grants access, not even read-only. An owner who is not listed is refused like any other member.
- Find an account's UUID on the host's database: `SELECT id FROM users WHERE email = '<email>';`.
- An enrolled operator must also be a member of the selected company. Enrollment, fresh membership and the signed-in session (signing out ends every session of that user, in every browser) are checked on mount, on the live connection, on every event, and again just before each home's files are removed. Removing any of them ends the page at the next action. A cleanup under way is not cut off mid-home: the home being removed at that moment finishes, and every home after it is checked again first and then left untouched.

Host requirements:
- `python3` at `/usr/bin/python3` or `/bin/python3`, run with `-I` on `priv/monitor_home.py`, for measuring and cleaning Claude Code homes and for measuring the application and the workspaces. Without it, those sizes show as unknown and nothing can be cleaned.
- On Linux, agent memory is read from `/proc` and host load from `/proc/loadavg` (the 1-minute load divided by the logical core count, shown on a ruler and labelled as not a CPU percentage); `ps` is used only off Linux, to sum the same process tree from one snapshot. `df` on the release's `PATH` gives the disk reading. Without the reading a host needs, that reading shows as unknown. Host RAM comes from `/proc/meminfo` on Linux.

`/beam` is separate. It uses HTTP Basic credentials (§2.1) and shows node-wide BEAM internals. Neither one grants access to the other.

### 6.2 Scope
- "This server" is the node that served the page. Host RAM, the disk volume holding the installed application and the BEAM's own memory describe that one host. They are the same for every company.
- Agent memory and storage are limited to the selected company's agents, issues and homes.
- Samples are kept per node. Behind a load balancer, each node shows only its own host.

### 6.3 Agent hosts and web-only releases
- The live list is flat — one row per agent in the company, each with its own reading, never rolled up into the agent that hired it. A caption names the harness that actually runs (with "fallback" when a runtime-profile fallback runs a gateway agent locally) and who hired the agent, plus a "+N starting" note while a launch is still starting. Rows keep a stable order — running, starting and unreadable first, then no-process, then the rest — so they do not jump as byte values change. Jobs shorter than the 2-second tick may not appear at all.
- Row states: **Running** (a measured byte count, with a 2-minute sparkline of its own values over the shared adaptive MiB/GiB axis) and **Starting…** (a worker whose launch the adapter has not confirmed yet; it never blanks a measured sibling, and a running row shows "+N starting" beside its number). **No reading** means a local worker is present but its process tree could not be read — it is shown as words, never as "0 B". **No process** means a local agent with no worker. A gateway agent reads **Runs elsewhere** (even while a run is in flight elsewhere), measured only if it is running here on a local fallback. **Inside Cympho** means a `native` agent: it runs in-process, is not measured, and — unlike a local agent — is not affected by a missing bubblewrap. Historical local samples stay in the history after an agent is switched to a gateway; such a row then reads "Remote now" in the history ledger. Samples from other companies are never shown.
- A missing or unreadable reading is always unknown, never zero. On Linux each agent's bytes are the resident memory (`VmRSS`) of the single OS process its registered adapter worker opened as a Port, plus everything under it found by walking `/proc/<pid>/task/*/children` down from that launch root and stopping at any other agent's root (capped at 4,096 processes; a vanished or zombie descendant adds nothing, while a vanished or unreadable root makes only that worker unreadable). Off Linux the same tree is summed from one `ps -A` snapshot instead. Memory follows the harness that actually runs, not only the agent's setting: when a runtime-profile fallback moves a gateway agent to a local harness (for example OpenClaw to Codex), the samples taken while it runs here are measured and the row reads "Codex · fallback". Chat turns are tagged the same way — with the resolved runtime module — so a chat worker is attributed to the harness that actually ran it.
- Two panels sit above the rows when local agents cannot run. When agent execution is off — the orchestrator is disabled, or the release is web-only (`CYMPHO_WEB_ONLY=1` at build time) — the panel reads "Agent execution is off on this server — this release runs the web app only." and every row reads **Off**. When bubblewrap is not installed, the panel reads "Local agents can't start: bubblewrap is not installed.", local rows read **Off** (including a fallback agent that is running locally), and gateway and native rows are unaffected. Monitor still shows host RAM, load, disk and application memory in both cases.
- Saved Claude Code homes exist only where local agents run inside the Linux sandbox (bubblewrap). Elsewhere there is nothing to clean.
- The live list is a main-column card in both Simple and Advanced modes — per-agent memory is never Advanced-only — and the server RAM, load and disk live in a secondary side panel ("This server") beside it, falling below the list on narrow screens. Advanced adds the existing history and storage tabs below the list.

### 6.4 Sample windows and retention
- One timer drives everything, rescheduled only after each tick finishes, so a slow probe delays the next tick rather than stacking ticks. Agents are sampled every 2 seconds with an agents-only read (no host reads); the live window in memory keeps the newest 60 readings — up to 2 minutes ending at the newest reading — and each successful store broadcasts only its timestamp on the node-local `monitor:live` topic, so an open page can re-read the public-facing live list without a database query. The list is stale when its newest reading is more than 10 seconds old (or absent); it then reads "Last reading …" instead of "Updated …".
- A full host sample — host RAM, load, disk and application memory as well as agents — is taken every 10 seconds and is the only kind written to the history buckets. History keeps the latest full sample in each of the last 60 one-minute buckets and the last 24 one-hour buckets, including the current partial one. A full sample also lands in the 2-minute live window, so host readings and agent readings can be up to ~10 seconds apart.
- Missing buckets are drawn as gaps. Nothing is filled in or extrapolated. Peak is the highest displayed sample, not a continuous maximum.
- History and the live window live only in the node's memory. There is no database table, and a restart starts them again from empty.
- Readings older than 90 seconds mark the page stale, and stale readings block cleanup.

### 6.5 Storage and cleanup
- Storage is scanned when the page connects and when you choose Scan. It counts application files, issue workspaces (grouped by current assignee) and local harness files separately, so a byte is never counted twice. Unknown sizes stay unknown.
- Application size is the release directory (`RELEASE_ROOT`), or the build directory outside a release. Workspace size is each `issue-<id>` checkout of the company's issues under the managed workspace root.
- How sizes are walked: `priv/monitor_home.py` measures the application, the workspaces and the homes the same way. It opens the root from `/` one real directory at a time and every directory below it relative to its already opened parent, never following a link, so a directory swapped for a link during the walk is not entered. A root with a link anywhere in its path is shown as unknown; the one alias taken is macOS's fixed `/tmp` → `/private/tmp`, which the default workspace root (`/tmp/cympho/workspaces`) relies on there. Set `RELEASE_ROOT` and the workspace root as physical paths.
- Limits: symlinks are never followed or counted. Hard-linked files count once within the application and once across all of a company's checkouts. The application walk stops after 200,000 entries, 64 levels or 20 seconds; all of a company's checkouts are walked in one batch that shares those limits, and a checkout reached after they run out, or one with an unreadable directory, is unknown, so the workspace total shows as unknown rather than a partial sum. The home scan stops after 500,000 entries or 20 seconds and then shows as unavailable. A scan runs the three walks one after another, so at worst it takes a minute or more.
- Only Claude Code homes (`homes/<company>/<agent>/<issue>`) in the current sandbox root can be cleaned: the private `cympho-local-<random>` directory the server creates in its temporary directory the first time after boot that it prepares the Linux sandbox, either for a sandboxed local launch or for the sandbox self-test (run by the adapter health check and by `Cympho.Release.check_local_cli_isolation!/0`). Until then there is no root and nothing is listed. Homes left under a root from an earlier boot are not listed, counted or removed. Codex homes are temporary in-memory filesystems and Cursor or process homes are thrown away after each run. They are listed as temporary, with no delete control. Remote harness storage is listed as remote.
- **Cache** cleanup removes one file per home: `.claude/cache/changelog.md`. Everything else under `.claude/cache/` is kept.
- **Saved sessions** cleanup removes `<session uuid>.jsonl` transcripts under `.claude/projects/<project>/` and their `<session uuid>/subagents/agent-*.jsonl` files. It is a separate, per-harness review with an acknowledgement that starts unchecked. Removed sessions can no longer be resumed.
- Never removed: settings, `history.jsonl`, memory files, credentials, workspaces and repositories, directories, symlinks or hard-linked files, files owned by another OS user, anything belonging to another company, and any home with a running, pending or queued run.
- A review is single-use and expires after 120 seconds. Files that changed after the review are skipped and counted as skipped.
- Each home is checked again just before its files go, under the lock a local launch takes for that home: access and session, review age, that the agent and issue still belong to the company, and that the issue has no run, orchestrator or worker. These checks run per home, not continuously: a change during one home's removal takes effect at the next home. The issue's database row stays locked until the removal ends, so no new run of that issue can start meanwhile. An issue that is busy at that moment is skipped, not waited on. A home that cannot be reached within 10 seconds is left untouched.
- Lock wait caveat: while a home is being removed, writes to that one issue wait for its row lock, normally for milliseconds. The helper is stopped after 25 seconds, but stopping it can take longer if its process does not exit, and the lock is held until it has. A write that waits longer than the database query timeout (15 seconds by default) fails with a timeout and must be retried.
- Once confirmed, a cleanup cannot be cancelled: Cancel, Close, Escape, the backdrop and the acknowledgement are disabled until the result appears, and the dialog shows that files are being removed. It runs on the server apart from the page, so closing the page or losing the connection does not stop or lose it: it still checks each home first, then logs and records its receipt in the cleanup log.
- A receipt counts sessions (each with its subagent files) or cache files removed. Skipped counts reviewed homes left whole or in part, for example when a file could not be removed, the home changed, or the cleanup stopped before reaching it. Bytes are what was removed, even from a partly cleaned home, not guaranteed free space.
- Interrupted results: if the removal of a home stops without a result (the helper fails or is stopped after its time limit, or the process running it dies), the receipt says the result for that home is unknown, keeps what earlier homes removed, and leaves the remaining homes untouched (counted as skipped). Some of that home's files may be gone. It is never reported as "nothing removed". Rescan to see what is left. If the whole cleanup stops, the page says so and scans again.
- Receipts are shown only to the operator: the last 10 per company, kept in this node's memory and gone after a restart. Each cleanup and each home's outcome, including an unknown one, is also logged with `Logger` metadata (company, agent, issue and user ids, counts and bytes, never paths). They never appear in a company's activity feed.

---

## 7. Verification & Test Suite

Verify OpenTelemetry configuration parsing, redaction filters, and safety boundaries:
```bash
mix test test/cympho/open_telemetry_test.exs
```
Verify cryptographic tool-call tracing and hash-chain integrity:
```bash
mix test test/cympho/tool_call_traces_test.exs
```
Verify Monitor access, tenant scope and reviewed cleanup on throwaway homes:
```bash
mix test test/cympho_web/live/monitor_access_test.exs
```
Verify the size walk, interrupted and unknown cleanup results, and fallback attribution:
```bash
mix test test/cympho/monitor/storage_test.exs test/cympho/monitor/home_test.exs test/cympho/monitor_test.exs
```
