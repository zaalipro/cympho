# REST API Reference

Cympho exposes JSON APIs for automation and integrations alongside its LiveView UI. This guide covers selected routes, not every UI capability or a complete CRUD surface. The source of truth for available methods, paths, and authentication pipelines is [`lib/cympho_web/router.ex`](../lib/cympho_web/router.ex).

---

## 1. General Conventions & Authentication

### 1.1 Base URL & Content Type
- **Base URL**: `http://localhost:4329/api` (development) or `https://cympho.llmotions.com/api` (production)
- **Content-Type**: `application/json`
- **Accept**: `application/json`

### 1.2 Authentication Methods

#### 1. User Bearer Token (JWT)
Most REST endpoints require user authentication:
```http
Authorization: Bearer <user_jwt_token>
```
Obtain this token via `POST /api/login`. `POST /api/register` creates an account but does **not** issue a token; log in after registration.

#### 2. Agent Token / API Key
Only the following routed endpoints use agent authentication:

| Method | Path |
|---|---|
| GET | `/api/agents/:id/inbox` |
| PATCH | `/api/agents/:id/status` |
| GET | `/api/agents/:id/health` |
| GET | `/api/agents/health` |
| GET, POST | `/api/issues/:issue_id/attachments` |
| GET, DELETE | `/api/attachments/:id` |
| GET | `/api/attachments/:id/download` |
| GET | `/api/mcp/tools` |
| POST | `/api/mcp/call` |

These endpoints accept:
```http
Authorization: Bearer <agent_jwt_token>
```
or
```http
X-API-Key: <agent_api_key>
```

The two other routed agent paths are not agent-authenticated: `POST /api/agents` and `PATCH /api/agents/:id/role` require a **user JWT plus the board authorization gate**, not an agent credential. User issue creation/detail and the document/work-product routes below also require a user JWT.

An agent that belongs to no company cannot authenticate. A valid token or key for it returns **HTTP 403 Forbidden** with `{"errors": [{"detail": "Agent is not assigned to a company"}]}`, not 401. To find and repair such agents, see [Upgrade Notes](OPERATIONS.md#11-upgrade-notes) in the Operations guide.

#### 3. Webhook Authentication
Inbound webhooks use specific signing methods:
- Routine triggers (`/api/routine-triggers/:public_id/fire`): HMAC-SHA256 signature (`x-cympho-signature`, `x-cympho-timestamp`) or the legacy secret header (`x-webhook-secret`).
- GitHub webhooks (`/api/github/webhook`): GitHub HMAC signature (`X-Hub-Signature-256`).

### 1.3 Multi-Tenant Company Scoping
Cympho enforces strict multi-tenancy. For user endpoints, the active company is resolved in the following priority order:
1. `x-company-id: <company_uuid>` request header
2. `company_id` claim in the user JWT
3. User's default `company_id`
4. First company membership returned for the user

If the user is not a member of the resolved company, the API returns **HTTP 403 Forbidden**. A user with no company memberships receives HTTP 401, except on invitation acceptance. Authenticated user mutations also pass company-role checks; destructive and security-sensitive actions require stronger permissions.

### 1.4 Common Error Response Formats
User/agent authentication and many resource errors use this envelope:
```json
{
  "errors": [
    {
      "detail": "Description of the failure"
    }
  ]
}
```
Changeset validation errors commonly use:
```json
{
  "errors": {
    "title": ["can't be blank"],
    "priority": ["is invalid"]
  }
}
```

These envelopes are not universal: some controllers return a top-level `error` string. The [custom MCP tool API](MCP_API_REFERENCE.md) uses `result`, and throttling returns HTTP 429 with both top-level `error` and a nested `result`.

---

## 2. Authentication & Account APIs

### 2.1 User Login
`POST /api/login` (Public)

Authenticates user credentials and returns a signed user JWT token with company scoping.

#### Request Body
```json
{
  "user": {
    "email": "owner@cympho.local",
    "password": "password1234"
  }
}
```

#### Response (HTTP 200)
```json
{
  "data": {
    "id": "1e7cb801-b3b3-467b-99f2-ff6b42b78119",
    "email": "owner@cympho.local",
    "name": "Company Owner",
    "company_id": "8bbbb9a8-e161-460d-8889-131db2fc3796",
    "inserted_at": "2026-11-08T09:00:00Z",
    "updated_at": "2026-11-08T09:00:00Z"
  },
  "token": "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9..."
}
```

---

### 2.2 User Registration
`POST /api/register` (Public)

Registers a new user account and returns account data only, **not a JWT or signed-in session**. Production registration is invite-only by default; a valid invitation token is required. Development enables open registration. After successful registration, call `POST /api/login` to obtain a user JWT.

#### Request Body
```json
{
  "user": {
    "email": "engineer@cympho.local",
    "password": "strongPassword1234!",
    "name": "Lead Engineer"
  },
  "invite_token": "inv_9b83bfa0921c"
}
```

#### Response (HTTP 201)
```json
{
  "data": {
    "id": "2d9ab802-c1c1-477c-aa92-ee5b32a67220",
    "email": "engineer@cympho.local",
    "name": "Lead Engineer",
    "company_id": "8bbbb9a8-e161-460d-8889-131db2fc3796",
    "inserted_at": "2026-11-08T09:05:00Z",
    "updated_at": "2026-11-08T09:05:00Z"
  }
}
```

---

### 2.3 Accept Company Invitation
`POST /api/invites/:token/accept` (Authenticated)

Accepts an invitation to join an existing company.

---

## 3. Issues & Tasks API

The routes in this section require `Authorization: Bearer <user_jwt_token>` and are scoped to the current company. The top-level issue resource exposes **create and show only**: `POST /api/issues` and `GET /api/issues/:id`. There are no general REST issue index, update, or delete routes. Issue attachments use the separate agent-authenticated routes listed above.

### 3.1 Create Issue
`POST /api/issues`

Creates a new issue/task in the current company.

#### Request Body
```json
{
  "issue": {
    "title": "Migrate database pool to Ecto 3.12",
    "description": "Upgrade database pool configurations and verify transaction leak fixes.",
    "priority": "high",
    "status": "todo",
    "project_id": "3c983c21-f81d-4008-8e6f-fb94e1d1f054",
    "assigned_role": "engineer",
    "assignee_id": "c1f7a61d-3bb3-4c90-93dc-8a716c5222ef"
  }
}
```

#### Supported Issue Fields
- `title` (required, string)
- `description` (optional, string)
- `status` (`backlog`, `todo`, `in_progress`, `in_review`, `done`, `blocked`, `cancelled`)
- `priority` (`critical`, `high`, `medium`, `low`)
- `project_id` (UUID)
- `goal_id` (UUID)
- `parent_id` (UUID)
- `assignee_id` (UUID of agent)
- `assignee_user_id` (UUID of human user)
- `assigned_role` (`ceo`, `cto`, `engineer`, `product_manager`, `designer`, `qa_engineer`, etc.)
- `execution_policy_id` (UUID)
- `work_mode` (`standard`, `planning`, `ask`)
- `billing_code` (string)
- `due_on` (date)
- `github_pr_url` (URL string)
- `github_pr_number` (integer)

#### Response (HTTP 201)
```json
{
  "data": {
    "id": "e2275eb1-344c-43f1-b94d-2a13ccfc0298",
    "title": "Migrate database pool to Ecto 3.12",
    "description": "Upgrade database pool configurations...",
    "status": "todo",
    "priority": "high",
    "project_id": "3c983c21-f81d-4008-8e6f-fb94e1d1f054",
    "assignee_id": "c1f7a61d-3bb3-4c90-93dc-8a716c5222ef",
    "inserted_at": "2026-10-15T08:30:00Z",
    "updated_at": "2026-10-15T08:30:00Z"
  }
}
```

---

### 3.2 Get Issue Detail
`GET /api/issues/:id`

Retrieves an issue by ID within the authenticated company.

---

### 3.3 Manage Issue Labels
- `GET /api/issues/:issue_id/labels`: List all labels attached to an issue.
- `POST /api/issues/:issue_id/labels`: Add a label by `{"label_id": "<uuid>"}`.
- `DELETE /api/issues/:issue_id/labels/:label_id`: Remove a label.
- `PUT /api/issues/:issue_id/labels`: Replace all labels with `{"label_ids": ["<uuid>", ...]}`.

---

### 3.4 Issue Read State & Attention
- `GET /api/issues/:issue_id/read-state`: Check whether the current user has read the issue.
- `POST /api/issues/:issue_id/mark-read`: Mark an issue as read.
- `POST /api/inbox/mark-all-read`: Mark all items in the user's inbox as read.

---

### 3.5 Issue Interactions
Human-in-the-loop questions, confirmations, or task proposals attached to an issue:
- `GET /api/issues/:issue_id/interactions`: List interactions.
- `POST /api/issues/:issue_id/interactions`: Create interaction (`{"kind": "ask_user_questions", "payload": {"question": "..."}}`). Supported `kind` values: `suggest_tasks`, `ask_user_questions`, `request_confirmation`.
- `GET /api/issues/:issue_id/interactions/:id`: View interaction detail.
- `POST /api/issues/:issue_id/interactions/:id/resolve`: Resolve interaction with response payload.

---

## 4. Documents & Versioning API

Cympho attaches structured, versioned documentation to issues. Each document supports revisions, unified diffing, and rollback.

- `GET /api/issues/:issue_id/documents`: List all documents for the issue.
- `GET /api/issues/:issue_id/documents/:key`: Retrieve document by string key (e.g., `architecture_spec`).
- `PUT /api/issues/:issue_id/documents/:key`: Create or update document body (`{"title": "...", "body": "...", "format": "markdown"}`).
- `DELETE /api/issues/:issue_id/documents/:key`: Delete document.
- `GET /api/issues/:issue_id/documents/:key/revisions`: List revision history.
- `GET /api/issues/:issue_id/documents/:key/revisions/:revision_id`: View exact revision content.
- `GET /api/issues/:issue_id/documents/:key/revisions/:revision_id/diff?other_revision_id=:other_id`: Compute unified diff between two revisions.
- `POST /api/issues/:issue_id/documents/:key/rollback/:revision_id`: Rollback document content to a prior revision (gated by pending approvals).

---

## 5. Work Products API

Work products are concrete deliverables (code patches, test plans, wireframe designs, deployment manifests) generated by agents.

- `GET /api/issues/:issue_id/work-products`: List work products attached to an issue.
- `POST /api/issues/:issue_id/work-products`: Create a work product:
  ```json
  {
    "kind": "code_change",
    "title": "Database connection pool patch",
    "description": "Applies pool size clamping and timeout handling.",
    "payload": {"summary": "Clamp the database pool size and bound checkout timeouts."},
    "url": "https://github.com/org/repo/pull/42"
  }
  ```
- `GET /api/issues/:issue_id/work-products/:id`: Get work product detail.
- `PATCH /api/issues/:issue_id/work-products/:id`: Update work product metadata.
- `DELETE /api/issues/:issue_id/work-products/:id`: Delete work product.

---

## 6. Goals, Labels & Launch Items API

Project pages and settings are LiveView surfaces (`/projects`, `/projects/new`, `/projects/:id`, `/projects/:id/edit`), not a general `/api/projects` CRUD API. The router does not expose project-settings REST routes. The project workspace routes in section 8 operate on workspaces, not project CRUD.

### 6.1 Goals
- `GET /api/goals`: List company strategic goals.
- `POST /api/goals`: Create a goal (`{"goal": {"title": "Q4 Enterprise Launch", "target_date": "2026-12-31"}}`).
- `GET /api/goals/:id`: Get goal details (`id`, `title`, `description`, `status`, `priority`, `project_id`, and timestamps), not linked issue records.
- `PATCH /api/goals/:id`: Update goal attributes or status.
- `DELETE /api/goals/:id`: Delete goal.

### 6.2 Labels
- `GET /api/labels`: List company labels.
- `POST /api/labels`: Create label (`{"label": {"name": "security", "color": "#e11d48"}}`).
- `PATCH /api/labels/:id`: Update label name or color.
- `DELETE /api/labels/:id`: Delete label.

### 6.3 Launch Items
- `GET /api/launch-items`: List pre-launch checklist items.
- `POST /api/launch-items`: Create launch item.
- `PATCH /api/launch-items/:id`: Update the item title, status (`planned`, `in_progress`, `completed`), or blocked flag.
- `DELETE /api/launch-items/:id`: Delete launch item.

---

## 7. Routines & Routine Triggers API

Routines manage recurring autonomous jobs and inbound event-driven automations.

### 7.1 Routine routes (CRUD plus run actions)
- `GET /api/routines`: List company routines.
- `POST /api/routines`: Create a routine:
  ```json
  {
    "routine": {
      "name": "Nightly Security Audit",
      "description": "Audit dependencies and repository permissions.",
      "agent_id": "c1f7a61d-3bb3-4c90-93dc-8a716c5222ef",
      "project_id": "3c983c21-f81d-4008-8e6f-fb94e1d1f054"
    }
  }
  ```
- `GET /api/routines/:id`: Routine detail.
- `PATCH /api/routines/:id`: Update routine definition.
- `DELETE /api/routines/:id`: Delete routine.
- `PATCH /api/routines/:id/pause`: Pause scheduled runs.
- `PATCH /api/routines/:id/resume`: Resume scheduled runs.
- `PATCH /api/routines/:id/archive`: Archive routine.
- `POST /api/routines/:id/run`: Manually trigger an immediate run.
- `GET /api/routines/:id/runs`: View recent routine execution runs (optional `limit`).

---

### 7.2 Routine Triggers Management
- `GET /api/routines/:routine_id/triggers`: List triggers for a routine.
- `POST /api/routines/:routine_id/triggers`: Create a trigger:
  - **Cron Schedule Trigger**:
    ```json
    {
      "type": "schedule",
      "cron_expression": "0 2 * * *",
      "enabled": true
    }
    ```
  - **Replay-Safe Webhook Trigger**:
    ```json
    {
      "type": "webhook",
      "signing_mode": "hmac_sha256",
      "replay_window_seconds": 300,
      "enabled": true
    }
    ```
    Returns the secret **once** in the creation response:
    ```json
    {
      "data": {
        "id": "7ac23b81-99ee-4712-ba22-811c7ff09902",
        "public_id": "trig_sec_8a72be019",
        "signing_mode": "hmac_sha256"
      },
      "secret": "whsec_39fba0817cba...",
      "authentication": {
        "mode": "hmac_sha256",
        "signature_header": "x-cympho-signature",
        "timestamp_header": "x-cympho-timestamp"
      }
    }
    ```
- `GET /api/routines/:routine_id/triggers/:id`: Show one trigger.
- `PATCH /api/routines/:routine_id/triggers/:id`: Update a trigger's cron expression or enabled state.
- `DELETE /api/routines/:routine_id/triggers/:id`: Delete a trigger.
- `POST /api/routine-triggers/:id/rotate-secret`: Rotate the signing secret for a webhook trigger. Returns the new secret.

---

### 7.3 Webhook Firing Endpoint
`POST /api/routine-triggers/:public_id/fire` (Public, Secret-Verified)

Fires a routine trigger from an external source (GitHub Actions, monitoring alerts, custom services).

#### Headers for HMAC-SHA256 Mode
```http
POST /api/routine-triggers/trig_sec_8a72be019/fire HTTP/1.1
Content-Type: application/json
x-cympho-timestamp: 1729000000
x-cympho-signature: sha256=4f3b...
```
Signature calculation:
`HMAC-SHA256(secret, timestamp + "." + raw_body)`

#### Response (HTTP 200)
```json
{
  "message": "trigger fired",
  "issue_id": "8bbbb9a8-e161-460d-8889-131db2fc3796",
  "issue_title": "[Routine] Nightly Security Audit — Webhook trigger 2026-10-15 08:30",
  "run_id": "97ac8801-b3b3-467b-99f2-ff6b42b78119"
}
```

---

## 8. Workspaces & Runtime Services API

Workspaces manage repositories, git worktree checkouts, execution sandboxes, and runtime preview services.

### 8.1 Project Workspaces
- `GET /api/workspaces`: List company project workspaces.
- `POST /api/workspaces`: Create project workspace (`{"project_workspace": {"project_id": "...", "name": "Main Repo", "cwd": "/repo"}}`).
- `GET /api/workspaces/:id`: Show workspace detail.
- `PATCH /api/workspaces/:id`: Update project-workspace fields.
- `PATCH /api/workspaces/:id/worktree-config`: Update worktree configuration.
- `DELETE /api/workspaces/:id`: Archive the project workspace.

### 8.2 Execution Workspaces & Worktrees
- `GET /api/workspaces/:id/exec-workspaces`: List execution workspaces (isolated worktrees or remote sandboxes).
- `POST /api/workspaces/:id/exec-workspaces`: Create an execution-workspace record (this call alone does not provision a remote environment):
  ```json
  {
    "execution_workspace": {
      "name": "feat-pool-patch",
      "strategy_type": "git_worktree",
      "branch_name": "feat/pool-patch",
      "provider_type": "ssh"
    }
  }
  ```
- `GET /api/exec-workspaces/:id`: View execution workspace status.
- `PATCH /api/exec-workspaces/:id`: Update execution workspace parameters.
- `DELETE /api/exec-workspaces/:id`: Attempt provider cancellation/release and mark the execution workspace closed; the record is retained.
- `POST /api/exec-workspaces/:id/seed`: Persist the supplied `{"seed_config": {...}}` in execution-workspace metadata. This endpoint does not create or seed a filesystem worktree.
- `POST /api/exec-workspaces/:id/secrets`: Persist the supplied `{"secret_mappings": {...}}` in execution-workspace metadata. This endpoint does not resolve company secrets or inject values into a process environment; do not submit plaintext credentials.
- `GET /api/exec-workspaces/:id/default-branch`: Despite the route name, `:id` is a **project-workspace ID**. Returns that record's `default_ref`, otherwise `repo_ref`, otherwise `"main"`; it does not inspect the Git repository.

### 8.3 Runtime Services & Environment Leases
- `GET /api/exec-workspaces/:id/services`: List runtime services for an execution workspace.
- `POST /api/exec-workspaces/:id/services`: Create a stopped runtime-service record (for example, a dev web server or Phoenix server).
- `GET /api/services/:id`: Show service status, port, URL, and health fields.
- `PATCH /api/services/:id/start`: Set lifecycle status to `starting` and clear port/preview identity.
- `PATCH /api/services/:id/stop`: Set lifecycle status to `stopped` and clear port/preview identity.
- `PATCH /api/services/:id/restart`: Set lifecycle status to `starting` and clear port/preview identity.

These lifecycle handlers update service records; they do not themselves launch or terminate OS processes.

- `GET /api/exec-workspaces/:id/operations`: List workspace operations (optional `limit`).
- `POST /api/exec-workspaces/:id/leases`: Create an environment lease associated with the execution workspace. This is not a host-port allocator; port data belongs to runtime services.
- `DELETE /api/leases/:id`: Revoke an environment lease.

---

## 9. Approvals API

Governance approvals require human authorization before sensitive actions can proceed.

- `GET /api/approvals`: List company approvals, optionally filtered by `?status=pending|approved|denied|cancelled`.
- `POST /api/approvals`: Create an approval request (requires a company owner or admin role):
  ```json
  {
    "approval": {
      "type": "deploy_production",
      "requested_by_agent_id": "c1f7a61d-3bb3-4c90-93dc-8a716c5222ef",
      "payload": {"release_tag": "v1.4.0"},
      "issue_ids": ["8bbbb9a8-e161-460d-8889-131db2fc3796"]
    }
  }
  ```
- `GET /api/approvals/:id`: Get approval fields, status, payload, resolution metadata, and linked issue IDs.
- `PATCH /api/approvals/:id`: Resolve an approval (company owner, admin, or board member with a writable company role; a viewer remains read-only):
  ```json
  {
    "approval": {
      "status": "approved",
      "resolution_reason": "Changes verified in staging environment."
    }
  }
  ```
