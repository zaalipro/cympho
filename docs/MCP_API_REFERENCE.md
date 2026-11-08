# Model Context Protocol (MCP) API Reference

Cympho exposes a **custom authenticated JSON tool API with MCP-style descriptors**. The two routes are `GET /api/mcp/tools` and `POST /api/mcp/call`; there is no `/api/mcp` base endpoint. The controller accepts `tool`/`args` JSON, not a [Model Context Protocol (MCP)](https://modelcontextprotocol.io/) JSON-RPC transport. Direct compatibility with standard MCP clients is not established: use these HTTP endpoints from a custom harness, or supply a protocol bridge for clients such as Claude Code or Cursor.

---

## 1. Architecture & Security Model

The Cympho MCP server is implemented in `Cympho.Mcp.Server` (`lib/cympho/mcp/server.ex`) and exposed via `CymphoWeb.McpController` (`lib/cympho_web/controllers/mcp_controller.ex`).

### 1.1 Company Scoping
Both endpoints require an authenticated agent assigned to a company. Built-in tools take `company_id` from that agent record, not from request arguments; issue/project/agent lookups use that company scope.
- **Actor Attribution**: Built-in issue creation records the invoking agent as actor and creator; comment creation records that agent as the author.
- **Plugin Boundary**: Dynamic tools are company-scoped and grant-checked before invocation. The plugin receives the authenticated `company_id` and `agent_id` as context; its implementation remains responsible for its own data access and side effects.

### 1.2 Authentication Methods
Authentication is handled by the `CymphoWeb.Plugs.AgentAuth` plug via either of two headers:

1. **Bearer Token (JWT)**:
   ```http
   Authorization: Bearer <agent_jwt_token>
   ```
   Used for orchestrated heartbeat runs and ephemeral agent sessions.
2. **API Key**:
   ```http
   X-API-Key: <agent_api_key>
   ```
   Used for persistent, long-lived agent connections and external harnesses.

Missing, invalid, or expired credentials return HTTP 401. For example, a request without credentials returns:
```json
{
  "errors": [
    {
      "detail": "Missing authentication credentials"
    }
  ]
}
```

### 1.3 Governance & Permission Gates
Built-in query tools are accessible to an authenticated company agent. Mutations (`create_issue`, `create_issue_comment`) enforce governance gates and the agent action rate limiter:
- **Executive Default**: Agents with the `ceo` or `cto` role have default authority to create issues and comments.
- **Contextual Authority**: Agents may comment on issues they created or are currently assigned to.
- **Granular Permissions**: Other agents need an accepted permission in their agent permissions, capabilities, or scoped principal permissions. For `create_issue`, accepted names include `mcp.create_issue`, `issue.create`, `issues.create`, `task.create`, `tasks.create`, `tasks:create`, `task.assign`, `tasks.assign`, `tasks:assign`, `can_assign_tasks`, and `can_create_tasks`. For `create_issue_comment`, accepted names include `mcp.create_issue_comment`, `issue.comment`, `issues.comment`, `comments.create`, and `can_comment`.

An agent marked paused, pending approval, or terminated cannot authenticate. A credential for an agent with no company is rejected with HTTP 403.

Unauthorized mutation calls return:
```json
{
  "result": {
    "error": "Tool not authorized",
    "decision": "deny",
    "static": true,
    "success": false
  }
}
```
The mutation authorization path attempts an audit entry in `Cympho.GovernanceAuditLogs` under the `"mcp_mutation_authorize"` event. Audit persistence is best-effort.

### 1.4 Rate Limiting & Throttling
The two built-in mutations pass through `Cympho.RateLimiting.AgentActionLimiter` after authorization. When an agent exceeds action frequency limits, the server returns **HTTP 429 Too Many Requests** with top-level `error` and a nested `result` (not a bare tool result):
```json
{
  "error": "rate_limited",
  "result": {
    "error": "rate_limited",
    "success": false
  }
}
```

### 1.5 Best-Effort Tool-Call Tracing
`Cympho.Mcp.Server.call_tool/3` attempts to record completed calls, denials, and rescued exceptions for company-scoped authenticated agents in `Cympho.ToolCallTraces`. Tracing is best-effort: a trace write failure does not fail the tool call. Requests rejected before this boundary, including authentication failures and bodies missing `tool`, are not covered. This is not a guarantee that every HTTP request or every internal tool used by an agent runtime is captured.
- Traces use `trace_type: "mcp_tool_call"` and record the tool name, normalized arguments, actor/company, outcome, and error message. This boundary does not persist the full tool result.
- Before persistence, `Cympho.ToolCallTraces` redacts known secret-like field names/suffixes and recognized credential patterns. Arbitrary secrets in free text are not guaranteed to be detected; do not submit credentials as tool arguments.
- Stored traces use a per-company SHA-256 hash chain. Integrity checks can detect content/hash inconsistencies; this is not an externally anchored, tamper-proof audit log.
- Traces are inspectable in the Cympho web interface at `/tool-call-traces`.

---

## 2. Endpoints

The MCP server exposes two HTTP endpoints:

### 2.1 List Available Tools
`GET /api/mcp/tools`

Returns the list of all available tools for the calling agent: exactly 9 built-in static tools, plus any active dynamic plugin tools granted to this agent.

#### Request Headers
```http
GET /api/mcp/tools HTTP/1.1
Host: localhost:4329
Authorization: Bearer <agent_jwt_token>
```

#### Response (HTTP 200, one descriptor shown)
The full response includes all nine built-in descriptors plus granted dynamic tools.

```json
{
  "tools": [
    {
      "name": "list_issues",
      "description": "List issues with optional filtering by status, priority, assignee, assigned role, or project.",
      "inputSchema": {
        "type": "object",
        "properties": {
          "status": {
            "type": "string",
            "description": "Filter by status: backlog, todo, in_progress, in_review, done, blocked"
          },
          "priority": {
            "type": "string",
            "description": "Filter by priority: critical, high, medium, low"
          },
          "assignee_id": {
            "type": "string",
            "description": "Filter by assignee agent ID"
          },
          "assigned_role": {
            "type": "string",
            "description": "Filter by assigned role"
          },
          "project_id": {
            "type": "string",
            "description": "Filter by project ID"
          },
          "search": {
            "type": "string",
            "description": "Search in issue titles and descriptions"
          },
          "limit": {
            "type": "integer",
            "description": "Max results to return (default 20)",
            "default": 20
          }
        }
      }
    }
  ]
}
```

---

### 2.2 Invoke Tool
`POST /api/mcp/call`

Executes a specified MCP tool with provided arguments on behalf of the authenticated agent.

#### Request Headers
```http
POST /api/mcp/call HTTP/1.1
Host: localhost:4329
Content-Type: application/json
Authorization: Bearer <agent_jwt_token>
```

#### Request Body
```json
{
  "tool": "get_issue",
  "args": {
    "issue_id": "8bbbb9a8-e161-460d-8889-131db2fc3796"
  }
}
```

#### Response (HTTP 200)
```json
{
  "result": {
    "id": "8bbbb9a8-e161-460d-8889-131db2fc3796",
    "title": "Build landing page",
    "description": "Build the public website landing page.",
    "status": "todo",
    "priority": "high",
    "assignee": {
      "id": "c1f7a61d-3bb3-4c90-93dc-8a716c5222ef",
      "name": "Frontend Engineer"
    },
    "project": {
      "id": "3c983c21-f81d-4008-8e6f-fb94e1d1f054",
      "name": "Website Revamp",
      "prefix": "WEB"
    },
    "comments_count": 1,
    "comments": [
      {
        "id": "37f42cf5-ebf2-490b-9c17-9195b0aa2bc9",
        "author_type": "agent",
        "author_id": "c1f7a61d-3bb3-4c90-93dc-8a716c5222ef",
        "body": "Initial wireframes uploaded.",
        "inserted_at": "2026-10-15T08:00:00Z",
        "updated_at": "2026-10-15T08:00:00Z"
      }
    ],
    "inserted_at": "2026-10-15T07:30:00Z",
    "updated_at": "2026-10-15T08:00:00Z"
  }
}
```

---

## 3. Built-In Static Tools Reference

Cympho includes 9 built-in static tools:

| Tool | Purpose | Permissions |
|---|---|---|
| `list_issues` | Query and filter issues | Read |
| `get_issue` | Detailed issue view with recent comments | Read |
| `list_issue_comments` | Recent comments, oldest to newest within the window | Read |
| `create_issue_comment` | Post an agent comment on an issue | Write (governed) |
| `create_issue` | Create a new task/issue | Write (governed) |
| `list_projects` | List company projects and prefixes | Read |
| `list_agents` | List company agents, status, and roles | Read |
| `get_kanban_state` | Summarize kanban statuses and card counts | Read |
| `search` | Company-scoped search across issues and comments | Read |

---

### 3.1 `list_issues`
List company issues with optional status, priority, role, and text filtering.

#### Input Schema
```json
{
  "type": "object",
  "properties": {
    "status": {
      "type": "string",
      "description": "Filter by status: backlog, todo, in_progress, in_review, done, blocked"
    },
    "priority": {
      "type": "string",
      "description": "Filter by priority: critical, high, medium, low"
    },
    "assignee_id": {
      "type": "string",
      "description": "Filter by assignee agent ID"
    },
    "assigned_role": {
      "type": "string",
      "description": "Filter by assigned role"
    },
    "project_id": {
      "type": "string",
      "description": "Filter by project ID"
    },
    "search": {
      "type": "string",
      "description": "Search in issue titles and descriptions"
    },
    "limit": {
      "type": "integer",
      "description": "Max results to return (default 20)",
      "default": 20
    }
  }
}
```

#### Example Call
```json
{
  "tool": "list_issues",
  "args": {
    "status": "in_progress",
    "priority": "critical",
    "limit": 5
  }
}
```

#### Return Contract
The result contains `total`, `page`, `per_page`, and `issues`. This tool exposes `limit`, not a page selector. Each issue summary has `id`, `title`, `status`, `priority`, `assignee`, `assignee_id`, `assigned_role`, and `project`; `assignee` and `project` are name/prefix values or `null` when absent or not loaded. It does not return `project_id` or timestamps in this summary.

```json
{
  "result": {
    "total": 1,
    "page": 1,
    "per_page": 5,
    "issues": [
      {
        "id": "8bbbb9a8-e161-460d-8889-131db2fc3796",
        "title": "Resolve production database connection leak",
        "status": "in_progress",
        "priority": "critical",
        "assignee": "Backend Engineer",
        "assignee_id": "c1f7a61d-3bb3-4c90-93dc-8a716c5222ef",
        "assigned_role": "engineer",
        "project": "CORE"
      }
    ]
  }
}
```

---

### 3.2 `get_issue`
Retrieve detailed issue attributes, assignment, and the most recent 10 comments.

#### Input Schema
```json
{
  "type": "object",
  "properties": {
    "issue_id": {
      "type": "string",
      "description": "The issue ID"
    }
  },
  "required": ["issue_id"]
}
```

#### Example Call
```json
{
  "tool": "get_issue",
  "args": {
    "issue_id": "8bbbb9a8-e161-460d-8889-131db2fc3796"
  }
}
```

---

### 3.3 `list_issue_comments`
Retrieve the most recent **last N comments**, returned in chronological order within that window. `limit` defaults to **20** and is clamped to **1–100**; there is no page or offset parameter. `total` is the full comment count, not the size of the returned window.

#### Input Schema
```json
{
  "type": "object",
  "properties": {
    "issue_id": {
      "type": "string",
      "description": "The issue ID"
    },
    "limit": {
      "type": "integer",
      "description": "Max comments to return (default 20, max 100)",
      "default": 20
    }
  },
  "required": ["issue_id"]
}
```

#### Example Call
```json
{
  "tool": "list_issue_comments",
  "args": {
    "issue_id": "8bbbb9a8-e161-460d-8889-131db2fc3796",
    "limit": 10
  }
}
```

#### Return Contract
```json
{
  "result": {
    "issue_id": "8bbbb9a8-e161-460d-8889-131db2fc3796",
    "total": 1,
    "limit": 10,
    "comments": [
      {
        "id": "18cf1902-86ee-43f1-b930-cbcf6236ee3b",
        "author_type": "agent",
        "author_id": "c1f7a61d-3bb3-4c90-93dc-8a716c5222ef",
        "body": "Identified unclosed pool connections in DB adapter.",
        "inserted_at": "2026-10-15T08:15:00Z",
        "updated_at": "2026-10-15T08:15:00Z"
      }
    ]
  }
}
```

---

### 3.4 `create_issue_comment`
Post an agent comment on an issue.

#### Input Schema
```json
{
  "type": "object",
  "properties": {
    "issue_id": {
      "type": "string",
      "description": "The issue ID"
    },
    "body": {
      "type": "string",
      "description": "Comment body"
    }
  },
  "required": ["issue_id", "body"]
}
```

#### Governance Authority Check
Requires that the calling agent is:
1. CEO or CTO, OR
2. Currently assigned to the issue, OR
3. The issue's creator, OR
4. Granted comment permissions (`can_comment`, `comments.create`, `issue.comment`).

#### Return Contract
```json
{
  "result": {
    "success": true,
    "comment": {
      "id": "97adfc40-7f28-4034-8c80-cb85145b23d9",
      "author_type": "agent",
      "author_id": "c1f7a61d-3bb3-4c90-93dc-8a716c5222ef",
      "body": "Fix applied and verified in test suite.",
      "inserted_at": "2026-10-15T08:30:00Z",
      "updated_at": "2026-10-15T08:30:00Z"
    }
  }
}
```

---

### 3.5 `create_issue`
Create a new task or issue in the calling agent's company, optionally within a company project.

#### Input Schema
```json
{
  "type": "object",
  "properties": {
    "title": {
      "type": "string",
      "description": "Issue title"
    },
    "description": {
      "type": "string",
      "description": "Issue description"
    },
    "priority": {
      "type": "string",
      "description": "Priority: critical, high, medium, low",
      "default": "medium"
    },
    "project_id": {
      "type": "string",
      "description": "Project ID to create the issue in"
    },
    "assigned_role": {
      "type": "string",
      "description": "Optional role to route the issue to: ceo, cto, engineer, product_manager, designer, qa_engineer, release_engineer, researcher, marketer, content_strategist, sales_development, customer_support"
    },
    "assignee_id": {
      "type": "string",
      "description": "Optional company agent ID to assign directly. When provided with assigned_role, the role must match that agent."
    }
  },
  "required": ["title"]
}
```

#### Governance Authority Check
Requires CEO or CTO role, or explicit issue creation permission (`tasks:create`, `can_assign_tasks`, `task.create`).

#### Example Call
```json
{
  "tool": "create_issue",
  "args": {
    "title": "Implement rate limiting middleware on MCP router",
    "description": "Add token bucket rate limiter to prevent burst floods.",
    "priority": "high",
    "project_id": "3c983c21-f81d-4008-8e6f-fb94e1d1f054",
    "assigned_role": "engineer"
  }
}
```

#### Return Contract
```json
{
  "result": {
    "success": true,
    "issue": {
      "id": "e2275eb1-344c-43f1-b94d-2a13ccfc0298",
      "title": "Implement rate limiting middleware on MCP router",
      "status": "todo",
      "priority": "high",
      "assignee": null,
      "assignee_id": null,
      "assigned_role": "engineer",
      "project": null
    }
  }
}
```

---

### 3.6 `list_projects`
List company project IDs, names, and prefixes. The current result does not include issue counts.

#### Input Schema
```json
{
  "type": "object",
  "properties": {}
}
```

#### Return Contract
```json
{
  "result": [
    {
      "id": "3c983c21-f81d-4008-8e6f-fb94e1d1f054",
      "name": "Core Platform",
      "prefix": "CORE"
    }
  ]
}
```

---

### 3.7 `list_agents`
List all agents belonging to the company, optionally filtered by status (`idle`, `busy`, `paused`).

#### Input Schema
```json
{
  "type": "object",
  "properties": {
    "status": {
      "type": "string",
      "description": "Filter by agent status"
    }
  }
}
```

#### Return Contract
```json
{
  "result": [
    {
      "id": "c1f7a61d-3bb3-4c90-93dc-8a716c5222ef",
      "name": "Backend Engineer",
      "status": "idle",
      "role": "engineer"
    },
    {
      "id": "8fbb1291-a1dc-4b32-9cb1-dfa04e528a21",
      "name": "Chief Technology Officer",
      "status": "idle",
      "role": "cto"
    }
  ]
}
```

---

### 3.8 `get_kanban_state`
Retrieve issues grouped by kanban statuses (`backlog`, `todo`, `in_progress`, `in_review`, `done`, `blocked`, `cancelled`) with counts for the returned cards. The current implementation uses the issue pagination query, which caps the result at 100 issues; these are not guaranteed company-wide totals. An unknown or other-company `project_id` is ignored, leaving the result company-scoped.

#### Input Schema
```json
{
  "type": "object",
  "properties": {
    "project_id": {
      "type": "string",
      "description": "Optional project ID to filter"
    }
  }
}
```

#### Return Contract
Selected columns are shown here; the full result includes every status listed above.

```json
{
  "result": [
    {
      "status": "todo",
      "count": 1,
      "issues": [
        {
          "id": "e2275eb1-344c-43f1-b94d-2a13ccfc0298",
          "title": "Implement rate limiting middleware on MCP router",
          "status": "todo",
          "priority": "high",
          "assignee": null,
          "assignee_id": null,
          "assigned_role": "engineer",
          "project": "CORE"
        }
      ]
    },
    {
      "status": "in_progress",
      "count": 0,
      "issues": []
    }
  ]
}
```

---

### 3.9 `search`
Execute full-text search across issues and comments.

#### Input Schema
```json
{
  "type": "object",
  "properties": {
    "query": {
      "type": "string",
      "description": "Search query"
    }
  },
  "required": ["query"]
}
```

#### Return Boundary
The server delegates to `Cympho.Search.search/2`, which returns `issues` and `comments`, not projects or agents. An empty result can be represented as:

```json
{
  "result": {
    "issues": [],
    "comments": []
  }
}
```

**Current limitation:** non-empty results contain Ecto schema structs. The MCP handler forwards them without a JSON serializer for those records, so a successful non-empty HTTP response is not established by this implementation. Do not rely on the abbreviated issue/comment response shape of other tools for `search`.

---

## 4. Dynamic Plugin Tool Registry

In addition to static tools, Cympho provides an extensible plugin tool architecture:

### 4.1 Plugin Tool Registration
Plugins register custom tools via `Cympho.Mcp.ToolRegistry.register/2` or `HostServices.expose_tool/3`.
Registered tools are stored with:
- `name`: Unique tool name
- `description`: Plain-language explanation for LLM prompts
- `input_schema`: JSON Schema specifying required and optional arguments
- `plugin_id`: Owning plugin
- `company_id`: Company scope

### 4.2 Grant Authorization & Revocation
Dynamic tools are **hidden by default** (fail-closed).
- When `GET /api/mcp/tools` is called, `Cympho.Mcp.ToolRegistry.list_allowed_for_agent/2` verifies grants.
- `Cympho.Mcp.ToolGrants.authorize_call/3` returns `:allow`, `:deny`, `:pending`, or `:revoked`.
- If an administrator revokes a grant, the tool disappears immediately from the agent's `/api/mcp/tools` list and invocations fail closed.

### 4.3 Execution & Timeout Safety
Dynamic tools execute through the active plugin GenServer:
- Requests are dispatched with `{:execute_tool, tool_name, args, context}`.
- Default timeout is **30,000 ms** (`@dynamic_tool_timeout_ms`), configurable via `config :cympho, :mcp_dynamic_tool_timeout_ms`.
- If a plugin hangs or exits, the MCP server catches the exit and returns a structured error:
```json
{
  "result": {
    "dynamic": true,
    "error": "{:tool_timeout, \"custom_tool\", 30000}",
    "success": false,
    "tool": "custom_tool"
  }
}
```

---

## 5. Client Integration Examples

### 5.1 Using `curl`

#### List Tools
```bash
curl -fsS -H "Authorization: Bearer $CYMPHO_AGENT_TOKEN" \
  http://localhost:4329/api/mcp/tools
```

#### Call `list_issues`
```bash
curl -fsS -X POST http://localhost:4329/api/mcp/call \
  -H "Authorization: Bearer $CYMPHO_AGENT_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"tool": "list_issues", "args": {"status": "todo"}}'
```

### 5.2 Standard MCP Clients Need a Bridge

Do not point a standard client's `mcpServers` URL directly at `/api/mcp`: that route does not exist, and the two routes above do not implement the client's JSON-RPC lifecycle or transport.

A compatible bridge must handle the client-facing MCP transport, retrieve descriptors from `GET /api/mcp/tools`, translate tool invocations into `POST /api/mcp/call` with `tool` and `args`, and translate results/errors back to the client's protocol. Authenticate the bridge's HTTP requests with the intended company's agent credential and preserve HTTP 429 plus the nested error result. This guide does not provide or validate a bridge implementation; direct client configuration is not a supported example here.
