# Production Operations & Deployment Guide

This guide covers production deployment, systemd service management, database migrations, resource budgeting, incident response, and runtime operational controls for Cympho.

---

## 1. Operating Posture & Runtime Modes

The company menu controls runtime work for the **selected company**, not every tenant on the server. These browser POST actions require a signed-in company owner or admin, or a board member with a writable company role; viewers remain read-only. They require CSRF protection and are not agent REST endpoints.

Include the selected company's `company_id` in the POST body. A missing or mismatched ID changes nothing and sends you to Companies with a reload notice. If you have no memberships left, you go to `/onboarding` instead. Reload older forms and any form opened before switching companies.

| Company menu control | Trigger | Behavior |
|---|---|---|
| **Full power** / **Resume agents** | `POST /runtime-control/resume` | Makes the company active and clears Low power. Eligible work at all priorities can dispatch, subject to runtime, budget, and capacity checks. |
| **Low power** | `POST /runtime-control/low-power` | Restricts automatic dispatcher selection to `critical` and `high` priority issues. It is not a general throttle for all background jobs or a stop for active runs. |
| **Pause company** | `POST /runtime-control/pause` | Pauses the company and its agents, stops active runtime sessions, cancels running rows, and releases issue checkouts. Pending wakes are preserved. |
| **Stop company** | `POST /runtime-control/stop` | Performs the pause cleanup and also cancels queued wakes. Registered adapter sessions receive cancellation requests; check the result for sessions still registered. |

**Production is not review mode by default.** The dispatcher defaults to enabled, and production starts background services unless application configuration explicitly disables them. `CYMPHO_ORCHESTRATOR_ENABLED` and the development background-service opt-ins are read by `config/dev.exs`, not by production runtime configuration. Setting the development flag to `0` in a production environment file does not establish a dispatch-disabled review environment. Starting or restarting the production service can resume work immediately.

**Keep goal activation off for now.** Retries and task deletion can undermine run and spend limits. `CYMPHO_GOAL_RUN_ACTIVATION_ENABLED` is read at boot and defaults to off in every environment. Only `1`, `true`, `TRUE`, or `yes` enable it. Off blocks only goal Start and Resume. It does not stop active runs, hold queues, or prevent ordinary dispatch when a report is acknowledged.

### 1.1 Issue-Level Pause
Operators can freeze an individual runaway issue without pausing the whole agent or company:
- Choose **Pause agents** on the issue detail page (`/issues/:id`); **Resume agents** clears the pause.
- Sets `monitor_state["issue_runtime"]["paused"] = true`.
- The dispatcher skips the issue and wake creation rejects it until resumed.

---

## 2. Production Deployment & Systemd Service

### 2.1 Choose the Deployment Workflow

The repository supplies two different workflows. **`deploy.sh` is not an upgrade continuation for `install.sh`.**

| | Interactive production installer (`install.sh`) | Maintainer release deployment (`deploy.sh`) |
|---|---|---|
| Intended use | First bootstrap on a Debian/Ubuntu VPS with systemd, using the Debian/Ubuntu `apt` path | Deployment to the maintainer's prepared Linux host over SSH; builds natively on the host in a transient sandboxed systemd unit (no Docker), runs the release natively |
| Source | A clean Git checkout at an exact commit, staged into a root-owned, read-only snapshot under `/var/lib/cympho/source/` | Attested source and timestamped releases under the fixed `/opt/cympho` layout |
| Application environment | `.env` in the original installation checkout, referenced by the generated systemd unit | `/etc/cympho.env` |
| Reverse proxy | Caddy; the domain is prompted during installation | Nginx and Certbot; checked-in defaults target `cympho.llmotions.com` |
| Persistent storage | `/var/lib/cympho/data/uploads` and `/var/lib/cympho/data/import-transfers` | `/opt/cympho/data/uploads` and `/opt/cympho/data/import-transfers` |
| Database / owner | Provisions the database on first bootstrap and seeds the supplied admin and company | Expects PostgreSQL to be provisioned separately; does not seed an owner |

Run the installer from a terminal in the checkout, not through a pipe. Production requires a clean Git checkout with no tracked changes or untracked, non-ignored files. It is **first-bootstrap-only** once `/etc/systemd/system/cympho.service` exists, including a symlink at that path. There is **no managed in-place updater**. A retry after an attempt interrupted before the managed systemd unit was published must retain its valid `.env`; validation reuses existing credentials rather than rotating them. Do not delete the unit or environment file to bypass these checks. Unsafe environment/source paths are refused, and Caddy candidates are validated before activation, with guarded restoration on failure.

The native build needs `cc`, `make`, `git`, `tar`, `curl`, `sha256sum`, `python3` and outbound HTTPS. It does not install compilers system-wide. If the host tools do not match `.tool-versions`, `deploy/build-native.sh` can fetch Erlang/OTP 28.4.3 and Elixir 1.19.5 (OTP 28) from `builds.hex.pm` on Ubuntu 24.04 x86_64. It verifies both SHA-256 digests before extraction, checks the versions again and removes the temporary tools after the build. Other platforms need matching tools already installed.

The maintainer workflow is a **separate fixed-layout workflow**. Its checked-in unit fixes the app, service and Unix account to `cympho`, the root to `/opt/cympho`, the environment to `/etc/cympho.env`, and the port to `4000`; incompatible overrides are rejected.

For an existing installation, run `./deploy.sh` from a clean checkout. SSH and rsync use the `hostkey` alias and require a known host key and a non-root login with passwordless sudo. Use `CYMPHO_DEPLOY_HOST`, `CYMPHO_DEPLOY_USER` or `CYMPHO_DEPLOY_PORT` to override the alias settings. Generic `DEPLOY_HOST` and `DEPLOY_USER` are ignored. Database checks use `DB_PUBLISH_PORT` from `/opt/cympho/db.env` unless `CYMPHO_DB_PORT` is set. Migrations use the service's `DATABASE_URL`; verify that both point to the same cluster and take a backup first.

The default deploy syncs only committed build inputs, checks both installed units against the revision, builds the release, runs migrations, switches `current`, starts or restarts the service and verifies local and public readiness. It does not rewrite the environment, units, Nginx or TLS. Use `--provision` only to set up or deliberately reconcile that host configuration; its database check defaults to port `5432`.

### 2.2 Maintainer File System Layout and Unit

This layout applies only to `deploy.sh`:

```text
/opt/cympho/
├── current                 # Symlink to the active immutable release
├── releases/               # Timestamped releases
├── sources/                # Attested build source snapshots
├── data/
│   ├── uploads/            # Persistent user attachment storage
│   └── import-transfers/   # Resumable company import spool
├── claude-home/            # Writable local CLI configuration
└── db.env                  # Restricted database environment file
/etc/cympho.env             # Production application environment file
/etc/systemd/system/cympho.service
```

Use [`deploy/cympho.service`](../deploy/cympho.service) as the source of truth for this workflow, not as a replacement for the installer-generated unit. It runs as `cympho:cympho` from `/opt/cympho/current`, reads `/etc/cympho.env` (and optional `/etc/cympho-git.env`), and starts `bin/cympho start`. It uses `Restart=on-failure`, `ProtectSystem=strict`, `ProtectHome=true`, `NoNewPrivileges=true`, and `PrivateTmp=true`; its explicit writable paths are the upload directory, import spool, and CLI home. The local agent isolation check in section 2.4 mirrors this unit's identity, its `Environment=` values, its two environment files, and the hardening settings listed in section 2.4 (`LimitNOFILE`, `NoNewPrivileges`, `PrivateTmp`, `ProtectSystem`, `ProtectHome` and `ReadWritePaths`); the repository's shell test fails until a change to any of those settings is mirrored in `deploy.sh`. A hardening directive newly added to the unit is not caught by that test and needs a review of the check and its test.

The installer instead generates a unit pointing directly at its sealed source snapshot's `_build/prod/rel/cympho/bin/cympho` and the original checkout's `.env`. Inspect the installed unit before choosing paths for maintenance.

### 2.3 Managing the Service
```bash
# Reload unit definitions
sudo systemctl daemon-reload

# Start, stop, or restart service
sudo systemctl start cympho
sudo systemctl restart cympho
sudo systemctl stop cympho

# Inspect service status
sudo systemctl status cympho

# Stream service logs
sudo journalctl -u cympho -f
```

### 2.4 Local Agent Isolation Check

On an existing installation, choose one release mode:

- `./deploy.sh --web-only` runs the web app and API without agent execution. This mode is built into the release, not written to the service environment. It survives restarts and leaves company settings alone. It disables agent dispatch, agent recovery on boot, adapter health checks and scheduled jobs. Queued agent tasks stay pending. Approval and decision processing remain available. It cannot be combined with `--provision`.
- `./deploy.sh` enables the full runtime. Before upload it runs `/usr/bin/true` inside bubblewrap as the service user without loading the application environment. A failed launch leaves the old service running. Check pending work before switching back from web-only: dispatch can resume at startup.

All modes check the placed release **before** database migrations, the `current` switch and the service start or restart. A web-only deploy requires a successful `local agents: disabled` report instead of launching bubblewrap. A full deploy never accepts that report and never switches to web-only automatically.

It runs `bin/cympho eval 'Cympho.Release.check_local_cli_isolation!()'` from the new release in a transient systemd unit, as `cympho:cympho`, with the new release as working directory, the unit's seven `Environment=` values, `/etc/cympho.env` and then the optional `/etc/cympho-git.env` (same order and precedence as the service), and the unit's `LimitNOFILE`, `NoNewPrivileges`, `PrivateTmp`, `ProtectSystem=strict`, `ProtectHome` and `ReadWritePaths`; it is limited to 60 seconds.

What the full release checks:

- the launcher's own self-test, that the sandbox launcher can start;
- that a sandboxed command receives the run options and the provider values (from a synthetic provider file the check writes itself, never the service home's provider file) and holds no other open descriptors;
- that the command runs in its own PID namespace, whose mounted `/proc` shows the launcher as process 1;
- that the launcher accepts the configured Claude command's path.

The Claude command is **looked up, never run**: `ok` means the launcher's path rules accept it, not that it is installed correctly or works. If the command is absent the line says `not installed` and the check still passes. A bare command name that the executable lookup does not find is reported `not installed`, which passes, while a configured absolute path that exists but is refused, such as a directory or a path that cannot be resolved, is reported `failed`. A relative path with a directory part or an empty string also fails; `ok` does not verify that the file can be read or executed.

It does no database, provider or network work. `eval` applies runtime configuration without starting the application, as the migration step does; like that step it trusts the environment files not to change how the release boots.

Its output is only the four `local isolation ...` lines, one per check:

```text
local isolation launcher: ok
local isolation descriptors: ok
local isolation process view: ok
local isolation claude command: ok
```

Allowed statuses are `ok` and `failed` for `launcher`, `descriptors` and `process view`, plus `bubblewrap not found` for `launcher`; `claude command` allows `ok`, `not installed` and `failed`. Passing is `ok` for every check, and `not installed` for `claude command` only. The deploy shows nothing else from this step: other release output, such as a configuration error, can quote environment values and is dropped. When no status line appears, no check result was reported (for example an environment file was missing or invalid, the check started but timed out before reporting, or the time limit was hit).

A full deploy continues only when the step exits successfully **and** prints all four lines with passing statuses. Web-only deployments require the single disabled status and exit zero. Mixed reports fail in either mode.

On failure the deploy stops with "Local agent isolation check failed". No migration runs, `current` is not switched and the new release is never started; the placed release directory is left in place, as after a failed migration. An existing-host upgrade leaves the previous service running through the build, release check and migrations. During web-only activation it stops the old service before changing `current`, so the stop command uses the running release's credentials. Recovery restores the previous release and its prior running or stopped state. It does not reverse migrations.

With `--provision`, recovery also restores environment and unit snapshots and can restart the previous service even before the switch. Restarting clears the service's private temporary directory, including unsaved checkout work and private CLI homes. On a first install, a missing `current` link can produce an unexpected-current-release message because the absent link resolves to its own path. Read the recovery messages and resolve any restoration failure before redeploying.

Only full releases need bubblewrap on the host. Without it, use a web-only release or resolve the launcher prerequisite before deploying the full runtime.

Limits: it proves the sandbox starts on this host under the checked-in unit for this release at deploy time. It does not run the Claude CLI or reach a provider (verify a real run after deploying); it does not apply local drop-ins or overrides of the installed unit (`cympho.service.d/`); later host changes are not re-checked by it (each launch still refuses to run unsandboxed).

The installer (`install.sh`) generates its own unit and does not install bubblewrap; it has no such check. On Linux, local agent CLI launches there are refused (fail closed) until bubblewrap is installed; nothing falls back to an unsandboxed launch.

### 2.5 Container Image

The image built from the repository's `Dockerfile` (Alpine) does not include bubblewrap, the sandbox launcher that local agent CLIs need on Linux. In that image:

- Local agent commands do not run. Claude Code, OpenAI Codex, Cursor IDE and Local Process runs are refused, and nothing falls back to an unsandboxed run.
- When an adapter's other prerequisites are supplied (its settings and the command it runs), it reports unavailable with `bubblewrap binary not found; local agent runs require OS-level containment` (OpenAI Codex: `bubblewrap binary not found; Codex runs require OS-level containment`). A missing setting or command can produce an earlier or an additional message instead: settings are validated before availability is checked, so a configuration error such as a missing Local Process command or OpenAI Codex API key comes first, and OpenAI Codex lists every missing prerequisite, such as a missing `codex` binary, alongside the launcher. A launch that reaches the sandbox launcher is refused with "Local agent isolation is unavailable."
- Remote adapters (HTTP Webhook, OpenAI Chat, OpenClaw and Agrenting) do not use the sandbox launcher and are not affected. Use them in the container.
- Boot, database migrations and the readiness endpoint work without the launcher; readiness does not check adapters.
- `bin/cympho eval 'Cympho.Release.check_local_cli_isolation!()'` reports `local isolation launcher: bubblewrap not found` and exits with an error. That is the expected result in this image.

The repository's container check (`scripts/docker-build-test.sh`, run in CI) confirms this on the built image after it is ready: the isolation check fails with that line; each of the four local adapters, given synthetic settings and a stand-in command, reports the missing-launcher reason, and the same settings are reported available once a launcher path is configured (a file lookup only; nothing is started); a direct Claude Code run in the running application is refused for missing isolation before any process starts; and the stand-in command, which would leave a marker file if anything ran it, left none.

This is not evidence that local agent runs can be sandboxed inside a container, and it is not evidence of Docker sandbox support. The repository does not build or test an image that includes bubblewrap.

---

## 3. Production Environment & Secrets

Never commit real credentials to repository configuration or environment files. Protect and back up the environment file separately from the release. Production does not inherit development's review mode; keep the service stopped or use an explicitly isolated recovery environment until execution is intended.

**Operational requirements are not all boot-time checks.** [`config/runtime.exs`](../config/runtime.exs) explicitly rejects missing/empty encryption keys, missing JWT environment variables, and missing or unsafe import spool paths. Other values still need correct production configuration even where that file supplies a default or does not validate them.

| Variable | Production requirement and actual validation |
|---|---|
| `DATABASE_URL` | Set the real PostgreSQL connection URL. Operationally required for the supplied deployments; runtime configuration applies it when present rather than explicitly rejecting absence. Installer and maintainer database names differ; use the installed environment, not a copied example. |
| `SECRET_KEY_BASE` | Set a high-entropy value of at least 64 bytes for Phoenix sessions. Runtime configuration applies it when present; the cookie store enforces its requirement, not a dedicated `runtime.exs` presence check. |
| `CYMPHO_ENCRYPTION_KEY` | **Exactly 32 bytes**, consumed as the raw AES-256-GCM key; no hex/base64 decoding is performed. Missing/empty fails production configuration. Exact length is checked when encrypted secret storage uses the key, not by `runtime.exs`. |
| `CYMPHO_USER_JWT_SECRET` / `CYMPHO_AGENT_JWT_SECRET` | Supply separate high-entropy signing secrets. Production uses `System.fetch_env!`, so an unset variable aborts configuration; it does not explicitly reject empty strings or enforce a minimum length. Do not use empty values. |
| `APP_HOST` | Set the bare public hostname, without scheme or path. Defaults to `localhost` if absent; that is not a usable public production default. |
| `LIVE_VIEW_SALT` | Set a per-install signing salt. Runtime configuration otherwise uses a fixed fallback; absence is not a fail-closed check. |
| `CYMPHO_TRUSTED_PROXY_IPS` | Comma-separated IP addresses or CIDRs for the immediate reverse proxy. Defaults to none; supplied workflows set `127.0.0.1,::1`. Invalid entries raise. Trust only the proxy peers that may assert HTTPS/client addresses. |
| `CYMPHO_BOOTSTRAP_SECRET` | Needed for first-owner browser setup on an empty production instance. Optional at boot, but if set must be at least 32 bytes. Without it, `/setup` is unavailable until an owner is provisioned another way. |
| `CYMPHO_RESOURCE_PROFILE` | `low`, `balanced` (default), or `throughput`; other values raise. See section 6. |
| `POOL_SIZE` | Optional positive-integer override. Defaults by profile: `5`, `10`, or `25`, respectively, when configuring `DATABASE_URL`. |
| `CYMPHO_IMPORT_SPOOL_DIR` | Required absolute persistent directory. Production rejects temporary paths and release payload paths. Use the workflow's durable `data/import-transfers` directory. |
| `CYMPHO_UPLOADS_DIR` | Set a durable directory when using local attachment storage. Not mandatory at boot: the fallback is `priv/static/uploads`, which is unsuitable for immutable releases. Both supplied workflows set a durable path. |
| `CYMPHO_LOCAL_SANDBOX_TOOL_ROOTS` | Optional colon-separated absolute directories for the Linux local CLI sandbox. Mounted read-only; use only trusted tool trees, never writable directories or workspace parents. Defaults to none. |
| `S3_BUCKET` | Optional alternative attachment backend. When set, `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` are fetched as required environment variables. The import spool is still required. |
| `CYMPHO_DASHBOARD_USER` / `CYMPHO_DASHBOARD_PASSWORD` | Optional separate instance-operator credentials for `/beam`. The route returns 404 unless both are nonblank. |
| `SENTRY_DSN` | Optional Sentry exception reporting endpoint. |

For a new installation, generate each secret independently and store it securely:

```bash
# SECRET_KEY_BASE, each JWT secret, or a first-owner bootstrap secret
mix phx.gen.secret

# CYMPHO_ENCRYPTION_KEY: 32 ASCII characters are 32 raw bytes
mix phx.gen.secret 32

# LIVE_VIEW_SALT
mix phx.gen.secret 32
```

Do not use the default-length generated secret as the AES key, and do not rotate an existing encryption key without a migration plan for stored ciphertext. The installer already seeds an admin and owner membership; it does not need browser `/setup`. `deploy.sh` does not generate `CYMPHO_BOOTSTRAP_SECRET` or seed that owner, so first-owner setup on its empty database requires deliberate provisioning.

The durable upload directory (or S3 bucket), import spool, database, and encryption key are separate recovery assets. Replacing a release must not replace or delete them.

---

## 4. Production Database Migrations

A compiled release can run migrations without Mix. Run it **as the service identity and with the service environment file**; invoking `bin/cympho eval` from an unrelated login shell supplies neither. Do not shell-source a systemd environment file.

For the fixed maintainer layout, the following follows `deploy.sh`'s transient-unit pattern. Take a database backup and do not run it concurrently with a deployment:

```bash
sudo systemd-run --wait --pipe --collect --quiet \
  --uid=cympho --gid=cympho \
  --property=EnvironmentFile=/etc/cympho.env \
  --property=PrivateTmp=true \
  --working-directory=/opt/cympho/current \
  --setenv=RELEASE_TMP=/tmp \
  /opt/cympho/current/bin/cympho eval 'Cympho.Release.migrate'
```

For an installer deployment, use the release path and `.env` path in its installed unit instead; the `/opt` and `/etc/cympho.env` paths above do not apply. `deploy.sh` already runs migrations against its new release before activating it, but only after the local agent isolation check (section 2.4) passes.

`Cympho.Release.rollback/2` is also available through release `eval`, using the same identity/environment pattern and a deliberately chosen repository/version. Review the migration's reversibility and application compatibility before using it. The deploy script's release rollback **does not reverse database migrations**.

> **Connection Budget**: Both release migration and rollback tasks use a pool size of `2`, reducing the extra database connections alongside the live app. This does not guarantee spare capacity on an already-exhausted PostgreSQL server.

---

## 5. Reverse Proxy & SSL Configuration

The supplied production workflows put Bandit on `127.0.0.1:4000` behind a TLS-terminating reverse proxy. `4329` is the development default, not their production listener. Production generates public HTTPS URLs on port 443; `HTTP_BIND_IP` can override the loopback bind in custom deployments, which need their own network isolation.

### 5.1 Proxy Configuration by Workflow

- **Installer / Caddy:** the prompted bare domain must resolve to the server before activation. `install.sh` writes `/etc/caddy/cympho.caddy` with `reverse_proxy 127.0.0.1:4000` and a managed import in `/etc/caddy/Caddyfile`. It validates the candidate and final configuration before reload. Local exact-revision readiness is checked by the installer; verify public HTTPS separately.
- **Maintainer / Nginx:** `deploy.sh --provision` manages a domain-specific site under `/etc/nginx/sites-available/`, linked from `sites-enabled`. New sites forward WebSocket upgrades and HTTPS information to port 4000, and Certbot configures TLS. Ordinary upgrades use the existing site. Both modes check local and public exact-revision readiness. The domain, DNS and certificate notes in section 5.2 describe this workflow, not a universal Cympho host.

For both workflows, `CYMPHO_TRUSTED_PROXY_IPS=127.0.0.1,::1` trusts the local proxy. Production only honors `X-Forwarded-Proto: https` from a trusted immediate peer; forwarding the header without configuring that trust is insufficient. If your proxy is elsewhere, allow only its actual addresses/CIDRs. Do not broaden trust to arbitrary clients to fix redirect loops.

### 5.2 Untrusted Runtime Previews & Maintainer DNS

With the supplied workflows, **production previews are disabled** by default. `install.sh` and `deploy.sh --provision` remove stale `PREVIEW_HOST` assignments; ordinary upgrades leave the existing environment unchanged. The runtime can accept an explicitly configured, separate preview origin in a custom deployment, but neither workflow provisions one. Never serve untrusted previews from the authenticated application origin.

**Maintainer-specific:** for the checked-in `deploy.sh` domain default, production DNS ownership requires only `cympho.llmotions.com`. Existing fixed-layout deployments are reconciled to main-only by `deploy.sh --provision`, which removes legacy `PREVIEW_HOST` settings, unlinks the legacy preview Nginx site, and reconciles the application's certificate to the chosen domain without revoking or deleting working certificates. Operators of that host can retire legacy preview DNS records after confirming nothing else uses them. Other installations use their own `APP_HOST` and DNS; this is not an installer upgrade procedure.

---

## 6. Resource Profiles & Memory Safety

`CYMPHO_RESOURCE_PROFILE` selects defaults for database/HTTP pools and runtime admission. It defaults to `balanced`; both supplied workflows generate that profile for new environments.

| Profile | Repo pool | Finch pool | Total runs | Local-process runs | Memory reserve (MB) |
|---|---:|---:|---:|---:|---:|
| `low` | 5 | 2 | 1 | 1 | 384 |
| `balanced` | 10 | 5 | 3 | 2 | 768 |
| `throughput` | 25 | 10 | CPU-derived | 4 | 1,536 |

The throughput total is twice the number of online BEAM schedulers, clamped to 4–32. These are defaults, not measurements of what a particular VPS can sustain.

1. **Total Concurrent Runs**: `CYMPHO_MAX_CONCURRENT_AGENTS` overrides the overall admission ceiling across adapters.
2. **Local Process Concurrency**: `CYMPHO_MAX_LOCAL_AGENT_RUNS` separately limits local CLI/process executions. Its default is capped by the effective total; an explicit local limit above that total is rejected.
3. **Memory Admission Threshold**: `CYMPHO_LOCAL_AGENT_MEMORY_RESERVE_MB` gates new local processes on available host/cgroup memory. This is **not a per-process memory reservation**. The default is 768 MB for `balanced`, not a universal 512 MB. All these overrides must be positive integers: **`CYMPHO_LOCAL_AGENT_MEMORY_RESERVE_MB=0` is rejected**, not a supported way to disable the gate. Memory admission is enabled in production; development/test configuration differs.
4. **Host Cgroup Compatibility**: On Linux the probe combines `/proc/meminfo` with detected cgroup limits. Hosts without a detected cgroup memory constraint use the host sample. Unavailable required memory data causes admission to fail closed, rather than ignoring a detected constraint.
5. **Pool Overrides**: `POOL_SIZE` and `CYMPHO_FINCH_POOL_SIZE` are positive-integer overrides; measure database checkout latency and host load before raising them.
6. **Unified Architecture**: Agent dispatch and supervision run directly within the BEAM supervision tree and are not a separately running Cympho service. External local CLI processes still consume their own host resources.

---

## 7. Prompt Input Budget & Context Protection

Input prompts default to **100,000 UTF-8 bytes** (configurable via `CYMPHO_PROMPT_INPUT_BUDGET_BYTES` or per-agent `input_budget_bytes`).

### Context Trimming Hierarchy
When the prompt exceeds its budget, optional sections are omitted in a deterministic order, with an omission notice. Attachments are removed first, followed by optional team/company/coordination context, then historical context and other optional sections. The exact ordered list is `Cympho.AgentPromptBudget.optional_trim_order/0` in [`lib/cympho/agent_prompt_budget.ex`](../lib/cympho/agent_prompt_budget.ex); required sections are not candidates for trimming.

### Protected Content
The following sections are **never trimmed**:
- Current task description (`## Current task - do this now`)
- Action contract and tool definitions
- The latest human review reason and change request notes

If the protected content alone exceeds the input budget, the run halts with a clear error comment before executing the adapter, avoiding wasteful token burn.

---

## 8. Database Backups & Disaster Recovery

### 8.1 Database Backup (`pg_dump`)
Schedule backups using PostgreSQL's custom archive format. This example uses the maintainer deployment's default role/database (`cympho`); the installer instead creates `cympho_user` / `cympho_prod`. Confirm the actual host, port, database and credentials in the installed environment, and use a protected backup destination writable by the backup operator.

```bash
pg_dump -Fc -h 127.0.0.1 -p 5432 -U cympho cympho > /var/backups/cympho_$(date +%Y%m%d_%H%M%S).dump
```

### 8.2 Database Restore (`pg_restore`)
Before restoring:
1. Take a current backup and stop the application service: `sudo systemctl stop cympho`. This stops the web process; it does not turn the production release into a dispatch-disabled review environment.
2. Restore a selected backup with `pg_restore --clean --if-exists` against the intended database. This is destructive: verify the destination and the backup first. Use the installed database URL's host, port, database and role, not values copied from another workflow.
3. Run the release migration command in section 4, with the service identity **and the environment file**. Adapt both release and environment paths to the installed unit; do not shell-source that file.
4. Inspect the restored data using a deliberate recovery plan, backups, and logs before starting production. `sudo systemctl start cympho` starts the normal production configuration; it is **not** a safe “review mode” or dispatch-disabled check. If you need dispatch disabled, build an explicitly isolated recovery environment with configuration that actually disables the relevant services, and keep it off the production network until verified.
5. Once the restored release and configuration are approved, start the service and validate local/public health. Expect background services and eligible dispatch to operate according to the production configuration; use the company **Pause company** or **Stop company** control only after authentication if further runtime intervention is needed.

### 8.3 Company Blueprint Exports
For portable, database-independent tenant backups, export individual company packages (`/companies/:id/export`). Note that package exports intentionally omit secret keys; restore credentials separately via the in-app secret store.

---

## 9. Incident Response Playbook

When an operational anomaly or runaway agent is detected:
1. **Stop the company runtime**: In the selected company's menu choose **Stop company** (or issue the authenticated `POST /runtime-control/stop` with the selected company's `company_id` in the body; a stale or missing ID stops nothing, so reload and check the company). This cancels queued wakes as well as active work; use **Pause company** when queued wakes should remain.
2. **Inspect run state**: Review the issue's runtime ledger and the **Step log** at `/tool-call-traces`. The trace page is not a universal event recorder: it displays persisted MCP tool calls and tool-use messages that the runner successfully extracts from a provider response; ordinary adapter output, prompts, and provider events without those shapes do not automatically become traces.
3. **Inspect BEAM metrics**: Open `/beam` with the separately configured instance-operator Basic Auth credentials. The route is 404 when `CYMPHO_DASHBOARD_USER` and `CYMPHO_DASHBOARD_PASSWORD` are not both configured; it is not a company-role screen. Use it for process mailboxes, ETS, memory, sockets, request logging, and configured telemetry metrics.
4. **Revoke credentials**: Revoke or rotate leaked provider credentials at their issuer, then update the stored values in **Settings → Keys and secrets** (`/settings/secrets`). Changing a stored secret is not provider-side revocation.
5. **Resume cautiously**: Keep the company paused until the root cause and adapter configuration are verified. **Resume agents** returns it to **Full power**; **Low power** is a separate control for an active company, not an atomic low-power resume or a dispatch-disabled recovery mode. These controls do not disable the server-wide dispatcher.

---

## 10. USD Hard Stops & Runtime Pricing

A hard stop (a budget with **Hard Stop** on) can only count spend that Cympho can price. While one applies to a run, Cympho refuses to start a runtime whose USD cost it cannot work out, so an unpriced runtime cannot bypass the limit.

### 10.1 How a run's cost is known
Every settled run records `run_metadata["accounting"]["cost_source"]`:

| Value | Meaning | Counts against the stop |
|---|---|---|
| `reported` | The runtime printed its own USD cost (Claude Code). | Yes, at that cost. |
| `priced` | The runtime reported tokens only (Codex, OpenAI chat). Cympho multiplied them by the USD-per-million-token rates set for the model the run used. | Yes. |
| `flat_rate` | The agent is on subscription or proxy billing. Tokens are counted at zero cost. | No (cost is 0). |
| `unknown` | The runtime reported no cost, and Cympho had no rates (or no tokens) to price it with. Recorded as 0. | No. |

Under a hard stop, a runtime is only started if its cost can be `reported`, `priced`, or `flat_rate`:
- **Reports a cost** (Claude Code): always allowed.
- **Reports tokens only** (Codex, OpenAI chat, the `process-codex` preset): allowed with rates for the agent's model, or flat rate.
- **Reports no usage** (Cursor, HTTP, OpenClaw, Agrenting, generic process commands): allowed only as flat rate.

### 10.2 Setting pricing: the Billing fieldset
Open the agent, then **Setup** (the `configuration` tab) and **Billing**:
- **Billing mode**: Metered (the default) or Flat rate.
- **Input, output and cached input USD per million tokens**, for the agent's current model. Set a model first; with no model the fieldset says "Set a model first".

Saving a built-in runtime profile keeps these settings. The `process-codex` and `codex-mini` profiles currently carry the **historical record** of the gpt-5.4-mini list price (input 0.75, cached input 0.075, output 4.50 USD per million tokens: OpenAI standard-tier list price, checked 2026-10-19). Treat that date and provider as part of the record; this guide does not refresh or guarantee provider pricing. Regional (data-residency) processing adds 10% according to that recorded note, so enter 1.1x these values only if your key is billed that way. If the agent signs in with a ChatGPT subscription rather than an API key, the list price over-counts; switch that agent to Flat rate.

Flat rate covers only the agent's own runtime profile. If a run falls back to another runtime profile, that runtime must be priceable itself: it reports a cost, or rates exist for its model, from the fallback profile or from the agent's own rates (the agent's win). Otherwise the fallback is skipped and the next one is tried.

### 10.3 When an issue is refused
A refused issue is not blocked. It stays in To Do, no run is created, no comment is posted, and the agent is not paused. The dispatcher retries it with a growing delay (30 seconds up to 10 minutes by default). The **Spending limit** item in the agent's and the issue's readiness list names the policy and what is missing. Once the agent can be priced (add rates or set Flat rate), or the policy is changed, the next retry starts the issue; there is nothing to unblock.

### 10.4 LLMotions smoke setup needs a billing choice
The LLMotions smoke company always runs under a USD hard stop, and Cympho does not know how your LLMotions plan bills. So `Cympho.Smoke.LLMotions.setup/1` and `mix cympho.llmotions_smoke` need an explicit choice, which they write to all four agents (CEO, CTO, engineer, QA):
- **Flat rate** (a subscription or proxy plan): `billing: :flat_rate`, or `--billing flat_rate`.
- **Metered**: `billing: %{"input_usd_per_mtok" => "0.10", "output_usd_per_mtok" => "0.40"}` (optionally `"cached_input_usd_per_mtok"`), or `--billing INPUT,OUTPUT[,CACHED_INPUT]`. Rates are USD per million tokens for the selected model.

With neither, setup stops before it creates anything and returns `{:error, :llmotions_billing_required}`. Rates with a missing input or output value, or a negative or non-numeric one, return `{:error, {:invalid_llmotions_billing, ...}}`. To recover, run it again with the option:

```bash
LLMOTIONS_API_KEY=... mix cympho.llmotions_smoke --billing flat_rate --yes
LLMOTIONS_API_KEY=... mix cympho.llmotions_smoke --billing 0.10,0.40 --yes
```

---

## 11. Upgrade Notes

### 11.1 Agents with no company can no longer use the API
Agents whose `company_id` is empty now get **HTTP 403** ("Agent is not assigned to a company") on agent API routes and MCP, and their WebSocket connections are refused. They could never run issues, so only integrations that still use an old agent key notice. No migration ships, and `agents.company_id` stays nullable. To list them (read-only):

```sql
SELECT a.id, a.name, a.adapter, max(k.last_used_at) AS last_key_use
FROM agents a
LEFT JOIN agent_api_keys k ON k.agent_id = a.id
WHERE a.company_id IS NULL
GROUP BY a.id, a.name, a.adapter;
```

For each row, either run a one-off `UPDATE agents SET company_id = '<company uuid>' WHERE id = '<agent id>'` to put the agent in the right company, or delete the agent. Nothing in the product edits an agent's company.

### 11.2 A metered Claude run killed before its cost envelope arrives records cost as unknown
Claude Code reports a run's USD cost in a single result envelope, printed when the turn finishes. If Cympho kills a metered run before that envelope arrives (an operator stop, 5 minutes of silence by default, or the max run time), the run settles as `cost_source = unknown` at 0 USD, so a hard stop does not count it. An envelope that already arrived is kept: the run settles at the cost it reported, even if the process is killed or the turn fails afterwards. `claude_code` is therefore outside the supported Overnight v1 configuration; do not rely on a USD hard stop to bound Claude Code spend yet.

### 11.3 Check the service home and upload directory before the first start

Before the first start of this release, let active work finish or pause it, and save any checkout changes you need outside the service's private temporary directory, because stopping the service empties that directory. Then, with the service stopped (`sudo systemctl stop cympho`) so nothing running as the service user can change them, review in the service home (`/opt/cympho/claude-home` for the maintainer layout) the provider file `.cld`, Git configuration (`.gitconfig`, `.config/git`) and the `.ssh` directory including `config` and `known_hosts`; earlier releases let local agent CLIs write there and the host still uses them. Restore anything unexpected from a trusted copy; do not print their contents into shared logs.

Then confirm the upload directory holds only directories and singly linked regular files.

```bash
sudo test -d /opt/cympho/data/uploads && sudo find /opt/cympho/data/uploads ! -type d ! \( -type f -links 1 \) -print
echo $?
```

Check the exit status right after (for example `echo $?`). It passes only when the upload root exists and is a directory, the command exits 0, and the scan of its contents prints nothing. Any error message, a nonzero exit (for example a missing upload root, an upload path that is not a directory, or an unreadable subdirectory) or any listed entry holds the upgrade until it is resolved and the scan passes. Keep the output private. The paths shown above are the maintainer layout's defaults (`/opt/cympho/claude-home` for the service home and `/opt/cympho/data/uploads` for the upload directory). An installation that sets a different service `HOME` or upload directory (`CYMPHO_UPLOADS_DIR`), for example an installer deployment, must inspect those configured paths instead. Confirm only those two values from the installed unit and its environment file; do not print the whole environment or environment file, which contain secrets.

---

## 12. Operations Guide Index

- [Quickstart Guide](QUICKSTART.md): Local development, seeding, and development-only review mode.
- [MCP API Reference](MCP_API_REFERENCE.md): Model Context Protocol server tools and schemas.
- [REST API Reference](REST_API.md): Comprehensive JSON API endpoint reference.
- [Scheduled Routines & Webhooks](ROUTINE_WEBHOOKS.md): Quantum cron and signed HMAC webhooks.
- [Remote Environments & Marketplace Agents](REMOTE_ENVIRONMENTS.md): Agrenting marketplace and SSH sandboxes.
- [Portable Packages](PORTABLE_PACKAGES.md): Company blueprints and resumable transfers.
- [Observability & Diagnostics](OBSERVABILITY.md): Sentry, `/beam`, tool traces, and OTLP.
- [Mobile QA Guide](MOBILE_QA.md): Mobile layout mechanics and viewport validation.
- [Resource Benchmarks](benchmarks.md): Idle agent fleet benchmarks and capacity limits.
