# Project context, feedback and Activity Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Keep task feedback out of the layout, collect useful project references without editing settings, and make Activity easier to follow and explore.

**Architecture:** Phoenix LiveView owns forms and filtered event streams. Store small, bounded files privately in the same transaction as project context metadata; never load file bytes in lists. Keep one timeline for both modes and use the existing r3 mode switch, theme tokens and reduced-motion behavior.

**Tech Stack:** Elixir, Phoenix LiveView, Ecto/PostgreSQL, HEEx, CSS, existing JavaScript.

**Spec:** The following design decisions implement the supplied screenshot and two motion references.

## Global Constraints

Keep existing authentication, company isolation, RBAC, URL navigation, keyboard shortcuts, light/dark themes and phone targets. No new dependencies, infrastructure, external uploads, automatic sharing of project data with model providers, commits or deployment. Test first with real authenticated sessions and PostgreSQL. Only Ego Lite for browser checks. Follow existing disclosure ID/open-state rules.

## Review Focus

- Several notifications must never change the scroll viewport or move sticky controls.
- A forged ID, tenant, role or stale archived project must not permit mutation or cross-project download.
- Name collisions, unusual filenames and invalid or oversized data must not corrupt a saved reference.
- Navigation and live updates must not mix projects or retain stale upload entries.
- Day boundaries, active filters, empty history, and pagination must give consistent counts and event rows in both modes.

---

### Task 1: Overlay and task feedback

**Files:** `assets/css/app.css`, `assets/css/r3.css`, `assets/js/app.js`, `lib/cympho_web/controllers/layouts/root.html.heex`, `lib/cympho_web/toast.ex`, `lib/cympho_web/live/issue_live/show.ex`, corresponding `test/cympho_web/components/mobile_shell_test.exs`, `test/cympho_web/live/issue_live_test.exs` and `test/cympho_web/live/issue_live/` cases.

**Interfaces:** `CymphoWeb.Toast.success/2` pushes `toast` to the existing queue. No new event type.

- [ ] Exercise real status changes, including `in_progress`, `todo`, and `in_review`, with `assert_push_event(view, "toast", %{type: "success", message: "Moved to In progress."})` and corresponding sentence-case labels. Assert actual persisted transition, no duplicate inline success, and retained failure cases. Replace existing structural layout expectations for scrolling with a guard against changing the scroller box; keep all unrelated assertions.
- [ ] Confirm the failures on the current app before implementation. Inspect existing JS contracts; do not add simulations or disable tests.
- [ ] Detach toast sizing from `.col` margin and sticky offsets. Keep measured lane for scroll-padding only, not layout. Keep fixed bottom right with phone safe area, click-through, text wrapping, bounded size, dedup and queue times. Use an accessible polite live region. Preserve the hook lifecycle. Make the stack compact, aligned to the end, with restrained semantic accents and reduced motion.
- [ ] Use the actual saved status and the task inspector's labels. Move small in-place success feedback for task edits (priority, work mode, title, description, assignment and removal) to the same toast system. Retain actionable inline errors and instructions and redirect flash behavior. Update corresponding integration assertions to verify push events instead of old flash text.
- [ ] Verify affected mobile and task LiveViews, syntax and assets; review diff.

### Task 2: Private project references

**Files:** `priv/repo/migrations/20261217180000_create_project_resources.exs`, `lib/cympho/projects/resource.ex`, `lib/cympho/project_resources.ex`, `lib/cympho_web/controllers/project_resource_controller.ex`, `lib/cympho_web/router.ex`, `test/cympho_web/controllers/project_resource_controller_test.exs` and database integration cases.

**Interfaces:** `Cympho.ProjectResources.list(company_id, project_id)`, `create(company_id, project_id, attrs, upload \\ nil)`, `delete(company_id, project_id, id)` returning a list for reads and `{:ok, resource}` / `{:error, changeset | reason}` for mutations. `upload` is a server-created `Plug.Upload`. `Resource` has `kind` (link, note, document, media), `name`, `key`, `description`, `url`, `body`, `filename`, `file_size`, `project_id`, timestamps and private `data`. Authenticated GET `/projects/:project_id/context/:id/download`.

- [ ] Exercise creation, listing and download through real PostgreSQL and signed-in Plug requests. Assert human-readable `production-url` for “Production URL”, a distinct short key on repeated names, invalid URLs rejected, no cross-project or cross-company reads/writes, no stale writes after archive. Test filename safety, large files and deletion. Verify RED.
- [ ] Create one reversible table with project FK cascade, project-scoped unique key (at most 24 ASCII letters/digits/hyphens, fallback and collision handling), generated entirely server-side. Scope through project/company, reject invalid IDs, never cast user-supplied foreign keys, filenames, keys or file bodies as trusted metadata. Do not change issue attachments or put context in project settings.
- [ ] Validate bounded names, descriptions and plain notes. Accept only real absolute HTTP(S) links with host and no userinfo/controls or whitespace; never fetch. Use the existing attachment size ceiling (10 MiB). Accept common image/video and broad document types including PDF, text, Markdown, JSON, Word, Excel, CSV, OpenDocument and presentations. Treat bytes as untrusted; no executable or inline content, no public storage. Keep bytes out of normal selects/logs and fetch only for scoped downloads, as an attachment with safe filename, octet-stream, private no-store and nosniff. Use the existing browser authentication and company pipeline.
- [ ] Verify round trips, private download headers and project/tenant failures. Supply the exact API and allowed upload types to the form implementer.

### Task 3: Attach menu and project shelf

**Files:** `lib/cympho_web/live/project_live/{index.html.heex,show.ex,show.html.heex,context.ex}`, `assets/css/r3-pages/planning.css`, `lib/cympho_web/live/company_rbac.ex` as needed, `test/cympho_web/live/project_context_live_test.exs`.

**Interfaces:** Task 2 APIs. Use `?attach=link|note|document|media#project-context-form` in real links on index and in-page patches on show. Scope all actions to the mounted project. Use the shared toast for successful save/removal.

- [ ] Verify RED on authenticated Attach navigation, link + description, plain text, LiveView file uploads, cancellation, errors, remount, role and archive denials.
- [ ] Put a small Attach menu in row actions and a matching affordance on show. Four icon-labelled choices: Link, Text note, Document, Media. Ensure no menu clipping or whole-row link collision. Open just the selected inline form in a Context band near the top of show, with scroll and focus. No settings detour, modal or duplicate primary shortcut. Respect `/edit` focus and ignore unsupported query values.
- [ ] Show concise name, automatic ID, description, destination or file metadata. Make text readable and links safe to open, downloads authenticated, removal confirmed. Offer drag/drop, selection, progress and cancellation; report validation beside the form. Preserve drafts on unrelated updates; reset form/uploads on cancel, successful save or changed project/kind. Only active-project writers can attach, only managers can remove, members can read; recheck on the server including forged events.
- [ ] Verify both modes, tenant and role checks, lifecycle, real downloads, and existing project + disclosure suites.

### Task 4: Activity rhythm and timeline

**Files:** `lib/cympho/activities.ex`, `lib/cympho_web/live/activity_live/{index.ex,index.html.heex}`, `assets/css/r3-pages/governance.css`, `test/cympho_web/live/activity_live_test.exs`.

**Interfaces:** Keep `#activity-list`, action and actor URL filters, cursor and one stream. Add validated `day=YYYY-MM-DD` (UTC) and reflect it in the visible filter/clear controls even in Simple mode when selected.

- [ ] Exercise RED with dated events inside and outside the company, empty days, UTC midnight, actor and action interactions, clearing a date and paginating. Preserve current command priority, audit lane actions, problem icons, actor fallback and title rendering.
- [ ] Simple stays a compact newest-first list with a quiet connected spine, task links and readable clocks. Advanced places the useful summary before the long list. A single responsive, expandable seven-day rhythm control shows real daily totals from one bounded grouped query under the same company/action/actor scope. Each day is a keyboard-operable date filter. Selecting one narrows the stream, command and lanes, not the seven-day comparison. Label UTC, selected day and zero days honestly. Provide the same values as accessible text and dates, not color only.
- [ ] Bring the command action and compact audit lanes into reach; avoid a wall of text, duplicated metrics or fake real-time state. Keep details and existing destinations reachable. Animate the opening of detail and changes to bars gently, respect reduced motion and forced colors. Keep both modes usable on a phone. No invented parent/child events or raw metadata dumps.
- [ ] Verify Activity, Simple mode, existing pagination, RBAC and disclosure invariants with PostgreSQL.
