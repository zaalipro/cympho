# Cympho

**An AI company OS. Agents do the work; you make the decisions.**

Cympho coordinates AI agents around company goals, projects, and tasks. A CEO can route work and report back to you, a CTO can break down and review technical work, and specialists deliver code, designs, research, and other work products. You can also assign tasks directly.

Follow the work in one place: agent updates, questions, runs, deliverables, reviews, and the decision that needs you next. Control when the company runs and how much it can spend.

[Quickstart](#quickstart) · [Product tour](#product-tour) · [Capabilities](#core-capabilities) · [API](#agent-tool-api) · [Self-hosting](#production-deployment--security) · [Documentation](#documentation-index)

## How it works

1. **Give the team an outcome.** Create a task and choose **Start work**, **Plan first**, or **Ask me first**.
2. **Follow the evidence.** Tasks bring together the brief, thread, agent runs, child tasks, and work products. Agents can hand work to other roles instead of making you coordinate every step.
3. **Make the next decision.** Home and Inbox collect problems, questions, reviews, and approvals in **Needs you**. Review a plan, answer a question, approve a result, or request changes with a reason.
4. **Stay in control.** Watch the team and recorded spending, set limits, or pause a task or the company.

## Product tour

The **Paper & Ink** interface has six destinations: **Home, Inbox, Tasks, Team, Spending, and Settings**. Simple view focuses on decisions and everyday work. Advanced view adds technical pages and diagnostics, including Health, Step log, Work files, and Reviews.

*Screenshots use fictional local demo data. Task states, runs, and costs are illustrative—not evidence of a live autonomous run.*

### Home — the next decision

A shared Next step brings the problem and its resolution together, followed by the rest of the Needs you queue and a daily summary.

![Cympho Home showing the next owner decision, Needs you queue, team navigation, and daily activity and spending](screens/readme-home.png)

### Tasks — outcomes, owners, and progress

Search and filter work, see who owns it, and switch between a list and a board without leaving Tasks.

![Cympho Tasks list with search, filters, role-assigned tasks, and grouped work states](screens/readme-tasks.png)

### Board — see the work move

Track To do, Working, In review, Blocked, and Done work. Later and Cancelled remain available without crowding the active board.

![Cympho Tasks board with fictional work across To do, Working, In review, Blocked, and Done columns](screens/readme-board.png)

### Team — who is working and who needs you

See agents by operational state, their assigned roles, recorded spending, and decisions waiting on you.

![Cympho Team board grouped by Stopped, Waiting on you, Working, and Idle, with agent roles and spending](screens/readme-team.png)

### Spending — limits and where it went

Review recorded costs by agent and task, with a visible warning threshold and spending-limit controls.

![Cympho Spending page showing a company limit, warning threshold, and recorded costs by agent and task](screens/readme-spending.png)

### Light, dark, and on your phone

Choose Light, Dark, or System in Appearance. The same decision-first layout adapts to a phone, with a compact top bar and bottom navigation.

<p>
  <img src="screens/readme-home-dark.png" alt="Cympho Home in Paper & Ink dark mode" width="74%">
  <img src="screens/readme-home-mobile.png" alt="Cympho Home on a phone, with stacked decision cards and bottom navigation" width="23%">
</p>

## Core capabilities

- **Role-based work and evidence.** Company goals, projects, tasks, handoffs, comments, versioned documents, work products, and deterministic issue digests keep the outcome and its evidence together.
- **Questions, plans, and review.** Ask-first and plan-first task modes, owner confirmations, human review gates, and reasoned change requests. Human and agent reviews are distinguishable; the latest required human feedback is protected in the next prompt.
- **Optional swarms.** Explicitly request temporary non-engineering workers for independent analysis. Their packets feed a CTO synthesis task; dependency gates hold the parent until that synthesis closes. Orchestration events appear in the issue log.
- **Company and task controls.** Low power auto-dispatches only High/Critical work. Pause company stops active runtime while preserving queued wakes; Stop company also cancels those wakes. Individual tasks can be paused without pausing the whole company.
- **Spending controls.** Track reported or priced runtime usage and configure warning or hard-stop budgets. Enforcement depends on usable cost reporting or configured pricing; recorded totals are not a guarantee about a provider's final bill.
- **Configurable runtimes.** Claude Code, Codex, Cursor, OpenAI Chat, OpenClaw, generic processes, HTTP integrations, and Agrenting remote agents. Capabilities and prerequisites vary: repository delivery needs a repo-capable runtime.
- **Governance and repeatable work.** Board voting, execution policies, audit records, linked decision reversals, scheduled routines, and signed webhook triggers. A decision reversal preserves history; it is not a universal undo of external effects.
- **Workspaces and extensions.** Git worktrees, remote SSH environments with host-key pinning, runtime services, skills, capability-gated plugins, and portable company packages. The supplied production deployment workflows disable runtime previews.
- **Tool-call audit trails.** Captured calls have known secret fields/patterns redacted and are stored in per-company SHA-256 chains with an integrity-check action. Coverage depends on the integration; trace persistence is best-effort.
- **Resource admission.** Separate limits for total runs, local CLI processes, and gateway work, plus host-memory admission checks for local execution.

## Agent tool API

Cympho exposes authenticated, company-scoped JSON endpoints with **MCP-style tool descriptors**. The current interface uses Cympho's `tool` / `args` request envelope; it is **not a drop-in standard MCP transport**. A standard MCP client needs a compatible bridge. There is no tool endpoint at the bare `/api/mcp` path.

- `GET /api/mcp/tools`: discover built-in tools and dynamic plugin tools granted to the agent.
- `POST /api/mcp/call`: invoke a named tool with arguments.

| Tool | Purpose |
|---|---|
| `list_issues` | Filter company tasks by status, priority, role, assignee, project, or search term. |
| `get_issue` | Read issue attributes and recent comments. |
| `list_issue_comments` | Read the most recent comments in chronological order: default 20, maximum 100. |
| `create_issue_comment` | Post an agent comment, subject to role/permission checks. |
| `create_issue` | Create an issue, subject to role/permission checks. |
| `list_projects` | List company projects and prefixes. |
| `list_agents` | List company agents, roles, and status. |
| `get_kanban_state` | Group a bounded issue window by board column, not an exhaustive company total. |
| `search` | Search company issues and comments; see the reference for current response limitations. |

Authenticate with `Authorization: Bearer <agent_jwt>` or `X-API-Key: <agent_api_key>`. The authenticated agent supplies the company scope; callers cannot override it. Built-in mutation throttling returns HTTP 429. Dynamic tools require grants, and calls through this API attempt to write redacted, hash-chained audit records.

See the [Agent Tool API Reference](docs/MCP_API_REFERENCE.md) for schemas, wire envelopes, permissions, and HTTP examples.

## REST API

JSON endpoints under `/api` support issue creation/detail, labels, versioned documents, work products, goals, launch checklists, routines, approvals, workspaces, and services. Signed routine webhooks use `POST /api/routine-triggers/:public_id/fire`.

`POST /api/login` returns a user JWT. Registration creates an account; it does not return a JWT, and production registration is invite-only. User-authenticated, agent-authenticated, and board-governed routes have different permission boundaries.

See the [REST API Reference](docs/REST_API.md) for the implemented routes and payloads.

## Quickstart

### Prerequisites

- **Elixir `1.19.5-otp-28`** and **Erlang/OTP `28.4.3`**, pinned in [.tool-versions](.tool-versions).
- **PostgreSQL** running locally; CI uses PostgreSQL 16.
- Git and a shell. Docker is not required for local development.

Development defaults to `postgres:postgres@localhost:5432/cympho_dev`. The database role must be able to create the development database. To use another local role/database, export `DATABASE_URL` before setup and server startup:

```bash
export DATABASE_URL='ecto://cympho:local-password@localhost:5432/cympho_dev'
```

Use your own local credentials; this example does not create the PostgreSQL role.

### Local setup

```bash
git clone https://github.com/zaalipro/cympho.git
```

```bash
cd cympho
```

```bash
mix setup
```

```bash
mix assets.setup
```

```bash
mix assets.build
```

```bash
mix phx.server
```

Open [http://localhost:4329](http://localhost:4329). Set `PORT` to use another development port.

Visit [http://localhost:4329/dev/login](http://localhost:4329/dev/login) to create/sign in the **development owner**. When this shortcut creates the account, its credentials are `owner@cympho.local` / `password1234`; it does not reset an existing account's password. Seeds create the starter company, not this owner account. The shortcut is absent in production.

### Explore first; enable execution deliberately

Local development starts with automatic orchestration disabled (**Review mode**). This is not a read-only or no-network sandbox: explicitly invoked integrations and AI-assisted operations may still contact providers. Production does **not** inherit this safe development default.

To execute work, configure and verify the selected adapter first. A plain `claude` command currently also requires an adapter `api_key`; a CLI login alone does not satisfy Cympho's availability check. For wrappers such as `cz` or `cm`, install the wrapper and provide its own authentication. Then enable the dispatcher and its two core supporting services:

```bash
CYMPHO_CLAUDE_COMMAND=claude \
CYMPHO_ORCHESTRATOR_ENABLED=1 \
CYMPHO_START_HEARTBEAT_WATCHDOG=1 \
CYMPHO_START_HEALTH_CHECKER=1 \
mix phx.server
```

The development command defaults to `cz`, a user-provided Claude-compatible wrapper, not a binary included with Cympho. Set `CYMPHO_CLAUDE_COMMAND` for your installation. Scheduled routines and other automation services have separate switches; see the [Quickstart Guide](docs/QUICKSTART.md).

## Architecture

- **Elixir / OTP:** supervised agent execution, heartbeat workers, dispatch, watchdogs, and bounded resource admission.
- **Phoenix LiveView:** server-rendered management interfaces with live updates.
- **Phoenix Channels and EventStore:** scoped event streams and bounded recent-event replay for reconnecting clients.
- **PostgreSQL / Ecto:** company-scoped relational persistence, issue state machines, and optimistic concurrency.
- **Bandit:** HTTP server behind the Phoenix endpoint.
- **Adapters and extensions:** runtime integrations, skills, capability-gated plugins, REST endpoints, and the agent tool API.

Delegated idle heartbeat workers avoid per-agent polling timers; shared dispatch, health, and recovery services still run periodically. See the [dated benchmark records](docs/benchmarks.md) and [historical comparison register](paperclip_gap.md) for methodology and limitations—not a claim of current platform-wide superiority.

## Development and validation

| Command | Purpose |
|---|---|
| `mix setup` | Install dependencies, create/migrate the development database, and seed a starter company. |
| `mix test` | Create/migrate the configured test database and run ExUnit. |
| `mix test test/path/to_test.exs` | Run one test file through the same database-aware alias. |
| `mix format --check-formatted` | Check formatting. |
| `MIX_ENV=test mix compile --warnings-as-errors` | Compile the test environment strictly. |
| `mix assets.build` / `mix assets.deploy` | Build development / minified production assets. |
| `mix cympho.doctor` | Check configuration and system posture. |
| `mix cympho.compare` | Run selected comparison-claim checks; starts the application, not a performance certification. |

Tests default to `paperclip:paperclip@localhost:5432/cympho_test`, separately from development. Override with `TEST_DB_HOST`, `TEST_DB_NAME`, `TEST_DB_USER`, and `TEST_DB_PASSWORD` as needed. Do not point tests at a database containing real work.

Documentation checks are included in `mix test`; they can also be selected explicitly:

```bash
mix test test/cympho/docs_link_validation_test.exs test/cympho/documentation_surface_test.exs
```

Check each shell script, not multiple positional arguments to one `bash -n` invocation:

```bash
for script in deploy.sh install.sh bin/cymphoctl; do bash -n "$script" || exit 1; done
```

## Production deployment & security

### First bootstrap

The interactive installer targets Debian/Ubuntu hosts. Clone the repository and use a clean checkout; do not run a downloaded script without inspecting it. Do not pipe it into a shell.

```bash
git clone https://github.com/zaalipro/cympho.git
```

```bash
cd cympho
```

```bash
./install.sh
```

The installer builds an exact Git archive snapshot, provisions the `cympho` service user and requested owner, and configures Caddy. Persistent uploads/import data live under `/var/lib/cympho/data`, outside release payloads.

This is **first-bootstrap-only**. An installation interrupted before the managed systemd unit was published can be retried. The installer has **no managed in-place updater**.

### Existing fixed-layout deployments

`deploy.sh` is a **separate fixed-layout workflow** for the maintainer's `/opt/cympho` releases, `/etc/cympho.env`, and Nginx installation. It is **not an upgrade continuation of `install.sh`**. Inspect its target and domain before use; a new self-hosted instance does not need to use `cympho.llmotions.com`.

For an existing installation, run `./deploy.sh` from a clean checkout. It uses the `hostkey` SSH alias, builds natively on the VPS, runs migrations, restarts the service, and verifies the exact revision over HTTPS. It leaves the installed units, environment and proxy configuration alone.

For the web app and API without agent execution, use `./deploy.sh --web-only`. This release needs no bubblewrap. Queued agent tasks stay pending across restarts. Deploy a full release on a host with working agent isolation to enable execution again.

The supplied workflows serve one application origin: production previews are disabled. Only `./deploy.sh --provision` reconciles the maintainer's host configuration, including removing legacy `PREVIEW_HOST` settings and updating certificates without revoking or deleting valid working certificates. Existing explicit `POOL_SIZE` settings are preserved; `5` is not a universal product default.

### Configuration and secrets

Supply a database URL, `SECRET_KEY_BASE`, your `APP_HOST`, and a unique `LIVE_VIEW_SALT`. Also supply independent JWT signing secrets and a raw AES key:

- `CYMPHO_ENCRYPTION_KEY`: **exactly 32 bytes**, not a longer passphrase or a base64 value that the app will decode. `openssl rand -hex 16` produces 32 ASCII characters.
- `CYMPHO_USER_JWT_SECRET` and `CYMPHO_AGENT_JWT_SECRET`: independently generated strong signing secrets.
- `CYMPHO_IMPORT_SPOOL_DIR`: an absolute persistent directory outside temporary paths and release payloads.
- `CYMPHO_TRUSTED_PROXY_IPS`: only the immediate trusted reverse proxy addresses; use `127.0.0.1,::1` only for a same-host proxy. Forward `X-Forwarded-Proto` correctly.

Production boot explicitly rejects a missing/empty encryption key, unset JWT signing secrets, and a missing/unsafe import spool path. Not every deployment setting has the same boot-time validation. An empty manual deployment also needs a strong `CYMPHO_BOOTSTRAP_SECRET` to unlock first-owner setup; installer-created instances already have their requested owner.

Run release migrations using `Cympho.Release.migrate` **under the service identity and with its production environment loaded**. Release evaluation does not automatically read a checkout `.env` or `/etc/cympho.env`. Paths and environment files differ between the two installation layouts.

See the [Operations Guide](docs/OPERATIONS.md) for deployment boundaries, environment configuration, migrations, resource profiles, backups, and recovery, and the [Security Policy](SECURITY.md) for reporting vulnerabilities.

## Documentation index

- [Quickstart Guide](docs/QUICKSTART.md): Local setup, development owner login, review mode, and execution prerequisites.
- [Operations & Production Guide](docs/OPERATIONS.md): Installation layouts, systemd, migrations, resource profiles, backups, and recovery.
- [Agent Tool API Reference](docs/MCP_API_REFERENCE.md): MCP-style descriptors, nine built-in tools, dynamic tools, and the custom HTTP contract.
- [REST API Reference](docs/REST_API.md): JSON endpoints, authentication, and payloads.
- [Scheduled Routines & Webhooks](docs/ROUTINE_WEBHOOKS.md): Scheduling and signed inbound triggers.
- [Remote Environments & Marketplace Agents](docs/REMOTE_ENVIRONMENTS.md): Agrenting integrations and SSH environments.
- [Portable Company Packages](docs/PORTABLE_PACKAGES.md): Blueprints, selective export, and resumable import transfers.
- [Observability & Diagnostics](docs/OBSERVABILITY.md): Sentry, `/beam` LiveDashboard, traces, and telemetry export.
- [Mobile QA Guide](docs/MOBILE_QA.md): Responsive testing and viewport checks.
- [Performance & Resource Benchmarks](docs/benchmarks.md): Dated measurements and benchmark methodology.
- [Paperclip Comparison & Gap Register](paperclip_gap.md): Historical comparative audit and gap tracking.
- [Architecture Review & Triage Record](docs/ARCHITECTURE_REVIEW.md): Historical architecture findings.
- [Real-World Autonomy Smoke Transcript](docs/LLMOTIONS_REAL_WORLD_SMOKE.md): Historical live-run verification record.
- [UI Copy Audit](docs/UI_COPY_AUDIT.md): Copy conventions and historical changes.
- [Design System](DESIGN.md): Paper & Ink, appearance modes, navigation, and shared components.
- [Agent Guidelines](AGENTS.md): Repository instructions and engineering conventions.
- [Security Policy](SECURITY.md) · [Contributing Guide](CONTRIBUTING.md) · [Roadmap](ROADMAP.md)
