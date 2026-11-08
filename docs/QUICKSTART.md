# Quickstart Guide

This guide walks you through setting up and running Cympho locally in **review mode**: the development default with automatic issue dispatch disabled. You can explore the product and configure a team before enabling dispatch. Review mode is **not** a no-spend or network sandbox; integration checks and other explicitly invoked operations can still contact external services.

---

## 1. Prerequisites

Verify you have the required versions installed (pinned in `.tool-versions`):
- **Elixir**: `1.19.5-otp-28`
- **Erlang/OTP**: `28.4.3`
- **PostgreSQL**: Use version **16**, the version configured in CI, running on `localhost:5432`. This guide does not certify older versions.
- **Git** and a standard shell (macOS `zsh` or Linux `bash`)

Use `asdf`, `mise`, or your system package manager to install the runtime. Native execution only: Docker is not required for local development.

---

## 2. Installation & Setup

Development connects to **`postgres` / `postgres` at `localhost:5432/cympho_dev`** by default (`config/dev.exs`). Before setup, ensure that local login works and has `CREATEDB` so Ecto can create the database. Alternatively, export `DATABASE_URL` with your local role, password, host, and development database; the role also needs `CREATEDB` unless the database is already provisioned. Do not point local setup at a production database.

Clone the repository and run the setup sequence:

```bash
git clone https://github.com/zaalipro/cympho.git
cd cympho

# 1. Fetch dependencies, create dev database, run migrations, seed a demo company
mix setup

# 2. Download pinned Tailwind CSS and esbuild binaries
mix assets.setup

# 3. Build CSS and JavaScript bundles
mix assets.build

# 4. Run non-destructive diagnostics
mix cympho.doctor

# 5. Start Phoenix development server
mix phx.server
```

Open [http://localhost:4329](http://localhost:4329) in your browser.

> **Note on Ports**: Development defaults to port `4329` (configured in `config/dev.exs`). To run on standard port 4000 instead, pass `PORT=4000 mix phx.server`.

---

## 3. Instant Dev Sign-In

For rapid local exploration, use the development owner shortcut:
```text
http://localhost:4329/dev/login
```
This creates the local owner account on the first visit if it does not exist, ensures owner membership in the first company (creating a demo company if needed), and signs you in. `mix setup` seeds company data, **not** this user account. The shortcut is compiled only in dev/test builds and is **not available in production**.

### Local Owner Credentials
After visiting `/dev/login`, a newly created owner can also use the standard `/login` screen:
- **Email**: `owner@cympho.local`
- **Password**: `password1234`

If that account already exists, the shortcut leaves its password unchanged. These are development-only credentials, not production defaults.

---

## 4. Understanding Review Mode

In development, Cympho boots in **Review Mode** with automatic orchestration disabled unless you opt in through the environment. The UI remains available, while automatic issue dispatch is off and the heartbeat watchdog, adapter health checker, scheduler, and several optional workers are not started. Other application services still run; this is not a blanket pause of every background process.

Review mode is not a spending limit or an isolation boundary. For example, testing an Agrenting connection contacts that service. Configure credentials and invoke external operations deliberately. A named resource profile controls concurrency, but the memory admission check is disabled in development; it is not a per-process memory cap. See the [Operations guide](OPERATIONS.md) for resource controls.

### Enabling Controlled Autonomy
Before enabling dispatch, configure and verify the **selected adapter** for the agents that will run: its CLI or endpoint, authentication, and workspace must be usable. An unavailable or invalid selected adapter blocks the run; Cympho does not silently replace it with another adapter.

For Claude Code, development defaults to the command **`cz`**, a user-provided wrapper, not a bundled executable. To use the standard installed `claude` CLI, select it explicitly with `CYMPHO_CLAUDE_COMMAND=claude`. An agent/runtime `command` override still takes precedence. Cympho's current adapter availability check requires an `api_key` for the plain `claude` command; a CLI login alone does not satisfy that check. A nonstandard wrapper must be installed and supply its own usable authentication. Execution sources the optional local `$HOME/.cld` file; keep credentials local-only.

Restart Phoenix with the three core development enablement flags:

```bash
CYMPHO_CLAUDE_COMMAND=claude \
CYMPHO_ORCHESTRATOR_ENABLED=1 \
CYMPHO_START_HEARTBEAT_WATCHDOG=1 \
CYMPHO_START_HEALTH_CHECKER=1 \
mix phx.server
```

For focused debugging, also set `CYMPHO_DISPATCH_ONLY_ISSUE_ID` to an existing issue's UUID in the same launch environment. This narrows dispatcher selection; it is not a global sandbox for other operations.

### Optional Background Services
These are separate from the three core flags. Enable only what you intend to exercise:
- `CYMPHO_START_SCHEDULER=1` and `CYMPHO_SCHEDULE_ROUTINE_TRIGGERS=1`: start the scheduler and register saved routine triggers at boot.
- `CYMPHO_START_BOARD_APPROVAL_EXECUTOR=1`: start the board-approval action executor.
- `CYMPHO_START_BACKLOG_PLANNER=1`: start the backlog planner.
- `CYMPHO_START_OVERSIGHT_PATROL=1`: start the oversight patrol.

These opt-in flags describe `config/dev.exs`; do not assume the production defaults are dispatch-off.

---

## 5. Checking Health & the Tool API

Check the running application:

```bash
curl -fsS http://localhost:4329/api/health
```

This does not test tool authentication or adapter readiness. Cympho's custom JSON tool API exposes `GET /api/mcp/tools` and `POST /api/mcp/call`, authenticated with an agent token or API key. See the [MCP API Reference](MCP_API_REFERENCE.md) for the nine built-in tools, schemas, and HTTP examples. Standard MCP clients need a protocol bridge; `/api/mcp` itself is not an endpoint.

---

## 6. Verification Commands

Run the local quality and test gates:

```bash
# Verify code formatting
mix format --check-formatted

# Compile with zero warnings
MIX_ENV=test mix compile --warnings-as-errors

# Run ExUnit test suite (auto-creates and migrates cympho_test)
mix test

# Run docs link checker
mix test test/cympho/docs_link_validation_test.exs

# Verify each script separately; bash -n accepts one script per invocation
bash -n deploy.sh
bash -n install.sh
bash -n bin/cymphoctl
```

### Test Database Credentials
`mix test` first creates and migrates a **separate test database** via the Mix alias. It does not use `DATABASE_URL`. By default, tests connect to:
- **Database**: `cympho_test` (with `MIX_TEST_PARTITION` appended when set)
- **Host**: `localhost:5432`
- **Credentials**: `paperclip` / `paperclip`

Override with `TEST_DB_HOST`, `TEST_DB_NAME`, `TEST_DB_USER`, and `TEST_DB_PASSWORD`. The test role needs `CREATEDB` unless that database already exists, plus access to migrate it. For example, if the development defaults work locally:

```bash
TEST_DB_USER=postgres TEST_DB_PASSWORD=postgres mix test
```

Keep `TEST_DB_NAME` separate from development and production data; tests write fixtures and run migrations.

---

## 7. Common Troubleshooting

- **Database Connection Refused**: Ensure PostgreSQL is running locally (`brew services start postgresql@16` or `sudo systemctl start postgresql`).
- **Port 4329 in Use**: Another instance is running. Stop it or pass `PORT=4330 mix phx.server`.
- **Assets Not Loading**: Re-run `mix assets.setup && mix assets.build`.
- **Prompt Input Budget Exceeded**: If an agent fails with prompt budget errors, check the issue failure comment. The default input budget is 100,000 UTF-8 bytes. Adjust in agent settings or set `CYMPHO_PROMPT_INPUT_BUDGET_BYTES`.

---

## 8. Next Steps & Guide Index

- [Operations & Production Guide](OPERATIONS.md): Deployment, systemd, database backups, and runtime recovery.
- [MCP API Reference](MCP_API_REFERENCE.md): Custom JSON tool API, MCP-style schemas, and integration limits.
- [REST API Reference](REST_API.md): Selected JSON routes and their authentication boundaries.
- [Scheduled Routines & Webhooks](ROUTINE_WEBHOOKS.md): Cron automations and signed HMAC webhooks.
- [Remote Environments & Marketplace Agents](REMOTE_ENVIRONMENTS.md): Agrenting agents and SSH sandboxes.
- [Portable Company Packages](PORTABLE_PACKAGES.md): Company backups, blueprint exports, and resumable import transfers.
- [Observability & Diagnostics](OBSERVABILITY.md): Sentry, `/beam` LiveDashboard, tool traces, and OTLP.
- [Mobile QA Guide](MOBILE_QA.md): Mobile responsive testing and viewport geometry.
- [Resource Benchmarks](benchmarks.md): Idle fleet performance and concurrency metrics.
