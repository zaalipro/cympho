defmodule Cympho.AgentPromptTest do
  use Cympho.DataCase, async: false

  import Ecto.Query

  alias Cympho.{
    AgentPrompt,
    AgentActions,
    AgentPromptContract,
    Attachments,
    Agents,
    Companies,
    Issues,
    Repo,
    WorkProducts
  }

  alias Cympho.Comments
  alias Cympho.Comments.Comment
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Agents.Agent
  alias Cympho.GoalRuns
  alias Cympho.GoalRunsFixtures
  alias Cympho.Goals
  alias Cympho.Issues.Issue
  alias Cympho.Orchestrator.BacklogPlanner
  alias Cympho.Agents.RolePlaybook
  alias Cympho.GoalRuns.GoalRun

  setup do
    {:ok,
     %{
       agents: [ceo, cto, engineer | rest],
       seed_issues: seed_issues
     }} =
      Companies.create_autonomous_company(%{
        name: "Prompt Test Company #{System.unique_integer([:positive])}",
        issue_prefix: "PRMT",
        engineer_count: 1
      })

    issue = List.first(seed_issues)
    agents = [ceo, cto, engineer | rest]

    %{
      ceo: ceo,
      cto: cto,
      engineer: engineer,
      product_manager: Enum.find(agents, &(&1.role == :product_manager)),
      designer: Enum.find(agents, &(&1.role == :designer)),
      issue: issue
    }
  end

  describe "build/3 — attachment context" do
    test "includes attachment metadata and small text attachment contents", %{
      issue: issue,
      engineer: engineer
    } do
      with_upload_dir(fn upload_dir ->
        content = "Acceptance criteria from attached brief.\n- Preserve user trust."
        relative_path = Path.join(issue.id, "brief.md")
        full_path = Path.join(upload_dir, relative_path)

        File.mkdir_p!(Path.dirname(full_path))
        File.write!(full_path, content)

        {:ok, _attachment} =
          Attachments.create_attachment(%{
            filename: "brief.md",
            content_type: "text/markdown",
            file_size: byte_size(content),
            path: relative_path,
            issue_id: issue.id
          })

        prompt = AgentPrompt.build(issue, engineer.id)

        assert prompt =~ "## Issue attachments"
        assert prompt =~ "brief.md"
        assert prompt =~ "text/markdown"
        assert prompt =~ "Acceptance criteria from attached brief."
        assert prompt =~ "Preserve user trust."
      end)
    end

    @tag :tmp_dir
    test "lists an unavailable linked text attachment without inlining it", %{
      issue: issue,
      engineer: engineer,
      tmp_dir: tmp
    } do
      previous_upload_dir = Application.get_env(:cympho, :uploads_dir)
      upload_dir = Path.join(tmp, "uploads")
      File.mkdir_p!(upload_dir)
      Application.put_env(:cympho, :uploads_dir, upload_dir)

      on_exit(fn ->
        if previous_upload_dir do
          Application.put_env(:cympho, :uploads_dir, previous_upload_dir)
        else
          Application.delete_env(:cympho, :uploads_dir)
        end

        File.rm_rf!(tmp)
      end)

      content = "outside test text"
      sentinel = Path.join(tmp, "sentinel.txt")
      key = Path.join(issue.id, "linked-brief.md")
      path = Path.join(upload_dir, key)
      File.write!(sentinel, content)
      File.mkdir_p!(Path.dirname(path))
      File.ln_s!(sentinel, path)

      {:ok, _attachment} =
        Attachments.create_attachment(%{
          filename: "linked-brief.md",
          content_type: "text/markdown",
          file_size: byte_size(content),
          path: key,
          issue_id: issue.id
        })

      prompt = AgentPrompt.build(issue, engineer.id)
      assert prompt =~ "linked-brief.md"
      assert prompt =~ "Inline content: unavailable from storage: :enoent"
      refute prompt =~ content
    end

    test "inlines small image attachments as data URIs for authenticated runtimes", %{
      issue: issue,
      engineer: engineer
    } do
      with_upload_dir(fn upload_dir ->
        image_bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>
        relative_path = Path.join(issue.id, "screen.png")
        full_path = Path.join(upload_dir, relative_path)

        File.mkdir_p!(Path.dirname(full_path))
        File.write!(full_path, image_bytes)

        {:ok, _attachment} =
          Attachments.create_attachment(%{
            filename: "screen.png",
            content_type: "image/png",
            file_size: byte_size(image_bytes),
            path: relative_path,
            issue_id: issue.id
          })

        prompt = AgentPrompt.build(issue, engineer.id)

        assert prompt =~ "screen.png"
        assert prompt =~ "Inline image data URI:"
        assert prompt =~ "data:image/png;base64,#{Base.encode64(image_bytes)}"
      end)
    end

    test "does not inline oversized image attachments", %{
      issue: issue,
      engineer: engineer
    } do
      with_upload_dir(fn upload_dir ->
        image_bytes = :binary.copy(<<0>>, 70 * 1024)
        relative_path = Path.join(issue.id, "large-screen.png")
        full_path = Path.join(upload_dir, relative_path)

        File.mkdir_p!(Path.dirname(full_path))
        File.write!(full_path, image_bytes)

        {:ok, _attachment} =
          Attachments.create_attachment(%{
            filename: "large-screen.png",
            content_type: "image/png",
            file_size: byte_size(image_bytes),
            path: relative_path,
            issue_id: issue.id
          })

        prompt = AgentPrompt.build(issue, engineer.id)

        assert prompt =~ "large-screen.png"
        assert prompt =~ "not included because the image is larger than the inline image limit"
        refute prompt =~ Base.encode64(image_bytes)
      end)
    end
  end

  describe "build/3 — role playbook injection" do
    test "CEO prompt includes the CEO playbook and 'top of the org' line", %{
      issue: issue,
      ceo: ceo
    } do
      prompt = AgentPrompt.build(issue, ceo.id)

      assert prompt =~ "Your role: Chief Executive Officer (ceo)"
      assert prompt =~ "Mandate"
      assert prompt =~ "Operating loop"
      assert prompt =~ "Orient: read the goal"
      assert prompt =~ "Decide: choose the single highest-leverage next move"
      assert prompt =~ "Act: use `cympho-actions`"
      assert prompt =~ "Verify: check whether delegated children"
      assert prompt =~ "Report: leave `[owner_update]`"
      assert prompt =~ "Runtime drill"
      assert prompt =~ "Brief clarity"
      assert prompt =~ "Confirm the owner request names outcome"
      assert prompt =~ "One exit path"
      assert prompt =~ "Do not mix strategy prose with multiple competing action bundles"
      assert prompt =~ "Owner evidence"
      assert prompt =~ "Turn contract"
      assert prompt =~ "First move: Restate the business outcome"
      assert prompt =~ "choose exactly one first-turn exit"
      assert prompt =~ "Signal: [owner_update] / [handoff] / [blocked]."
      assert prompt =~ "Stop condition"
      assert prompt =~ "Stop after one durable state-changing bundle"
      assert prompt =~ "Do not keep narrating after the action bundle"
      assert prompt =~ "Owner-ready evidence"
      assert prompt =~ "Before asking the owner to accept work"
      assert prompt =~ "Name the evidence you inspected"
      assert prompt =~ "Turn ledger"
      assert prompt =~ "Evidence inspected: Name the child issues"
      assert prompt =~ "Restart context: Leave enough current state"
      assert prompt =~ "Durable signal: current state + next decision"
      assert prompt =~ "Last action receipt"
      assert prompt =~ "Role signal to preserve: [owner_update] / [handoff] / [blocked]."
      assert prompt =~ "Action taken: Name the durable action bundle"
      assert prompt =~ "Evidence/artifact: Point to the child issue"
      assert prompt =~ "Remaining risk: State the known risk"
      assert prompt =~ "Restart packet"
      assert prompt =~ "Decision made: State whether the CEO answered"
      assert prompt =~ "Resume scope: Name the child issues"
      assert prompt =~ "Signal: owner/CTO/agent next action"
      assert prompt =~ "First CEO runtime turn: produce one durable signal before you stop"
      assert prompt =~ "create 2-5 scoped child issues with acceptance criteria"
      assert prompt =~ "block_issue` the parent as waiting on delegated sub-work"
      assert prompt =~ "evidence required, verification required, owner role"
      assert prompt =~ "uses existing idle capacity before hiring"
      assert prompt =~ "Manager coordination packet"
      assert prompt =~ "compact fan-out summary"
      assert prompt =~ "child title, target role or exact agent id, dependency order"
      assert prompt =~ "estimated minutes, evidence gate, verification gate, review owner"
      assert prompt =~ "send technical planning to CTO when staffed"
      assert prompt =~ "Completion signal: Leave an owner-readable status"
      assert prompt =~ "Signal: [owner_update]."
      assert prompt =~ "You are at the top of the org"
      # CEO must NOT see submit_review as an allowed action
      assert prompt =~ "MUST NOT emit"
      assert prompt =~ "submit_review"
    end

    test "Engineer prompt includes hierarchy line pointing to CTO", %{
      issue: issue,
      engineer: engineer,
      cto: cto
    } do
      prompt = AgentPrompt.build(issue, engineer.id)

      assert prompt =~ "Your role: Software Engineer (engineer)"
      assert prompt =~ "You report to: #{cto.name}"
      assert prompt =~ "Operating loop"
      assert prompt =~ "Decide: choose the smallest complete implementation step"
      assert prompt =~ "Report: leave `[delivery]` or `[blocked]` before `submit_review`"
      assert prompt =~ "Runtime drill"
      assert prompt =~ "Scope the next action"
      assert prompt =~ "Attach evidence"
      assert prompt =~ "No completion claim without a verification line"
      assert prompt =~ "Review handoff"
      assert prompt =~ "Turn contract"
      assert prompt =~ "Evidence to produce: Attach the artifact"
      assert prompt =~ "Signal: artifact / PR / evidence."
      assert prompt =~ "Stop only after reviewable evidence exists"
      assert prompt =~ "Before submitting for review, leave an evidence packet"
      assert prompt =~ "State the exact next decision the reviewer should make"
      assert prompt =~ "Turn ledger"
      assert prompt =~ "Evidence produced: Attach or reference the artifact"
      assert prompt =~ "Durable signal: attach_work_product / set_pr_url / submit_review"
      assert prompt =~ "Restart context: Leave files or artifacts changed"
      assert prompt =~ "Last action receipt"
      assert prompt =~ "Action taken: Name the durable action bundle"
      assert prompt =~ "Verification: Name the test"
      assert prompt =~ "Signal: [delivery] or [blocked]"
      assert prompt =~ "Restart packet"
      assert prompt =~ "Delivery state: State whether the artifact is ready for review"
      assert prompt =~ "Resume scope: Name the files, artifacts, PR"
      assert prompt =~ "Signal: reviewer next action"
      assert prompt =~ "When you emit `submit_review`"
      # Engineer must be told governance actions are forbidden
      assert prompt =~ "approve_issue"
      assert prompt =~ "unauthorized_action"
    end

    test "CEO and CTO prompts surface external MCP intake requirements", %{
      issue: issue,
      ceo: ceo,
      cto: cto,
      engineer: engineer
    } do
      {:ok, issue} =
        Issues.update_issue(issue, %{
          origin_type: "mcp",
          origin_id: ceo.id,
          created_by_agent_id: ceo.id
        })

      ceo_prompt = AgentPrompt.build(issue, ceo.id)
      cto_prompt = AgentPrompt.build(issue, cto.id)
      engineer_prompt = AgentPrompt.build(issue, engineer.id)

      assert ceo_prompt =~ "## External intake"
      assert ceo_prompt =~ "created through the MCP/API intake path"
      assert ceo_prompt =~ "clear business outcome, project/goal context"
      assert cto_prompt =~ "Preserve any explicit `assigned_role` or `assignee_id` routing"
      refute engineer_prompt =~ "## External intake"
    end

    test "CEO and CTO prompts surface owner brief readiness while engineers do not", %{
      issue: issue,
      ceo: ceo,
      cto: cto,
      engineer: engineer
    } do
      {:ok, issue} =
        Issues.update_issue(issue, %{
          title: "Thin",
          description: "Do it.",
          assigned_role: "ceo",
          assignee_id: ceo.id
        })

      ceo_prompt = AgentPrompt.build(Issues.get_issue!(issue.id), ceo.id)
      cto_prompt = AgentPrompt.build(Issues.get_issue!(issue.id), cto.id)
      engineer_prompt = AgentPrompt.build(Issues.get_issue!(issue.id), engineer.id)

      assert ceo_prompt =~ "Owner brief readiness"
      assert ceo_prompt =~ "Needs more detail (0/6 signals)."
      assert ceo_prompt =~ "[missing] Outcome"
      assert ceo_prompt =~ "[missing] Context"
      assert ceo_prompt =~ "[missing] Risk/constraint"
      assert ceo_prompt =~ "do not create broad child work from a weak brief"
      assert ceo_prompt =~ "block_issue"
      assert ceo_prompt =~ "Brief repair scaffold:"
      assert ceo_prompt =~ "Goal: <the business outcome the owner wants>"

      assert ceo_prompt =~
               "Missing signals: Outcome, Context, Risk/constraint, Done signal, First CEO signal, Evidence."

      assert cto_prompt =~ "Owner brief readiness"
      assert cto_prompt =~ "do not route vague execution to engineers"
      assert cto_prompt =~ "Brief repair scaffold:"

      refute engineer_prompt =~ "Owner brief readiness"
    end

    test "CEO prompt marks complete owner briefs ready for the first-turn contract", %{
      issue: issue,
      ceo: ceo
    } do
      {:ok, issue} =
        Issues.update_issue(issue, %{
          title: "Improve onboarding activation",
          description: """
          Goal: improve onboarding activation.
          Context: setup drops after project creation.
          Constraints / risks: must not slow first project creation.
          Definition of done: CEO creates a plan or handoff with acceptance criteria.
          CEO first output (`[owner_update]`, `[handoff]`, or `[blocked]`): handoff if execution is needed.
          Evidence to inspect after the run: scoped child issues and verification notes.
          """,
          assigned_role: "ceo",
          assignee_id: ceo.id
        })

      prompt = AgentPrompt.build(Issues.get_issue!(issue.id), ceo.id)

      assert prompt =~ "Owner brief readiness"
      assert prompt =~ "Ready for CEO launch (6/6 signals)."
      assert prompt =~ "[ok] Outcome"
      assert prompt =~ "[ok] Risk/constraint"
      assert prompt =~ "[ok] Evidence"
      assert prompt =~ "proceed with the first-turn contract"
      assert prompt =~ "scoped child issues with acceptance criteria"
    end

    test "business-function prompt has real playbook and artifact delivery contract", %{
      issue: issue,
      ceo: ceo
    } do
      {:ok, marketer} =
        Agents.create_agent(%{
          name: "Growth Marketer",
          role: :marketer,
          status: :idle,
          parent_id: ceo.id,
          company_id: ceo.company_id
        })

      prompt = AgentPrompt.build(issue, marketer.id)

      assert prompt =~ "Your role: Marketer (marketer)"
      assert prompt =~ "Own demand generation and market positioning"
      assert prompt =~ "campaign plans"
      assert prompt =~ "Allowed actions for your role (Marketer)"
      assert prompt =~ "Produce reviewable business artifacts"
      assert prompt =~ "Marketer artifact"
      assert prompt =~ "attach_work_product"
      assert prompt =~ "[delivery] What happened:"
      assert prompt =~ "thin escalation reasons are rejected"
      refute prompt =~ "Pull request contract"
      refute prompt =~ "Branch name must include the issue id"
    end

    test "CTO prompt lists direct reports", %{issue: issue, cto: cto, engineer: engineer} do
      prompt = AgentPrompt.build(issue, cto.id)

      assert prompt =~ "Your role: Chief Technology Officer (cto)"
      assert prompt =~ "Your direct reports: #{engineer.name}"
      assert prompt =~ "thin directives are rejected"
      assert prompt =~ "The server rejects thin engineering children"
      assert prompt =~ "`acceptance_criteria`: list of observable conditions"
      assert prompt =~ "`evidence_required`: PR/work product/test evidence"
      assert prompt =~ "`verification_required`: exact test command"
      assert prompt =~ "`definition_of_done`: final state required"
      assert prompt =~ "`risks`: constraints or edge cases"
      assert prompt =~ "First move: Decide whether this turn should split work"
      assert prompt =~ "Signal: [handoff] / [review] / [blocked]."
      assert prompt =~ "Role signal to preserve: [review] / [handoff] / [blocked]."
    end

    test "CTO prompt names existing eligible engineers before hiring", %{
      issue: issue,
      cto: cto,
      engineer: engineer
    } do
      prompt = AgentPrompt.build(issue, cto.id)

      assert prompt =~ "## Team status"

      assert prompt =~
               "Staffing rule: use an eligible idle candidate already listed here before hiring."

      assert prompt =~
               "If an eligible idle name appears for a role, do not spawn that role in this turn"

      assert prompt =~ "Split technical work across engineer, QA, and release lanes"
      assert prompt =~ "copying the full `id:` UUID into `delegate.to_agent_id`"
      assert prompt =~ "Manager coordination packet"
      assert prompt =~ "compact fan-out summary"
      assert prompt =~ "child title, target role or exact agent id, dependency order"
      assert prompt =~ "first file/artifact/test area to inspect"
      assert prompt =~ "Split packet"
      assert prompt =~ "estimated size, and review order"
      assert prompt =~ "Reuse named idle delivery capacity before spawning new engineers"

      assert prompt =~ "use `spawn_agent` only when the required role is absent, at capacity"
      assert prompt =~ "- engineer: 1 available agents (1 idle, 0 working) — 0 active assignments"

      assert prompt =~
               "eligible idle: #{engineer.name} (id: #{engineer.id}, load: 0/1)"

      assert prompt =~
               "- qa_engineer: 0 available agents (0 idle, 0 working) — 0 active assignments"

      assert prompt =~
               "- release_engineer: 0 available agents (0 idle, 0 working) — 0 active assignments"

      assert prompt =~ "no usable agents in role; spawn only if the work truly belongs here"
    end

    test "CEO prompt names the CTO and core delegation lanes before hiring", %{
      issue: issue,
      ceo: ceo,
      cto: cto,
      engineer: engineer
    } do
      prompt = AgentPrompt.build(issue, ceo.id)

      assert prompt =~ "## Team status"
      assert prompt =~ "Route technical planning through CTO when staffed"
      assert prompt =~ "route product criteria to Product Manager"

      assert prompt =~
               "Cympho assigns the Process Codex runtime profile (`process-codex`) by default"

      refute prompt =~ "prefer `adapter: \"codex\"`"

      assert prompt =~
               "If an eligible idle name appears for a role, do not spawn that role in this turn"

      assert prompt =~ "copying the full `id:` UUID into `delegate.to_agent_id`"
      assert prompt =~ "- cto: 1 available agents (1 idle, 0 working) — 0 active assignments"

      assert prompt =~
               "eligible idle: #{cto.name} (id: #{cto.id}, load: 0/2)"

      assert prompt =~ "- engineer: 1 available agents (1 idle, 0 working) — 0 active assignments"

      assert prompt =~
               "eligible idle: #{engineer.name} (id: #{engineer.id}, load: 0/1)"

      assert prompt =~
               "- qa_engineer: 0 available agents (0 idle, 0 working) — 0 active assignments"

      assert prompt =~ "spawn only if the work truly belongs here"
    end

    test "CTO prompt calls out saturated existing engineers before spawn_agent", %{
      issue: issue,
      cto: cto,
      engineer: engineer
    } do
      {:ok, engineer} = Agents.update_agent(engineer, %{max_concurrent_jobs: 1})

      {:ok, _active} =
        Issues.create_issue(%{
          title: "Engineer capacity probe",
          description: "Consumes the only engineer slot.",
          status: :in_progress,
          priority: :medium,
          company_id: engineer.company_id,
          assignee_id: engineer.id,
          assigned_role: "engineer"
        })

      prompt = AgentPrompt.build(issue, cto.id)

      assert prompt =~ "- engineer: 1 available agents (1 idle, 0 working) — 1 active assignments"

      assert prompt =~
               "no repo-capable idle candidate; spawn a repo-capable engineer or configure an existing delivery agent before creating implementation work"

      assert prompt =~ "### When to use `spawn_agent`"
      assert prompt =~ "when engineering capacity is exhausted"
      assert prompt =~ "omit `adapter` unless you have a specific repo-capable runtime reason"

      assert prompt =~
               "Cympho assigns the Process Codex runtime profile (`process-codex`) by default"

      refute prompt =~ "prefer `adapter: \"codex\"`"
    end

    test "CTO prompt does not list text-only engineers as eligible delivery capacity", %{
      issue: issue,
      cto: cto,
      engineer: engineer
    } do
      {:ok, engineer} = Agents.update_agent(engineer, %{adapter: :openai_chat})

      prompt = AgentPrompt.build(issue, cto.id)

      assert prompt =~ "- engineer: 1 available agents (1 idle, 0 working) — 0 active assignments"

      refute prompt =~
               "eligible idle: #{engineer.name} (id: #{engineer.id}, load: 0/1)"

      assert prompt =~
               "no repo-capable idle candidate; spawn a repo-capable engineer or configure an existing delivery agent before creating implementation work"
    end
  end

  describe "build/3 — company operating context" do
    test "includes company description as a durable operating brief", %{
      issue: issue,
      ceo: ceo
    } do
      company = Companies.get_company!(issue.company_id)

      {:ok, _company} =
        Companies.update_company(company, %{
          description:
            "Build reliable autonomous-company operations for owners who need clear evidence, not mystery automation."
        })

      prompt = AgentPrompt.build(Issues.get_issue!(issue.id), ceo.id)

      assert prompt =~ "## Company operating brief"
      assert prompt =~ "Treat this as durable company context"

      assert prompt =~
               "Build reliable autonomous-company operations for owners who need clear evidence"
    end

    test "prefers explicit operating brief config and does not leak arbitrary config keys", %{
      issue: issue,
      ceo: ceo
    } do
      company = Companies.get_company!(issue.company_id)

      {:ok, _company} =
        Companies.execute_company_update(company, %{
          description: "Fallback description should not win.",
          governance_config: %{
            "operating_brief" =>
              "Serve the current owner mission, preserve dissent, and keep every runtime action auditable.",
            "do_not_prompt" => "SHOULD_NOT_LEAK"
          }
        })

      prompt = AgentPrompt.build(Issues.get_issue!(issue.id), ceo.id)

      assert prompt =~
               "Serve the current owner mission, preserve dissent, and keep every runtime action auditable."

      refute prompt =~ "Fallback description should not win"
      refute prompt =~ "SHOULD_NOT_LEAK"
    end
  end

  describe "build/3 — custom instruction files" do
    test "includes DB-managed additional instruction files in agent context", %{
      issue: issue,
      engineer: engineer
    } do
      {:ok, engineer} =
        Agents.update_agent(engineer, %{
          instructions: "Entry instructions: always leave a complete delivery packet."
        })

      {:ok, _file} =
        Cympho.Agents.InstructionFiles.create(
          engineer,
          "STYLE.md",
          "Prefer terse owner-facing summaries. Name verification evidence explicitly."
        )

      prompt = AgentPrompt.build(issue, engineer.id)

      assert prompt =~ "Entry instructions: always leave a complete delivery packet."
      assert prompt =~ "### Additional instruction files"
      assert prompt =~ "#### STYLE.md"

      assert prompt =~
               "Prefer terse owner-facing summaries. Name verification evidence explicitly."
    end
  end

  describe "build/3 — per-role action contract" do
    test "starts with a current task block before role playbooks", %{
      issue: issue,
      engineer: engineer
    } do
      {:ok, issue} =
        Issues.update_issue(issue, %{
          title: "Ship the explicit task contract",
          description: "Use this issue description as the primary objective.",
          assigned_role: "engineer"
        })

      prompt = AgentPrompt.build(issue, engineer.id)

      assert prompt =~ "## Current task - do this now"
      assert prompt =~ "Use this issue description as the primary objective."

      assert prompt =~
               "Role playbooks and company-specific overrides below are supporting constraints"

      assert String.starts_with?(prompt, "## Current task - do this now")

      {task_position, _} = :binary.match(prompt, "## Current task - do this now")
      {agent_position, _} = :binary.match(prompt, "Agent:")

      assert task_position < agent_position
    end

    test "engineer's action contract hides governance actions", %{
      issue: issue,
      engineer: engineer
    } do
      prompt = AgentPrompt.build(issue, engineer.id)

      # The engineer's allowed-actions section should mention submit_review
      # but NOT approve_issue/request_changes/block_issue as allowed
      assert prompt =~ "Allowed actions for your role (engineer)"
      assert prompt =~ "submit_review"
    end

    test "CTO review guidance requires the rework role and canonical repository verification", %{
      issue: issue,
      cto: cto
    } do
      prompt = AgentPrompt.build(issue, cto.id)

      assert prompt =~ "`request_changes` requires `role` and `reason`"
      assert prompt =~ "delivery/rework owner receiving the issue, never the reviewer"
      assert prompt =~ "inspect the repository's lockfile and package manager"
      assert prompt =~ "run the repository's canonical check or CI-equivalent command"
      assert prompt =~ "name the exact command and failure"
    end

    test "action contract requires owner-facing comment updates", %{
      issue: issue,
      engineer: engineer
    } do
      prompt = AgentPrompt.build(issue, engineer.id)

      assert prompt =~
               "Every response that advances, reviews, blocks, delegates, or completes work MUST include a `comment` action"

      assert prompt =~ "[owner_update]"
      assert prompt =~ "[delivery]"
      assert prompt =~ "What happened"
      assert prompt =~ "Current state"
      assert prompt =~ "Next decision"
      assert prompt =~ "owner-facing execution record"
      assert prompt =~ "Split conservatively"
      assert prompt =~ "excessive active sub-issues"
      assert prompt =~ "Role completion contract"
      assert prompt =~ "Completion contract status"
      assert prompt =~ "Engineer / delivery owner"
      assert prompt =~ "Before `submit_review`, add `[delivery] What happened:"
      assert prompt =~ "Every completion or blocked handoff must include a tagged `comment`"
      assert prompt =~ "Files changed"
      assert prompt =~ "Verification"
      assert prompt =~ "Risks"
      assert prompt =~ "[blocked] Cause:"
      assert prompt =~ "Attempted fix"
      assert prompt =~ "Needs:"
      assert prompt =~ "Thin `block_issue` reasons are rejected"
      assert prompt =~ "the server validates `block_issue.reason` directly"
      assert prompt =~ "thin escalation reasons are rejected"
      assert prompt =~ "Pull request contract"
      assert prompt =~ "Branch name must include the issue id"
      assert prompt =~ "PR title must include the issue id"
      assert prompt =~ "Task List"
      assert prompt =~ "Validation"
      assert prompt =~ "GitHub checkboxes"
      assert prompt =~ "set_pr_url"
      assert prompt =~ "code_change"
      assert prompt =~ "Treat your final response summary as run memory"
      assert prompt =~ "Avoid vague endings"
      assert prompt =~ "`attach_work_product` has a strict schema"

      assert prompt =~
               "Valid `kind` values are `code_change`, `document`, `url`, `artifact`, or `other`"

      assert prompt =~ "for strategy plans/specs, use `document`"
      assert prompt =~ "If you include `payload`, it must be a JSON object"
      assert prompt =~ "payload.text"
      assert prompt =~ "Do not use `name` or `content` keys for work products"
      assert prompt =~ "A run is incomplete if the current issue remains `in_progress`"
      assert prompt =~ "Waiting for delegated sub-issues"
    end

    test "CEO and CTO prompts spell out their completion contracts", %{
      issue: issue,
      ceo: ceo,
      cto: cto
    } do
      ceo_prompt = AgentPrompt.build(issue, ceo.id)
      cto_prompt = AgentPrompt.build(issue, cto.id)

      assert ceo_prompt =~ "owner-visible business update"
      assert ceo_prompt =~ "add `[owner_update] What happened:"
      assert ceo_prompt =~ "Business status: shipped/not shipped"
      assert ceo_prompt =~ "ready for owner signoff"
      assert ceo_prompt =~ "Owner decision needed"
      assert ceo_prompt =~ "Restart packet"
      assert ceo_prompt =~ "owner acceptance is required"
      assert ceo_prompt =~ "not `shipped`"
      assert ceo_prompt =~ "owner requests a revision"
      assert ceo_prompt =~ "do not repeat the prior update"
      assert ceo_prompt =~ "Manager fan-out must be machine-routable"
      assert ceo_prompt =~ "exact `assigned_role` or `assignee_id`"
      assert ceo_prompt =~ "copy the exact UUID"
      assert ceo_prompt =~ "do not invent assignee names"
      assert ceo_prompt =~ "thin directives are rejected"
      assert ceo_prompt =~ "`reassign` / `force_handoff` / `unblock`"
      assert ceo_prompt =~ "thin recovery directives are rejected"
      assert ceo_prompt =~ "Thin review feedback is rejected"
      assert ceo_prompt =~ "`Evidence inspected:`"
      assert ceo_prompt =~ "`Required changes:` bullets"
      assert ceo_prompt =~ "The server rejects thin delivery children"
      assert ceo_prompt =~ "`acceptance_criteria`: string or list"
      assert ceo_prompt =~ "`evidence_required`: string or list"
      assert ceo_prompt =~ "`verification_required`: string or list"
      assert ceo_prompt =~ "`definition_of_done`: string or list"
      assert ceo_prompt =~ "`risks`: string or list"
      assert cto_prompt =~ "technical decomposition and review"
      assert cto_prompt =~ "leave `[review] Verdict:"
      assert cto_prompt =~ "Technical fan-out must be machine-routable"
      assert cto_prompt =~ "first file/artifact/test area"
      assert cto_prompt =~ "create_issue / approve_issue / request_changes / block_issue"
      assert cto_prompt =~ "Completion signal: Leave the technical verdict"
      assert cto_prompt =~ "Signal: [review] / [handoff]."
      assert cto_prompt =~ "Gaps"
      assert cto_prompt =~ "Follow-up issues"
      assert cto_prompt =~ "Verification"
      assert cto_prompt =~ "Evidence inspected"
      assert cto_prompt =~ "Restart packet"
      assert cto_prompt =~ "text-only runtime delivery"
      assert cto_prompt =~ "A `create_issue`-only response is incomplete"
      assert cto_prompt =~ "Do not approve from agent claims alone"
      assert cto_prompt =~ "`reassign` / `force_handoff` / `unblock`"
      assert cto_prompt =~ "thin recovery directives are rejected"
      assert cto_prompt =~ "Thin review feedback is rejected"
      assert cto_prompt =~ "`request_changes.reason`"
      assert cto_prompt =~ "`force_fix_pr.reason`"
      assert cto_prompt =~ "do not \"just implement\" it even when it is tiny"
      assert cto_prompt =~ "thin escalation reasons are rejected"
      assert ceo_prompt =~ "Evidence inspected"
    end

    test "stalled-work wakes give supervisors status-specific recovery guidance", %{
      issue: issue,
      cto: cto
    } do
      prompt =
        AgentPrompt.build(issue, cto.id,
          wake_context:
            {"issue_stalled_in_progress",
             %{
               "stuck_status" => "in_review",
               "stale_minutes" => 90,
               "assignee_id" => cto.id
             }}
        )

      assert prompt =~ "If stuck status is `:in_review`"
      assert prompt =~ "approve_issue"
      assert prompt =~ "request_changes"
      assert prompt =~ "Use `intervene` only when the review owner/lane is wrong"
      assert prompt =~ "If stuck status is `:in_progress` or `:blocked`"
      assert prompt =~ "Do not just `comment` and exit"
      assert prompt =~ "`reassign` / `force_handoff` / `unblock`"
      assert prompt =~ "thin recovery directives are rejected"
    end

    test "runtime fallback wakes explain the retry context", %{issue: issue, engineer: engineer} do
      prompt =
        AgentPrompt.build(issue, engineer.id,
          wake_context: {"runtime_fallback", %{"attempts" => 1}}
        )

      assert prompt =~ "Wake reason: `runtime_fallback`"
      assert prompt =~ "automatic runtime fallback attempt"
      assert prompt =~ "provider quota/rate-limit"
      assert prompt =~ "exact restart packet needed"
    end

    test "runtime retry wakes explain the no-work retry context", %{
      issue: issue,
      engineer: engineer
    } do
      prompt =
        AgentPrompt.build(issue, engineer.id, wake_context: {"runtime_retry", %{"attempts" => 1}})

      assert prompt =~ "Wake reason: `runtime_retry`"
      assert prompt =~ "bounded same-runtime retry"
      assert prompt =~ "no-output, malformed-output, or zero-progress timeout"
      assert prompt =~ "avoid repeating the empty/malformed/no-progress pattern"
      assert prompt =~ "exact restart packet needed"
    end

    test "comment mention wakes tell the agent to answer the mentioned comment", %{
      issue: issue,
      engineer: engineer
    } do
      prompt =
        AgentPrompt.build(issue, engineer.id,
          wake_context: {"issue_comment_mentioned", %{"comment_id" => "comment-123"}}
        )

      assert prompt =~ "Wake reason: `issue_comment_mentioned`"
      assert prompt =~ "explicitly mentioned in a comment"
      assert prompt =~ "comment-123"

      assert prompt =~
               "Do not ignore this wake just because the issue is assigned to someone else"
    end

    test "comment wakes pin the triggering comment body above recent history", %{
      issue: issue,
      engineer: engineer
    } do
      {:ok, older_comment} =
        Comments.create_comment(%{
          body: "Older context that should not be mistaken for the trigger.",
          author_type: "user",
          author_id: "owner",
          issue_id: issue.id
        })

      {:ok, triggering_comment} =
        Comments.create_comment(%{
          body: "@#{engineer.name} please answer this exact scope question.",
          author_type: "user",
          author_id: "owner",
          issue_id: issue.id
        })

      prompt =
        AgentPrompt.build(issue, engineer.id,
          wake_context: {"issue_comment_mentioned", %{"comment_id" => triggering_comment.id}}
        )

      assert prompt =~ "## Triggering comment - answer this"
      assert prompt =~ "Comment ID: #{triggering_comment.id}"
      assert prompt =~ "@#{engineer.name} please answer this exact scope question."
      assert prompt =~ "treat this exact comment as the reason you are running now"
      assert prompt =~ "Recent comments"
      assert prompt =~ older_comment.body

      {trigger_position, _} = :binary.match(prompt, "## Triggering comment - answer this")
      {history_position, _} = :binary.match(prompt, "### Recent comments")

      assert trigger_position < history_position
    end

    test "comment wakes expose missing triggering comment ids instead of pretending context exists",
         %{issue: issue, engineer: engineer} do
      missing_id = Ecto.UUID.generate()

      prompt =
        AgentPrompt.build(issue, engineer.id,
          wake_context: {"issue_commented", %{"comment_id" => missing_id}}
        )

      assert prompt =~ "## Triggering comment - unavailable"
      assert prompt =~ "Comment ID: #{missing_id}"
      assert prompt =~ "could not be loaded for this issue"
    end

    test "comment wakes use wake metadata body when the triggering comment row is unavailable",
         %{issue: issue, engineer: engineer} do
      missing_id = Ecto.UUID.generate()

      prompt =
        AgentPrompt.build(issue, engineer.id,
          wake_context:
            {"issue_commented",
             %{
               "comment_id" => missing_id,
               "comment_body" => "Please verify the pricing screen before CTO synthesis.",
               "comment_author_type" => "user",
               "comment_author_id" => "owner-1"
             }}
        )

      assert prompt =~ "## Triggering comment - answer this"
      assert prompt =~ "Comment ID: #{missing_id}"
      assert prompt =~ "Author: user:owner-1"
      assert prompt =~ "Source: wake metadata"
      assert prompt =~ "Please verify the pricing screen before CTO synthesis."
      refute prompt =~ "could not be loaded for this issue"
    end

    test "CEO prompt surfaces owner revision requests from the latest comments", %{
      issue: issue,
      ceo: ceo
    } do
      base_time =
        DateTime.utc_now()
        |> DateTime.add(-120, :second)
        |> DateTime.truncate(:second)

      for index <- 1..12 do
        padded_index = index |> Integer.to_string() |> String.pad_leading(2, "0")

        {:ok, comment} =
          Comments.create_comment(%{
            body: "[delivery] filler #{padded_index}",
            author_type: "agent",
            author_id: ceo.id,
            issue_id: issue.id
          })

        timestamp = DateTime.add(base_time, index, :second)

        Repo.update_all(
          from(c in Comment, where: c.id == ^comment.id),
          set: [inserted_at: timestamp, updated_at: timestamp]
        )
      end

      {:ok, revision} =
        Comments.create_comment(%{
          body:
            "[review] Verdict: changes requested. What happened: owner reopened the CEO verification update for revision. Evidence inspected: CEO owner update and owner revision request. Verification: owner spotted a missing business decision. Gaps: revised CEO owner update required. Follow-up issues: none. Next decision: CEO revises the owner update. Restart packet: CEO should inspect the owner revision request and missing business decision before revising.",
          author_type: "user",
          author_id: "owner-user",
          issue_id: issue.id
        })

      revision_time = DateTime.add(base_time, 120, :second)

      Repo.update_all(
        from(c in Comment, where: c.id == ^revision.id),
        set: [inserted_at: revision_time, updated_at: revision_time]
      )

      prompt = AgentPrompt.build(Issues.get_issue!(issue.id), ceo.id)

      assert prompt =~ "Owner revision request"
      assert prompt =~ "focused CEO revision"
      assert prompt =~ "Do not repeat the previous owner update unchanged"
      assert prompt =~ "owner reopened the CEO verification update for revision"
      assert prompt =~ "[delivery] filler 12"
      refute prompt =~ "[delivery] filler 01"
    end

    test "per-role examples produce summary fields consumed by the issue digest", %{
      issue: issue,
      ceo: ceo,
      cto: cto,
      engineer: engineer,
      product_manager: product_manager,
      designer: designer
    } do
      ceo_prompt = AgentPrompt.build(issue, ceo.id)
      cto_prompt = AgentPrompt.build(issue, cto.id)
      engineer_prompt = AgentPrompt.build(issue, engineer.id)

      assert ceo_prompt =~ "Business status: not shipped yet"
      assert ceo_prompt =~ "Owner decision needed: none"
      assert cto_prompt =~ "Evidence/artifact: scoped child issue and definition of done"
      assert cto_prompt =~ "Review order: implementation before release"

      for prompt <- [
            engineer_prompt,
            AgentPrompt.build(issue, product_manager.id),
            AgentPrompt.build(issue, designer.id)
          ] do
        assert prompt =~ "Files changed:"
        assert prompt =~ "Verification:"
        assert prompt =~ "Risks:"
        assert prompt =~ "Current state:"
        assert prompt =~ "Next decision:"
      end
    end

    test "CEO's action contract calls out submit_review as forbidden", %{
      issue: issue,
      ceo: ceo
    } do
      prompt = AgentPrompt.build(issue, ceo.id)

      assert prompt =~ "Allowed actions for your role (CEO)"
      # The forbidden list explicitly mentions submit_review
      assert prompt =~ "submit_review"
      assert prompt =~ "no_supervisor_to_review"
    end

    test "CEO's action example does not demonstrate forbidden submit_review", %{
      issue: issue,
      ceo: ceo
    } do
      prompt = AgentPrompt.build(issue, ceo.id)
      [_before_example, example] = String.split(prompt, "### JSON shape and example", parts: 2)

      refute example =~ ~s("type": "submit_review")
      assert example =~ ~s("role": "product_manager")
      assert example =~ ~s("role": "cto")
      assert example =~ ~s("acceptance_criteria")
      assert example =~ ~s("evidence_required")
      assert example =~ ~s("verification_required")
      assert example =~ ~s("definition_of_done")
      assert example =~ ~s("risks")
      assert example =~ ~s("estimated_minutes")
      assert example =~ ~s("type": "block_issue")
      assert example =~ "waiting for delegated product and CTO sub-issues"
      assert example =~ "\\nAttempted fix:"
      assert example =~ "\\nNeeds:"
      assert example =~ "\\nCurrent state:"
      assert example =~ "\\nNext decision:"
      assert example =~ "\\nRestart packet:"
      assert example =~ "[owner_update]"
      assert example =~ "Restart packet"
    end

    test "CTO's create_issue example demonstrates a full engineer delivery packet", %{
      issue: issue,
      cto: cto
    } do
      prompt = AgentPrompt.build(issue, cto.id)
      [_before_example, example] = String.split(prompt, "### JSON shape and example", parts: 2)

      assert example =~ ~s("type": "create_issue")
      assert example =~ ~s("role": "engineer")
      assert example =~ ~s("acceptance_criteria")
      assert example =~ ~s("dependencies")
      assert example =~ ~s("evidence_required")
      assert example =~ ~s("verification_required")
      assert example =~ ~s("definition_of_done")
      assert example =~ ~s("risks")
      assert example =~ ~s("estimated_minutes")
      assert example =~ ~s("type": "block_issue")
      assert example =~ ~s("reason": "[blocked] Cause:)
      assert example =~ "\\nAttempted fix:"
      assert example =~ "\\nNeeds:"
      assert example =~ "\\nCurrent state:"
      assert example =~ "\\nNext decision:"
      assert example =~ "\\nRestart packet:"
      assert example =~ "manual browser reload check"
      assert example =~ "[handoff]"
      assert example =~ "Restart packet"
    end

    test "product and design examples demonstrate owner-facing comments", %{
      issue: issue,
      product_manager: product_manager,
      designer: designer
    } do
      for agent <- [product_manager, designer] do
        prompt = AgentPrompt.build(issue, agent.id)
        [_before_example, example] = String.split(prompt, "### JSON shape and example", parts: 2)

        assert example =~ ~s("type": "comment")
        assert example =~ "Evidence produced"
        assert example =~ "Restart packet"
      end
    end
  end

  describe "prompt contract preview" do
    test "builds role-specific required templates" do
      engineer = AgentPromptContract.build(:engineer)
      cto = AgentPromptContract.build(:cto)
      ceo = AgentPromptContract.build(:ceo)

      assert engineer.status == :good
      assert engineer.required_template =~ "[delivery]"
      assert engineer.required_template =~ "Files changed"
      assert engineer.required_template =~ "Evidence produced"
      assert engineer.required_template =~ "Risks"
      assert engineer.required_template =~ "Restart packet"
      assert Enum.any?(engineer.snippets, &(&1.tag == "[blocked]"))

      assert cto.required_template =~ "[review]"
      assert cto.required_template =~ "Verdict"
      assert cto.required_template =~ "Evidence inspected"
      assert cto.required_template =~ "Follow-up issues"
      assert cto.required_template =~ "Restart packet"

      assert ceo.required_template =~ "[owner_update]"
      assert ceo.required_template =~ "Business status"
      assert ceo.required_template =~ "Evidence inspected"
      assert ceo.required_template =~ "Owner decision needed"
      assert ceo.required_template =~ "Restart packet"
    end

    test "only the hands-off planning contract omits the manager fan-out instruction" do
      bullet = "- Manager fan-out must be machine-routable:"
      ordinary = AgentPromptContract.prompt_block(:ceo, hands_off: true)
      planning = AgentPromptContract.prompt_block(:ceo, hands_off: true, planning_task: true)

      assert AgentPromptContract.prompt_block(:ceo) =~ bullet
      assert ordinary =~ bullet
      refute planning =~ bullet
      refute planning =~ "needs an exact `assigned_role` or `assignee_id`"
    end

    test "flags weak and conflicting custom overrides" do
      weak = AgentPromptContract.build(:engineer, "Do good work.")
      conflict = AgentPromptContract.build(:engineer, "Skip comments and no tests.")

      assert weak.status == :weak
      assert weak.summary =~ "custom overrides do not reinforce"

      assert conflict.status == :attention
      assert Enum.any?(conflict.checks, &(&1.status == :attention))
    end
  end

  describe "build/3 — issue history" do
    test "prompt includes digest quality gaps before review", %{
      issue: issue,
      engineer: engineer
    } do
      prompt = AgentPrompt.build(issue, engineer.id)

      assert prompt =~ "Digest quality checklist"
      assert prompt =~ "Current owner digest:"
      assert prompt =~ "Evidence coverage:"
      assert prompt =~ "[missing] Agent completion note"
      assert prompt =~ "[missing] Work product"
      assert prompt =~ "need attention before submit_review"
      assert prompt =~ "`attach_work_product`"
    end

    test "prompt marks digest quality ready when evidence is complete", %{
      engineer: engineer
    } do
      {:ok, project} =
        Cympho.Projects.create_project(%{
          name: "Prompt PR project",
          prefix: "PPR",
          company_id: engineer.company_id,
          repo_url: "https://github.com/acme/app"
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Evidence-ready prompt issue",
          description: "Implement and verify the thing.",
          status: :in_review,
          priority: :medium,
          company_id: engineer.company_id,
          project_id: project.id,
          github_pr_url: "https://github.com/acme/app/pull/42"
        })

      {:ok, _comment} =
        Comments.create_comment(%{
          body:
            "[delivery] What happened: implemented the change and attached the work product. Files changed: implementation files. Evidence produced: code-change work product and PR link. Verification: focused test passed. Risks: none known. Current state: ready for review. Next decision: CTO reviews. Restart packet: CTO should inspect the work product, PR link, and focused test output before deciding.",
          author_type: "agent",
          author_id: engineer.id,
          issue_id: issue.id
        })

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.insert!(%Run{
        agent_id: engineer.id,
        issue_id: issue.id,
        status: "completed",
        adapter: "codex",
        continuation_summary: "Focused tests passed.",
        inserted_at: now,
        completed_at: now
      })

      {:ok, _work_product} =
        WorkProducts.create_work_product(%{
          issue_id: issue.id,
          created_by_agent_id: engineer.id,
          kind: "code_change",
          title: "Evidence-ready implementation",
          description: "Code change with tests and PR link."
        })

      prompt = AgentPrompt.build(Issues.get_issue!(issue.id), engineer.id)

      assert prompt =~ "Digest quality checklist"
      assert prompt =~ "No digest gaps are currently blocking review"
      assert prompt =~ "[ok] Agent completion note"
      assert prompt =~ "[ok] Work product"
      assert prompt =~ "[ok] Code reference"
    end

    test "prompt excludes the current runtime run from active-run blockers", %{
      engineer: engineer
    } do
      {:ok, issue} =
        Issues.create_issue(%{
          title: "Current run prompt issue",
          description: "Implement and verify the thing.",
          status: :in_progress,
          priority: :medium
        })

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.insert!(%Run{
        agent_id: engineer.id,
        issue_id: issue.id,
        status: "completed",
        adapter: "openai_chat",
        continuation_summary: "Previous runtime passed.",
        inserted_at: now,
        completed_at: now
      })

      current_run =
        Repo.insert!(%Run{
          agent_id: engineer.id,
          issue_id: issue.id,
          status: "running",
          adapter: "openai_chat",
          inserted_at: now,
          started_at: now,
          last_heartbeat_at: now
        })

      prompt =
        AgentPrompt.build(Issues.get_issue!(issue.id), engineer.id,
          runtime_context: %Cympho.RuntimeContext{
            run_id: current_run.id,
            issue_id: issue.id,
            agent_id: engineer.id,
            adapter: :openai_chat,
            adapter_config: %{},
            cwd: "/tmp/cympho/test",
            env: %{
              "CYMPHO_RUN_ID" => current_run.id,
              "CYMPHO_ISSUE_ID" => issue.id,
              "CYMPHO_AGENT_ID" => engineer.id,
              "CYMPHO_WORKSPACE" => "/tmp/cympho/test",
              "AGENT_HOME" => "/tmp/cympho/test"
            }
          }
        )

      assert prompt =~ "Current run note: this run is the turn you are executing now."
      assert prompt =~ "Workspace rule: the adapter cwd, `CYMPHO_WORKSPACE`, and `AGENT_HOME`"
      assert prompt =~ "Runtime env contract:"
      assert prompt =~ "CYMPHO_RUN_ID=set"
      assert prompt =~ "CYMPHO_WORKSPACE=set"
      assert prompt =~ "Adapter capability: OpenAI-compatible chat"
      assert prompt =~ "cannot edit files, run tests, create branches, open real PRs"

      assert prompt =~
               "do not emit `submit_review`, `attach_work_product` with kind `code_change`"

      assert prompt =~ "Delegate with a full agent UUID"
      assert prompt =~ "[ok] Runtime verification"
      refute prompt =~ "still active"
    end

    test "Codex runtime guidance rejects host-side workspace paths", %{
      issue: issue,
      engineer: engineer
    } do
      prompt =
        AgentPrompt.build(issue, engineer.id,
          runtime_context: %Cympho.RuntimeContext{
            issue_id: issue.id,
            agent_id: engineer.id,
            adapter: Cympho.Adapters.CodexAdapter,
            adapter_config: %{},
            cwd: "/workspace",
            env: %{
              "CYMPHO_WORKSPACE" => "/workspace",
              "AGENT_HOME" => "/workspace"
            }
          }
        )

      assert prompt =~ "`/workspace` is the only usable working-tree path"
      assert prompt =~ "Host-side paths such as `/tmp/...`"
      assert prompt =~ "current cwd or `$CYMPHO_WORKSPACE`"
    end

    test "prompt includes recent comments and sub-issues", %{
      issue: issue,
      ceo: ceo,
      cto: cto,
      engineer: engineer
    } do
      # Create a sub-issue and add a comment so the history block has something
      assert {:ok, %{results: [%{issue_id: child_id}]}} =
               AgentActions.execute(issue, cto, [
                 %{
                   "type" => "create_issue",
                   "title" => "Visible sub-task",
                   "role" => "engineer",
                   "acceptance_criteria" => "The visible sub-task appears in issue history.",
                   "evidence_required" =>
                     "Child issue and parent comment are visible in the prompt.",
                   "verification_required" => "Build the prompt and inspect the history block.",
                   "definition_of_done" => "Prompt includes recent comments and sub-issues."
                 }
               ])

      assert {:ok, _} =
               AgentActions.execute(issue, ceo, [
                 %{"type" => "comment", "body" => "Reminder to track sub-issue"}
               ])

      # Reload — agent_actions ran in a transaction; the child is now visible.
      reloaded = Issues.get_issue!(issue.id)
      prompt = AgentPrompt.build(reloaded, engineer.id)

      assert prompt =~ "Recent issue history"
      assert prompt =~ "Recent comments"
      assert prompt =~ "Reminder to track sub-issue"
      assert prompt =~ "Sub-issues"
      assert prompt =~ "Visible sub-task"
      _ = child_id
    end

    test "prompt without a parent issue omits the siblings section", %{
      issue: issue,
      ceo: ceo
    } do
      prompt = AgentPrompt.build(issue, ceo.id)
      refute prompt =~ "Sibling issues"
    end

    test "engineer prompt surfaces `[pr-review]` feedback across many rounds", %{
      issue: issue,
      engineer: engineer
    } do
      # Drop in a flood of routine + delivery comments so the 10-comment
      # history window rolls over, then drop the review tag at the end.
      for n <- 1..12 do
        {:ok, _} =
          Comments.create_comment(%{
            body: "noise comment ##{n}",
            author_type: "agent",
            author_id: engineer.id,
            issue_id: issue.id
          })
      end

      # Two `[review]`-tagged comments from across two cycles.
      {:ok, _} =
        Comments.create_comment(%{
          body: "[review] Coverage gap in lib/foo.ex — add tests for the retry path.",
          author_type: "system",
          author_id: "00000000-0000-0000-0000-000000000000",
          issue_id: issue.id
        })

      {:ok, _} =
        Comments.create_comment(%{
          body: "[review] Still needs a null guard on the new caller path.",
          author_type: "system",
          author_id: "00000000-0000-0000-0000-000000000000",
          issue_id: issue.id
        })

      prompt = AgentPrompt.build(issue, engineer.id)

      assert prompt =~ "Open review feedback"
      assert prompt =~ "Coverage gap in lib/foo.ex"
      assert prompt =~ "Still needs a null guard"
    end

    test "open review feedback block is hidden for CEO/CTO", %{
      issue: issue,
      cto: cto,
      ceo: ceo
    } do
      {:ok, _} =
        Comments.create_comment(%{
          body: "[review] Some review feedback for the engineer.",
          author_type: "system",
          author_id: "00000000-0000-0000-0000-000000000000",
          issue_id: issue.id
        })

      refute AgentPrompt.build(issue, ceo.id) =~ "Open review feedback"
      refute AgentPrompt.build(issue, cto.id) =~ "Open review feedback"
    end
  end

  describe "build/3 — backward compatibility" do
    test "build with nil agent omits the agent block but still renders issue context", %{
      issue: issue
    } do
      prompt = AgentPrompt.build(issue, nil)

      refute prompt =~ "Your role:"
      assert prompt =~ "Issue ID:"
      assert prompt =~ issue.title
    end
  end

  describe "build/3 — hands-off planning task" do
    setup do
      %{company: company, goal: goal, ceo: ceo} = GoalRunsFixtures.mission_company!()

      {:ok, planning} =
        Issues.create_issue(%{
          title: "Mission Planning",
          description: "Hands-off planning task.",
          status: :todo,
          priority: "high",
          company_id: company.id,
          goal_id: goal.id,
          assignee_id: ceo.id,
          assigned_role: "ceo",
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning}
    end

    test "the run's planning task gets the goal block and the run variant of the mission_idle preamble",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      run =
        GoalRunsFixtures.goal_run!(company, goal, %{
          planning_issue_id: planning.id,
          cycle_count: 3,
          max_agents: 6
        })

      initiative =
        GoalRunsFixtures.goal_task!(company, goal, %{title: "Launch the referral program"})

      blocked =
        GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Wire the billing webhooks",
          status: :blocked
        })

      _old_blocked_planning =
        GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Old blocked planning task",
          status: :blocked,
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      previous_run_work =
        GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Finished before this run",
          status: :done,
          completed_at: DateTime.add(run.started_at, -1, :second)
        })

      {:ok, other_goal} = Goals.create_goal(%{company_id: company.id, title: "Another goal"})

      GoalRunsFixtures.goal_task!(company, other_goal, %{
        title: "Blocked under another goal",
        status: :blocked
      })

      sections =
        AgentPrompt.build_sections(planning, ceo.id,
          wake_context: {"mission_idle", %{"company_id" => company.id}}
        )

      assert [:work_mode, :goal_run, :wake_context] ==
               Enum.filter(
                 Enum.map(sections, & &1.id),
                 &(&1 in [:work_mode, :goal_run, :wake_context])
               )

      assert %{id: :goal_run, type: :protected, category: "goal_run"} =
               goal_section = Enum.find(sections, &(&1.id == :goal_run))

      wake_section = Enum.find(sections, &(&1.id == :wake_context))

      assert String.starts_with?(goal_section.content, "## Hands-off goal\n")

      assert goal_section.content =~
               "\nGoal id: #{goal.id}\nGoal: #{goal.title}\nSuccess criteria:\n"

      assert goal_section.content =~
               "#{previous_run_work.identifier} · Finished before this run · done"

      refute goal_section.content =~ "Old blocked planning task"
      refute goal_section.content =~ "Blocked under another goal"

      # A wake passed as the stored struct gets the same run preamble as the tuple form.
      stored_wake = %Cympho.Wakes.AgentWake{
        reason: "mission_idle",
        metadata: %{"company_id" => company.id}
      }

      assert Enum.find(
               AgentPrompt.build_sections(planning, ceo.id, wake_context: stored_wake),
               &(&1.id == :wake_context)
             ).content == wake_section.content

      for content <- [goal_section.content, wake_section.content] do
        text = String.replace(content, ~r/\s+/, " ")
        assert text =~ "once the success criteria are met and no work under the goal is moving:"
        assert text =~ "nothing in todo, in progress or in review,"
        assert text =~ "and no blocked task that is about to resume."
        assert text =~ "This Mission Planning task does not count."
        assert text =~ "Backlog work and blocked work that is not about to resume may remain."

        assert text =~
                 "`evidence` must name, by its identifier, at least one task under this goal,"

        assert text =~ "other than a Mission Planning task, that was finished during this run."
      end

      assert String.replace(goal_section.content, ~r/\s+/, " ") =~
               "Exits on this task: `seed_mission_issues` with this goal id for new work, or `complete_goal` with this goal id"

      assert wake_section.content =~ "1. `seed_mission_issues` with the run's `goal_id`"
      assert wake_section.content =~ "2. `complete_goal` with the run's `goal_id`"
      assert wake_section.content =~ "Pair either exit with an `[owner_update]` comment"
      assert wake_section.content =~ "Send it alone, with only `comment` actions beside it."
      refute wake_section.content =~ "at most a `comment`"
      refute goal_section.content =~ "`block_issue`"
      refute wake_section.content =~ "`block_issue`"

      prompt =
        AgentPrompt.build(planning, ceo.id,
          wake_context: {"mission_idle", %{"company_id" => company.id}}
        )

      assert prompt =~ "## Hands-off goal"

      assert prompt =~
               "This company runs one goal hands-off. Standard tasks under this goal must not wait for owner review, answers or approval. The run stops at the first limit, or when you complete the goal."

      refute prompt =~ "No owner reviews, answers or approves anything under it."
      assert prompt =~ "Goal id: #{goal.id}"
      assert prompt =~ "Goal: #{goal.title}"
      assert prompt =~ "Stops on: #{Calendar.strftime(run.stop_on, "%a %d %b %Y, %H:%M UTC")}"
      assert prompt =~ "Planning cycles so far: 3"
      assert prompt =~ "Agents: #{GoalRuns.seats_filled(company.id)} of 6 seats filled"

      # mission_company! creates 5 onboarding :todo issues under goal; this test adds
      # 1 :todo (initiative), 1 :blocked (blocked), 1 :done (previous_run_work).
      # Planning tasks (origin_type: "backlog_planner") are excluded from the counts.
      assert prompt =~
               "Work under this goal: 6 todo · 0 in progress · 0 in review · 1 blocked · 0 backlog · 1 done · 0 cancelled"

      assert prompt =~
               "\n- #{initiative.identifier} · Launch the referral program · todo · unassigned\n"

      assert prompt =~
               "Blocked:\n- #{blocked.identifier} · Wire the billing webhooks\n\nExits on this task:"

      assert prompt =~ "exactly one of two exits"
      assert prompt =~ "`complete_goal` with the run's `goal_id`"
      refute prompt =~ "via the goals API the company UI surfaces"
    end

    test "runtime retry and fallback keep the planning exits and ordinary wake guidance",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      task =
        GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: ceo.id, assigned_role: "ceo"})

      wake_block = fn issue, reason ->
        AgentPrompt.build_sections(issue, ceo.id, wake_context: {reason, %{"attempts" => 2}})
        |> Enum.find(&(&1.id == :wake_context))
        |> Map.fetch!(:content)
      end

      baseline =
        Map.new(["runtime_retry", "runtime_fallback"], fn reason ->
          {reason, wake_block.(task, reason)}
        end)

      planning_commented_baseline = wake_block.(planning, "issue_commented")

      GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})

      assert wake_block.(planning, "issue_commented") == planning_commented_baseline
      assert planning_commented_baseline =~ "A new comment was added to this issue"

      for reason <- ["runtime_retry", "runtime_fallback"] do
        preamble = wake_block.(planning, reason)
        assert preamble =~ "Wake reason: `#{reason}`."
        assert preamble =~ "runtime recovery attempt"
        assert preamble =~ "an earlier attempt may already have seeded work"
        assert preamble =~ "`seed_mission_issues` or `complete_goal`"
        refute preamble =~ "`block_issue`"

        text = String.replace(preamble, ~r/\s+/, " ")
        assert text =~ "once the success criteria are met and no work under the goal is moving:"
        assert text =~ "nothing in todo, in progress or in review,"
        assert text =~ "and no blocked task that is about to resume."
        assert text =~ "This Mission Planning task does not count."
        assert text =~ "Backlog work and blocked work that is not about to resume may remain."

        assert text =~
                 "`evidence` must name, by its identifier, at least one task under this goal,"

        assert text =~ "other than a Mission Planning task, that was finished during this run."

        assert wake_block.(task, reason) == baseline[reason]
        assert baseline[reason] =~ "emit `block_issue`"
      end
    end

    test "every planning completion rule puts the blocked-task sentence directly after the exemption",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})

      exemption = "This Mission Planning task does not count."
      pair = exemption <> " A task blocked only by it still counts."

      for wake_context <- [
            {"mission_idle", %{"company_id" => company.id}},
            {"runtime_retry", %{"attempts" => 2}},
            {"runtime_fallback", %{"attempts" => 2}}
          ] do
        prompt = AgentPrompt.build(planning, ceo.id, wake_context: wake_context)
        goal_block = prompt_section(prompt, "## Hands-off goal") |> normalize_prompt_text()

        assert goal_block =~ pair
        refute String.replace(normalize_prompt_text(prompt), pair, "") =~ exemption
      end
    end

    test "success criteria are cut at 2,000 characters",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})

      {:ok, goal} = Goals.update_goal(goal, %{description: nil})
      assert AgentPrompt.build(planning, ceo.id) =~ "Success criteria:\n(none written)"

      {:ok, _goal} = Goals.update_goal(goal, %{description: String.duplicate("x", 2_500)})

      prompt = AgentPrompt.build(planning, ceo.id)

      assert prompt =~ String.duplicate("x", 2_000) <> "\n...[cut]"
      refute prompt =~ String.duplicate("x", 2_001)
    end

    test "caps recent initiatives at 8 and blocked tasks at 5",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})
      base = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(-60, :second)

      for j <- 1..6 do
        blocked =
          GoalRunsFixtures.goal_task!(company, goal, %{title: "Blocked #{j}", status: :blocked})

        ts = DateTime.add(base, j, :second)

        Repo.update_all(from(iss in Issue, where: iss.id == ^blocked.id),
          set: [inserted_at: DateTime.add(base, -j, :second), updated_at: ts]
        )
      end

      for i <- 1..9 do
        init = GoalRunsFixtures.goal_task!(company, goal, %{title: "Initiative #{i}"})
        ts = DateTime.add(base, 10 + i, :second)

        Repo.update_all(from(iss in Issue, where: iss.id == ^init.id),
          set: [inserted_at: ts, updated_at: DateTime.add(base, 30 - i, :second)]
        )
      end

      prompt = AgentPrompt.build(planning, ceo.id)

      [_, rest] = String.split(prompt, "\nNewest initiatives:\n", parts: 2)
      [initiatives_section, rest] = String.split(rest, "\n\nBlocked:\n", parts: 2)
      [blocked_section, _] = String.split(rest, "\n\nExits on this task:", parts: 2)

      assert length(String.split(initiatives_section, "\n", trim: true)) == 8
      assert initiatives_section =~ "Initiative 9"
      refute initiatives_section =~ "Initiative 1"

      assert length(String.split(blocked_section, "\n", trim: true)) == 5
      assert blocked_section =~ "Blocked 6"
      refute blocked_section =~ "Blocked 1"

      long_init =
        GoalRunsFixtures.goal_task!(company, goal, %{title: String.duplicate("a", 150)})

      long_blocked =
        GoalRunsFixtures.goal_task!(company, goal, %{
          title: String.duplicate("b", 150),
          status: :blocked
        })

      long_prompt = AgentPrompt.build(planning, ceo.id)

      assert long_prompt =~ "- #{long_init.identifier} · #{String.duplicate("a", 100)} · "
      refute long_prompt =~ String.duplicate("a", 101)
      assert long_prompt =~ "- #{long_blocked.identifier} · #{String.duplicate("b", 100)}\n"
      refute long_prompt =~ String.duplicate("b", 101)
    end

    test "a legacy planning task keeps today's mission_idle preamble while a run is running",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})
      {:ok, legacy} = BacklogPlanner.ensure_planning_issue(company.id, ceo)
      assert is_nil(legacy.goal_id)

      prompt =
        AgentPrompt.build(legacy, ceo.id,
          wake_context: {"mission_idle", %{"active_missions" => 1}}
        )

      assert prompt =~ "via the goals API the company UI surfaces"
      refute prompt =~ "## Hands-off goal"
    end

    test "other goal tasks carry no goal block",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      run = GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})

      task =
        GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: ceo.id, assigned_role: "ceo"})

      decoy =
        GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Old Mission Planning",
          work_mode: :standard,
          assignee_id: ceo.id,
          assigned_role: "ceo",
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      refute decoy.id == run.planning_issue_id
      opts = [wake_context: {"mission_idle", %{"company_id" => company.id}}]

      for issue <- [task, decoy] do
        sections = AgentPrompt.build_sections(issue, ceo.id, opts)
        refute Enum.any?(sections, &(&1.id == :goal_run))
        preamble = Enum.find(sections, &(&1.id == :wake_context)).content
        refute preamble =~ "exactly one of two exits"
        refute AgentPrompt.build(issue, ceo.id, opts) =~ "## Hands-off goal"
      end

      pointed_prompt = AgentPrompt.build(planning, ceo.id, opts)
      assert pointed_prompt =~ "## Hands-off goal"
      assert pointed_prompt =~ "exactly one of two exits"
      assert pointed_prompt =~ "\n- #{task.identifier} · #{task.title} · todo · #{ceo.name}\n"
    end

    test "a running run with no planning task yet gives no goal block",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      run = GoalRunsFixtures.goal_run!(company, goal)
      assert is_nil(run.planning_issue_id)

      sections =
        AgentPrompt.build_sections(planning, ceo.id,
          wake_context: {"mission_idle", %{"company_id" => company.id}}
        )

      refute Enum.any?(sections, &(&1.id == :goal_run))
      refute Enum.find(sections, &(&1.id == :wake_context)).content =~ "exactly one of two exits"
    end

    test "the run's planning task in ask or planning work mode gets no goal block or run preamble",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})
      opts = [wake_context: {"mission_idle", %{"company_id" => company.id}}]

      Enum.reduce([:ask, :planning], planning, fn mode, current ->
        {:ok, updated} = Issues.set_work_mode(current, mode)
        sections = AgentPrompt.build_sections(updated, ceo.id, opts)
        refute Enum.any?(sections, &(&1.id == :goal_run))
        preamble = Enum.find(sections, &(&1.id == :wake_context)).content
        refute preamble =~ "exactly one of two exits"
        updated
      end)
    end

    test "a paused run gives no goal block and keeps the legacy mission_idle preamble",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      GoalRunsFixtures.goal_run!(company, goal, %{
        planning_issue_id: planning.id,
        status: :paused,
        paused_at: now
      })

      opts = [wake_context: {"mission_idle", %{"company_id" => company.id}}]
      sections = AgentPrompt.build_sections(planning, ceo.id, opts)
      refute Enum.any?(sections, &(&1.id == :goal_run))
      preamble = Enum.find(sections, &(&1.id == :wake_context)).content
      assert preamble =~ "via the goals API the company UI surfaces"
      refute preamble =~ "exactly one of two exits"
    end

    test "an unusable CEO (pending approval or terminated) gets neither goal block nor run preamble",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})
      ceo_id = ceo.id
      assert {:ok, %Agent{id: ^ceo_id}} = GoalRuns.ceo(company.id)

      for {status, governance_status} <- [
            {:idle, "pending_approval"},
            {:terminated, "approved"},
            {:idle, "terminated"},
            {:pending_approval, "active"}
          ] do
        Repo.update_all(from(a in Agent, where: a.id == ^ceo.id),
          set: [status: status, governance_status: governance_status]
        )

        assert {:error, :not_found} = GoalRuns.ceo(company.id)

        prompt =
          AgentPrompt.build(planning, ceo.id,
            wake_context: {"mission_idle", %{"company_id" => company.id}}
          )

        refute prompt =~ "## Hands-off goal"
        refute prompt =~ "exactly one of two exits"
      end
    end

    test "only the selected usable CEO gets the goal block and run preamble",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})

      second_ceo =
        %Agent{}
        |> Agent.changeset(%{
          name: "Second CEO",
          role: :ceo,
          status: :idle,
          governance_status: "active",
          company_id: company.id
        })
        |> Repo.insert!()

      base = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.update_all(from(a in Agent, where: a.id == ^ceo.id),
        set: [inserted_at: DateTime.add(base, -10, :second)]
      )

      Repo.update_all(from(a in Agent, where: a.id == ^second_ceo.id),
        set: [inserted_at: base]
      )

      ceo_id = ceo.id
      assert {:ok, %Agent{id: ^ceo_id}} = GoalRuns.ceo(company.id)
      opts = [wake_context: {"mission_idle", %{"company_id" => company.id}}]

      selected_prompt = AgentPrompt.build(planning, ceo.id, opts)
      assert selected_prompt =~ "## Hands-off goal"
      assert selected_prompt =~ "exactly one of two exits"

      second_prompt = AgentPrompt.build(planning, second_ceo.id, opts)
      refute second_prompt =~ "## Hands-off goal"
      refute second_prompt =~ "exactly one of two exits"
    end
  end

  describe "build/3 — hands-off sign-off swaps" do
    setup do
      %{company: company, goal: goal, ceo: ceo, cto: cto} = GoalRunsFixtures.mission_company!()

      task =
        GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Ship the pricing page",
          description: "Short.",
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      %{run_company: company, run_goal: goal, run_ceo: ceo, run_cto: cto, run_task: task}
    end

    test "the no-run CEO prompt is byte-identical to the frozen f80bc185 baseline" do
      baseline_path = Path.expand("../fixtures/goal_runs/no_run_ceo_prompt.txt", __DIR__)
      baseline = File.read!(baseline_path)
      current = build_baseline_no_run_prompt()

      assert current == baseline

      # Prove a changed legacy wait sentence breaks exact byte equality.
      mutated = String.replace(current, "waiting on owner signoff", "waiting on auto approval")
      refute mutated == baseline
    end

    test "CTO and Ask/Plan instruction sections match the frozen f80bc185 bytes" do
      %{company: company, goal: goal, ceo: ceo, task: task} = baseline_prompt_fixture()

      cto =
        %Agent{}
        |> Agent.changeset(%{
          company_id: company.id,
          name: "Baseline CTO",
          role: :cto,
          status: :idle,
          instructions: RolePlaybook.starter_overrides(:cto)
        })
        |> Repo.insert!()

      path = Path.expand("../fixtures/goal_runs/no_run_instruction_sections.json", __DIR__)
      frozen_sections = path |> File.read!() |> Jason.decode!()

      variants = [
        {"cto", task, cto},
        {"ask", %{task | work_mode: :ask}, ceo},
        {"planning", %{task | work_mode: :planning}, ceo}
      ]

      for running? <- [false, true] do
        if running?, do: GoalRunsFixtures.goal_run!(company, goal)

        for {variant, issue, agent} <- variants do
          current =
            AgentPrompt.build_sections(issue, agent.id)
            |> Enum.filter(
              &(&1.id in [:agent, :work_mode, :role_completion_contract, :action_contract])
            )
            |> Map.new(fn section ->
              {Atom.to_string(section.id),
               String.replace(section.content, agent.id, "<AGENT_ID>")}
            end)

          assert current == Map.fetch!(frozen_sections, variant)
        end
      end
    end

    test "the CEO prompt for a goal task removes every owner-wait passage while keeping the owner_update template and one approve_issue exit",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_task: task} do
      without_run = AgentPrompt.build(task, ceo.id)

      legacy_action_contract =
        AgentPrompt.build_sections(task, ceo.id)
        |> Enum.find(&(&1.id == :action_contract))
        |> Map.fetch!(:content)

      # Verify legacy owner-wait passages exist before the run starts.
      for phrase <- [
            "waiting on owner signoff",
            "owner acceptance is required",
            "Owner verification loop:",
            "## CEO owner signoff loop",
            "must wait for owner clarification",
            "wait for owner verification",
            "owner-review gates",
            "block for the missing owner input",
            "Business status is ready for owner signoff until the owner accepts",
            "owner signoff, or approval",
            "or owner verification blocks progress",
            "or owner decision should be recorded",
            "Before asking the owner to accept work",
            "End with the exact owner decision needed",
            "or owner-verification hold",
            "moved work to owner signoff",
            "or owner revision the next CEO turn",
            "owner / CTO / agent + action",
            "If waiting only on owner acceptance",
            "If owner acceptance, external access",
            "when the owner can inspect status or make a decision",
            "Structured `ask_user_questions` and `request_confirmation` remain available when a genuine owner decision is required."
          ] do
        assert without_run =~ phrase, "expected no-run prompt to contain #{inspect(phrase)}"
      end

      refute without_run =~ "close with `approve_issue`"

      GoalRunsFixtures.goal_run!(company, goal)
      with_run = AgentPrompt.build(task, ceo.id)

      for phrase <- [
            "waiting on owner signoff",
            "owner acceptance is required",
            "Owner verification loop:",
            "## CEO owner signoff loop",
            "must wait for owner clarification",
            "wait for owner verification",
            "owner-review gates",
            "block for the missing owner input",
            "Business status is ready for owner signoff until the owner accepts",
            "owner signoff, or approval",
            "or owner verification blocks progress",
            "or owner decision should be recorded",
            "Before asking the owner to accept work",
            "End with the exact owner decision needed",
            "or owner-verification hold",
            "moved work to owner signoff",
            "or owner revision the next CEO turn",
            "owner / CTO / agent + action",
            "If waiting only on owner acceptance",
            "If owner acceptance, external access",
            "when the owner can inspect status or make a decision",
            "Structured `ask_user_questions` and `request_confirmation` remain available when a genuine owner decision is required."
          ] do
        refute with_run =~ phrase, "expected hands-off goal prompt to omit #{inspect(phrase)}"
      end

      sections =
        AgentPrompt.build_sections(task, ceo.id)
        |> Map.new(&{&1.id, &1.content})

      # Preserves the complete audited line at agent_prompt_contract.ex:98 in that section.
      assert_owner_update_template(sections.role_completion_contract)

      assert sections.owner_brief_readiness =~
               "CEO first output (`[owner_update]`, `[handoff]`, or `[blocked]`)"

      assert sections.digest_quality =~
               "first output must be `[owner_update]`, `[handoff]`, or `[blocked]`"

      assert sections.role_completion_contract =~ "delegate missing work"
      assert sections.role_completion_contract =~ "If the work is blocked, add `[blocked] Cause:"

      assert with_run =~ "## Manager coordination packet"

      assert prompt_section(sections.agent, "### Last action receipt") =~
               "- Next decision: Name exactly who or what should decide next. Signal: CEO / CTO / agent next step"

      owner_interactions =
        normalize_prompt_text("""
        Structured owner interactions are server-rendered and pause the issue.
        `ask_user_questions` requires `questions` with 1–5 objects shaped as
        `{"question":"..."}`, optionally `options`: 2–4 short answers; it accepts an optional
        `message`. `request_confirmation` requires a concrete `message` and accepts optional
        `details` and `target_document_id`. In Plan first mode, attach a non-empty document plan
        in the same or an earlier turn; Cympho auto-targets its revision when
        `target_document_id` is omitted. Do not imitate these with a prose comment: use the action
        so the owner can respond and the creating agent can be resumed.
        """)

      assert legacy_action_contract =~ owner_interactions
      refute sections.action_contract =~ owner_interactions
      refute sections.action_contract =~ "Structured owner interactions are server-rendered"

      assert sections.action_contract =~
               "This task is under a hands-off run, so no owner will answer. " <>
                 "`ask_user_questions` and `request_confirmation` are refused. " <>
                 "Decide from the goal and the evidence you have, or use an allowed exit."

      assert sections.action_contract =~
               "`env_unavailable`, `conflicting_change`, `other`. `owner_input_needed` and its aliases " <>
                 "(such as `owner_clarification`, `missing_requirements`, `needs_info`, `thin_brief`) " <>
                 "are refused on this task. Other near-miss aliases are accepted and remapped " <>
                 "(`ci_failed`, `credentials`, `merge_conflict`, …)."

      for permission <- [
            "`env_unavailable`, `owner_input_needed`, `conflicting_change`",
            "aliases are accepted and remapped (`owner_clarification`"
          ] do
        assert legacy_action_contract =~ permission
        refute sections.action_contract =~ permission
      end

      assert length(String.split(with_run, "close with `approve_issue`")) == 2
      assert with_run =~ "This goal runs hands-off: no owner accepts work under it."
      assert with_run =~ "Hands-off run: no owner verifies work under this goal."
      assert with_run =~ "This goal runs hands-off and no owner will answer"

      assert with_run =~
               "Decide from the goal and available evidence; follow this task's permitted actions."
    end

    test "the planning prompt keeps two exits with every planning wake and team capacity state",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_cto: cto} do
      {:ok, source} = BacklogPlanner.ensure_planning_issue(company.id, ceo)
      {:ok, planning} = Issues.update_issue(source, %{goal_id: goal.id})
      assert planning.description =~ "Do NOT close this issue manually"
      close_rule = "Only `complete_goal` marks this Mission Planning task done."

      legacy = AgentPrompt.build_sections(planning, ceo.id) |> Map.new(&{&1.id, &1.content})
      assert String.ends_with?(legacy.current_task, "Primary objective:\n#{planning.description}")
      refute legacy.current_task =~ close_rule

      GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})

      completion_rule =
        normalize_prompt_text("""
        once the success criteria are met and no work under the goal is moving:
        nothing in todo, in progress or in review, and no blocked task that is about to resume.
        This Mission Planning task does not count. A task blocked only by it still counts.
        Backlog work and blocked work that is not about to resume may remain.
        """)

      evidence_rule =
        normalize_prompt_text("""
        `evidence` must name, by its identifier, at least one task under this goal, other than
        a Mission Planning task, that was finished during this run.
        """)

      for status <- [:idle, :running] do
        Repo.update_all(
          from(a in Agent, where: a.company_id == ^company.id and a.id != ^ceo.id),
          set: [status: status]
        )

        for wake_context <- [
              nil,
              {"mission_idle", %{"company_id" => company.id}},
              {"runtime_retry", %{"attempts" => 2}},
              {"runtime_fallback", %{"attempts" => 2}}
            ] do
          prompt = AgentPrompt.build(planning, ceo.id, wake_context: wake_context)

          assert prompt =~ "## Hands-off goal"
          assert prompt =~ "exactly one of two exits"
          assert prompt =~ "Role continuity signal: CTO/CEO next action."
          assert prompt =~ "Role signal to preserve: [owner_update]."
          refute prompt =~ "use `[blocked]` instead of claiming completion"
          assert prompt =~ "## Current task - do this now"

          assert prompt =~
                   "Finish this Mission Planning turn with `seed_mission_issues` " <>
                     "or `complete_goal`"

          assert prompt =~ "## Team status"
          assert prompt =~ "Planning rule: use this availability to scope new initiatives"
          assert prompt =~ "- cto: 1 available agents"
          assert prompt =~ "active assignments"
          assert prompt =~ "no usable agents in role"

          if status == :idle do
            assert prompt =~ "eligible idle: #{cto.name} (id: #{cto.id}, load: 0/"
          else
            assert prompt =~ "no repo-capable idle candidate"
            assert prompt =~ "no eligible idle candidate"
          end

          assert prompt =~
                   "### Allowed actions for your role (CEO)\n- `seed_mission_issues`, `complete_goal`, `comment`\n\n### MUST NOT emit"

          sections =
            AgentPrompt.build_sections(planning, ceo.id, wake_context: wake_context)
            |> Map.new(&{&1.id, &1.content})

          assert sections.team_status =~ completion_rule

          assert String.ends_with?(
                   sections.current_task,
                   "Primary objective:\n#{planning.description}\n" <> close_rule
                 )

          assert sections.owner_brief_readiness ==
                   "## Owner brief readiness\nCEO instruction: use the `## Hands-off goal` block above as your planning brief, inspect the goal's success criteria and open/done tasks, and end with `seed_mission_issues` or `complete_goal` paired with `[owner_update]`."

          assert Map.get(sections, :digest_quality) == nil

          for old <- [
                "When you delegate or split work",
                "delegate missing work",
                "If the work is blocked, add `[blocked] Cause:"
              ] do
            refute sections.role_completion_contract =~ old
          end

          assert sections.role_completion_contract =~
                   "end the turn with either `seed_mission_issues` or `complete_goal` paired with an `[owner_update]`"

          prohibition =
            prompt_section(sections.action_contract, "### MUST NOT emit")
            |> normalize_prompt_text()

          assert prohibition =~
                   "`approve_issue` — a Mission Planning task closes only via `complete_goal` " <>
                     completion_rule

          completion =
            prompt_section(sections.action_contract, "### When to use `complete_goal`")
            |> normalize_prompt_text()

          assert completion =~ completion_rule
          assert completion =~ evidence_rule

          done =
            prompt_section(sections.action_contract, "### Done means") |> normalize_prompt_text()

          assert done =~
                   "exactly one of two exits: `seed_mission_issues` (to decompose new initiatives toward the goal) or `complete_goal` " <>
                     completion_rule

          assert done =~
                   "Pair either exit with an `[owner_update]` comment saying which you chose and why."

          assert completion =~
                   "Send `complete_goal` alone, with only `comment` actions beside it."

          refute completion =~ "with at most a `comment` beside it"

          [_, example] = String.split(sections.action_contract, "```cympho-actions\n", parts: 2)
          [json_text, _] = String.split(example, "\n```", parts: 2)

          assert %{"initiatives" => initiatives} =
                   Jason.decode!(json_text)
                   |> Map.fetch!("actions")
                   |> Enum.find(&(&1["type"] == "seed_mission_issues"))

          assert length(initiatives) == 3

          assert Jason.decode!(json_text) |> Map.fetch!("actions") |> Enum.map(& &1["type"]) ==
                   ["comment", "seed_mission_issues"]

          assert prompt =~
                   "Do not emit `create_issue`, `approve_issue`, `request_changes`, `submit_review`, `block_issue`, `handoff`, `escalate`, `ask_user_questions`, or `request_confirmation` on this Mission Planning task."

          assert prompt =~ "use the `## Hands-off goal` block above as your planning brief"

          for phrase <- [
                "Use `delegate` when a specific agent has relevant context",
                "use role-based `create_issue`/`handoff`",
                "spawn only if the work truly belongs here",
                "spawn a repo-capable",
                "wait, force-handoff to the role",
                "or a tagged blocker/handoff that directly addresses this task",
                "emit `block_issue` with the provider/runtime limitation",
                "emit `block_issue` with the runtime limitation",
                "close with `approve_issue`",
                "when reviewing evidence, `[handoff]`/`delegate`/`create_issue`",
                "## Manager coordination packet",
                "Structured owner interactions are server-rendered",
                "Use `approve_issue` to close work, or `create_issue` to delegate.",
                "create 2-5 scoped child issues",
                "also `block_issue` the parent",
                "When you `approve_issue`, all sub-issues must be `:done`",
                "closing parent issues once their sub-tree is complete via `approve_issue`",
                "Before ending a run, confirm the issue has a durable next state recorded",
                "Don't approve a parent issue while sub-issues are still open",
                "If the missing signal is not unambiguous",
                "and hand off to the role that can unblock it.",
                "Choose exactly one exit: handoff/decomposition, approve/request changes, " <>
                  "or blocked on a non-owner dependency.",
                "owner / reviewer / assignee next step",
                "waiting on owner signoff",
                "owner acceptance is required",
                "Owner verification loop:",
                "## CEO owner signoff loop",
                "or owner verification blocks progress",
                "wait for owner verification",
                "Before asking the owner to accept work",
                "when the owner can inspect status or make a decision",
                "Structured `ask_user_questions` and `request_confirmation` remain available when a genuine owner decision is required."
              ] do
            refute prompt =~ phrase,
                   "unexpected instruction #{inspect(phrase)} with #{inspect(wake_context)} / #{status}"
          end

          for heading <- [
                "### Scope",
                "### Operating loop",
                "### Runtime drill",
                "### Stop condition",
                "### Quality bar",
                "### Action playbook — when to use each action",
                "### Anti-patterns"
              ] do
            text = prompt_section(sections.agent, heading) |> normalize_prompt_text()
            assert text =~ completion_rule, "missing planning completion rule in #{heading}"

            for old <- [
                  "no work is open",
                  "no work under the goal is open",
                  "Confirm no task under the goal is in `todo`, `in_progress`, `in_review`"
                ] do
              refute text =~ old, "contradictory completion rule in #{heading}"
            end
          end

          for heading <- [
                "### Scope",
                "### Operating loop",
                "### Runtime drill",
                "### Stop condition",
                "### Quality bar",
                "### Owner-ready evidence",
                "### Action playbook — when to use each action",
                "### Anti-patterns"
              ] do
            text = prompt_section(sections.agent, heading) |> normalize_prompt_text()
            assert text =~ evidence_rule, "missing current-run evidence rule in #{heading}"

            for old <- [
                  "Cite at least one finished task identifier",
                  "Name the finished task identifiers, work products, PRs, or checks inspected.",
                  "finished task identifiers are cited in `evidence`"
                ] do
              refute text =~ old, "unqualified completion evidence in #{heading}"
            end
          end

          drill = prompt_section(sections.agent, "### Runtime drill")

          assert drill =~
                   "- Two exits only: End with either `seed_mission_issues` " <>
                     "or `complete_goal` paired with `[owner_update]`."

          receipt = prompt_section(sections.agent, "### Last action receipt")

          assert receipt =~
                   "- Next decision: Name exactly who or what should decide next. " <>
                     "Signal: CTO / CEO next step"

          assert receipt =~
                   "- Action taken: Name the durable action bundle you emitted. Signal: [owner_update]"

          assert prompt_section(sections.agent, "### Turn contract") =~
                   "- Action boundary: Only `seed_mission_issues` and `complete_goal` are valid planning exits here; never `approve_issue`, `create_issue`, `handoff`, or `block_issue`."

          assert prompt_section(sections.agent, "### Turn ledger") =~
                   "- State change: Emit either `seed_mission_issues` or `complete_goal` paired with `[owner_update]`."

          assert prompt_section(sections.agent, "### Restart packet") =~
                   "- Decision made: State whether the CEO seeded new initiatives via `seed_mission_issues` or closed the goal via `complete_goal`."

          blocked = prompt_section(sections.agent, "## Blocked work")

          assert blocked ==
                   "On this Mission Planning task, do not emit `block_issue` or `handoff`; " <>
                     "leave an `[owner_update]` comment and choose `seed_mission_issues` " <>
                     "or `complete_goal`."

          # Check the complete audited line only in its required section, not stored overrides.
          assert_owner_update_template(sections.role_completion_contract)
          refute sections.action_contract =~ "owner_input_needed"
        end
      end

      Repo.update_all(from(i in Issue, where: i.id == ^planning.id), set: [status: :in_progress])
      working = Repo.get!(Issue, planning.id)

      assert AgentPrompt.build(working, ceo.id) =~
               "### Allowed actions for your role (CEO)\n- `seed_mission_issues`, `complete_goal`, `comment`\n\n### MUST NOT emit"
    end

    test "team status excludes either termination field from capacity",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_cto: cto, run_task: task} do
      GoalRunsFixtures.goal_task!(company, goal, %{
        title: "CTO assigned work",
        status: :in_progress,
        assignee_id: cto.id,
        assigned_role: "cto"
      })

      {:ok, planning} =
        Issues.create_issue(%{
          title: "Mission Planning",
          description: "Hands-off planning task.",
          status: :todo,
          company_id: company.id,
          goal_id: goal.id,
          assignee_id: ceo.id,
          assigned_role: "ceo",
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      cto_line = fn issue ->
        AgentPrompt.build_sections(issue, ceo.id)
        |> Enum.find(&(&1.id == :team_status))
        |> Map.fetch!(:content)
        |> String.split("\n")
        |> Enum.find(&String.starts_with?(&1, "- cto:"))
      end

      Repo.update_all(from(a in Agent, where: a.id == ^cto.id),
        set: [status: :idle, governance_status: "approved"]
      )

      assert cto_line.(task) =~ "1 available agents"
      assert cto_line.(task) =~ "1 active assignments"

      prefix = "- cto: 0 available agents (0 idle, 0 working)"
      tail = " — 0 active assignments; no usable agents in role"
      governed = " + 1 stopped by governance (unusable)"

      Repo.update_all(from(a in Agent, where: a.id == ^cto.id),
        set: [status: :idle, governance_status: "terminated"]
      )

      assert cto_line.(task) =~ prefix <> governed <> tail

      # Ordinary no-run prompts receive the same status-only availability correction.
      Repo.update_all(from(a in Agent, where: a.id == ^cto.id),
        set: [status: :terminated, governance_status: "approved"]
      )

      no_run = cto_line.(task)
      assert no_run =~ prefix <> tail
      assert no_run =~ "- cto: 0 available agents (0 idle, 0 working)"
      assert no_run =~ "— 0 active assignments; no usable agents in role"
      refute no_run =~ cto.name
      refute no_run =~ cto.id

      GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})

      for {termination, suffix} <- [
            {[status: :terminated, governance_status: "approved"], ""},
            {[status: :idle, governance_status: "terminated"], governed},
            {[status: :terminated, governance_status: "terminated"], governed}
          ] do
        Repo.update_all(from(a in Agent, where: a.id == ^cto.id), set: termination)

        ordinary = cto_line.(task)
        planning_status = cto_line.(planning)

        for content <- [ordinary, planning_status] do
          assert content =~ prefix <> suffix <> tail
          assert content =~ "- cto: 0 available agents (0 idle, 0 working)"
          assert content =~ "— 0 active assignments; no usable agents in role"
          refute content =~ cto.name
          refute content =~ cto.id
        end

        assert ordinary =~ "no usable agents in role; spawn only if the work truly belongs here"
        refute planning_status =~ "spawn only if the work truly belongs here"
      end
    end

    test "planning budgets preserve amounts and spending cautions without recommending handoff or a blocker exit",
         %{run_company: company, run_goal: goal, run_ceo: ceo} do
      {:ok, _company_budget} =
        Cympho.Budgets.create_budget(%{
          scope_type: "company",
          scope_id: company.id,
          company_id: company.id,
          name: "Planning company cap",
          limit_amount: Decimal.new("100.00"),
          spent_amount: Decimal.new("25.50"),
          status: "active",
          currency: "USD"
        })

      # The lookup selects active budgets; negative availability reaches
      # :budget_exhausted even while the row's status is still active.
      {:ok, _agent_budget} =
        Cympho.Budgets.create_budget(%{
          scope_type: "agent",
          scope_id: ceo.id,
          agent_id: ceo.id,
          company_id: company.id,
          name: "Planning agent cap",
          limit_amount: Decimal.new("10.00"),
          spent_amount: Decimal.new("11.00"),
          status: "active",
          currency: "USD"
        })

      {:ok, planning} =
        Issues.create_issue(%{
          title: "Mission Planning",
          status: :todo,
          company_id: company.id,
          goal_id: goal.id,
          assignee_id: ceo.id,
          assigned_role: "ceo",
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      budget_section = fn issue ->
        AgentPrompt.build_sections(issue, ceo.id)
        |> Enum.find(&(&1.id == :budget))
        |> Map.fetch!(:content)
      end

      legacy_budget = budget_section.(planning)
      assert legacy_budget =~ "if you're close, hand off rather than continuing."
      assert legacy_budget =~ "hand off or comment with the blocker."

      GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})
      prompt = AgentPrompt.build(planning, ceo.id)
      budget = budget_section.(planning)

      assert prompt =~ budget
      assert budget =~ "spent 25.50/100.00 USD"
      assert budget =~ "74.50 remaining"
      assert budget =~ "agent: BUDGET EXHAUSTED — do not start expensive work this turn"
      assert budget =~ "Pace your turn so you don't push the spend over the cap"
      assert budget =~ "`[owner_update]` comment's Remaining risk and Restart packet fields"
      assert budget =~ "permitted exits: `seed_mission_issues` or `complete_goal`"
      refute budget =~ "hand off rather than continuing"
      refute budget =~ "hand off or comment with the blocker"

      refute prompt =~
               "Structured `ask_user_questions` and `request_confirmation` remain available when a genuine owner decision is required."

      # Only planning changes Budget exits; ordinary work and Ask/Plan keep them.
      for mode <- [:standard, :ask, :planning] do
        task =
          GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: ceo.id, assigned_role: "ceo"})

        {:ok, task} = Issues.set_work_mode(task, mode)
        assert budget_section.(task) == legacy_budget
      end

      Repo.update_all(
        from(b in Cympho.Budgets.Budget,
          where: b.company_id == ^company.id and b.scope_type == "company"
        ),
        set: [spent_amount: Decimal.new("101.00")]
      )

      exhausted = budget_section.(planning)
      assert exhausted =~ "- company: BUDGET EXHAUSTED — do not start expensive work this turn; "
      refute exhausted =~ "hand off or comment with the blocker"
    end

    test "ordinary goal tasks keep the legacy Current task and Team status sections",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_task: task} do
      sections = fn ->
        AgentPrompt.build_sections(task, ceo.id)
        |> Enum.filter(&(&1.id in [:current_task, :team_status]))
        |> Map.new(&{&1.id, &1.content})
      end

      baseline = sections.()

      assert baseline.current_task =~
               "or a tagged blocker/handoff that directly addresses this task"

      assert baseline.team_status =~ "Use `delegate` when a specific agent has relevant context"
      assert baseline.team_status =~ "use role-based `create_issue`/`handoff`"
      assert baseline.team_status =~ "spawn only if the work truly belongs here"

      GoalRunsFixtures.goal_run!(company, goal)
      assert sections.() == baseline
    end

    test "outside a running run, for another role, on Ask/Plan first tasks, or for an unusable CEO the prompt is unchanged",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_cto: cto, run_task: task} do
      ask_task =
        GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: ceo.id, assigned_role: "ceo"})

      {:ok, ask_task} = Issues.set_work_mode(ask_task, :ask)

      plan_task =
        GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: ceo.id, assigned_role: "ceo"})

      {:ok, plan_task} = Issues.set_work_mode(plan_task, :planning)

      baseline_ceo = AgentPrompt.build(task, ceo.id)
      baseline_cto = AgentPrompt.build(task, cto.id)
      baseline_ask = AgentPrompt.build(ask_task, ceo.id)
      baseline_plan = AgentPrompt.build(plan_task, ceo.id)

      {:ok, other_goal} = Goals.create_goal(%{title: "Second mission", company_id: company.id})
      other_run = GoalRunsFixtures.goal_run!(company, other_goal)
      assert AgentPrompt.build(task, ceo.id) == baseline_ceo
      Repo.delete!(other_run)

      now = DateTime.utc_now() |> DateTime.truncate(:second)
      run = GoalRunsFixtures.goal_run!(company, goal, %{status: :paused, paused_at: now})
      assert AgentPrompt.build(task, ceo.id) == baseline_ceo

      Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
        set: [status: :running, paused_at: nil]
      )

      refute AgentPrompt.build(task, ceo.id) == baseline_ceo
      assert AgentPrompt.build(task, cto.id) == baseline_cto
      assert AgentPrompt.build(ask_task, ceo.id) == baseline_ask
      assert AgentPrompt.build(plan_task, ceo.id) == baseline_plan

      Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
        set: [status: :ended, stop_reason: :owner_stopped, ended_at: now]
      )

      assert AgentPrompt.build(task, ceo.id) == baseline_ceo

      # Unusable CEO (pending governance approval) does not get the hands-off prompt even while running.
      Repo.update_all(from(a in Agent, where: a.id == ^ceo.id),
        set: [governance_status: "pending_approval"]
      )

      pending_baseline = AgentPrompt.build(task, ceo.id)

      Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
        set: [status: :running, stop_reason: nil, ended_at: nil]
      )

      assert AgentPrompt.build(task, ceo.id) == pending_baseline
    end

    test "the stored sign-off section and default stop-condition wait clauses leave the prompt only, not the agent row",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_task: task} do
      assert ceo.instructions =~ "## CEO owner signoff loop"
      assert ceo.instructions =~ "or owner verification blocks progress"
      GoalRunsFixtures.goal_run!(company, goal)

      prompt = AgentPrompt.build(task, ceo.id)

      refute prompt =~ "## CEO owner signoff loop"
      refute prompt =~ "or owner verification blocks progress"
      refute prompt =~ "or owner decision should be recorded"
      assert prompt =~ "## CEO delegation"
      assert prompt =~ "## Mission alignment"
      assert prompt =~ "Role continuity signal: CEO/CTO/agent next action."

      assert Repo.get!(Agent, ceo.id).instructions == ceo.instructions
    end

    test "strip_owner_signoff_section/1 strips only ## CEO owner signoff loop, RolePlaybook stays within contract, and custom overrides survive",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_task: task} do
      text =
        "## CEO delegation\nDelegate.\n\n## CEO owner signoff loop\nWait for the owner.\n\n## Mission alignment\nName the goal."

      assert RolePlaybook.strip_owner_signoff_section(text) ==
               "## CEO delegation\nDelegate.\n\n## Mission alignment\nName the goal."

      assert RolePlaybook.strip_owner_signoff_section(
               "Intro.\n\n## CEO owner signoff loop\nWait."
             ) ==
               "Intro."

      assert RolePlaybook.strip_owner_signoff_section("## CEO focus\nShip.") ==
               "## CEO focus\nShip."

      renamed =
        "Intro.\n\n## CEO owner signoff loop (custom policy)\n" <>
          "Require a compliance review.\n\n## Mission alignment\nName the goal.\n"

      assert RolePlaybook.strip_owner_signoff_section(renamed) == renamed

      assert RolePlaybook.strip_owner_signoff_section(
               "Intro.\n\n## CEO owner signoff loop \t\r\nWait."
             ) == "Intro."

      assert RolePlaybook.strip_owner_signoff_section(
               "Intro.\n\n## CEO owner signoff loop\nWait.\n### Internal note\nStill waiting.\n\n# Compliance\nKeep this rule."
             ) == "Intro.\n\n# Compliance\nKeep this rule."

      assert RolePlaybook.strip_owner_signoff_section(
               "Intro.\n\n## CEO owner signoff loop\n# Compliance\nKeep this rule."
             ) == "Intro.\n# Compliance\nKeep this rule."

      Code.ensure_loaded!(RolePlaybook)
      refute function_exported?(RolePlaybook, :strip_stored_owner_wait_guidance, 1)

      GoalRunsFixtures.goal_run!(company, goal)

      custom =
        "## Custom rule\nKeep custom owner review notes intact.\n\n## CEO owner signoff loop\nWait for the owner.\n\n## Stop condition\nCustom owner review note remains intact."

      Repo.update_all(from(a in Agent, where: a.id == ^ceo.id), set: [instructions: custom])

      prompt = AgentPrompt.build(task, ceo.id)
      assert prompt =~ "## Custom rule\nKeep custom owner review notes intact."
      assert prompt =~ "## Stop condition\nCustom owner review note remains intact."
      refute prompt =~ "## CEO owner signoff loop"
    end

    test "a default sentence the owner copied under their own heading is left as written",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_task: task} do
      policy =
        "# Compliance\nKeep this rule.\n\n## My compliance policy\n" <>
          "- `[owner_update]` when the owner can inspect status or make a decision.\n" <>
          "Role continuity signal: owner/CTO/agent next action."

      Repo.update_all(from(a in Agent, where: a.id == ^ceo.id), set: [instructions: policy])

      planning =
        GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: ceo.id, assigned_role: "ceo"})

      GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})

      assert AgentPrompt.build(task, ceo.id) =~ policy
      assert AgentPrompt.build(planning, ceo.id) =~ policy
    end

    test "RolePlaybook public UI, company-template helpers, and unknown-role normalization stay unchanged" do
      assert RolePlaybook.stop_condition(:ceo) =~ "or owner verification blocks progress"
      assert RolePlaybook.starter_overrides(:ceo) =~ "## CEO owner signoff loop"

      assert RolePlaybook.for_role(nil, %{hands_off: true, planning_task: true}) ==
               RolePlaybook.for_role(nil, %{})

      assert RolePlaybook.for_role(:unknown_role, %{hands_off: true}) ==
               RolePlaybook.for_role(:unknown_role, %{})

      assert RolePlaybook.for_role(nil, %{hands_off: true}) =~
               "Stop only after reviewable evidence exists"

      for role <- [nil, :unknown_role],
          ctx <- [%{}, %{hands_off: true}, %{hands_off: true, planning_task: true}] do
        playbook = RolePlaybook.for_role(role, ctx)
        assert playbook == RolePlaybook.for_role(role, %{})

        for {heading, items, render} <- [
              {"### Runtime drill", RolePlaybook.runtime_drill(role),
               fn item -> "- #{item.label}: #{item.detail} Gate: #{item.gate}." end},
              {"### Turn contract", RolePlaybook.turn_contract(role),
               fn item -> "- #{item.label}: #{item.detail} Signal: #{item.signal}." end},
              {"### Turn ledger", RolePlaybook.turn_ledger(role),
               fn item -> "- #{item.label}: #{item.detail} Durable signal: #{item.signal}." end},
              {"### Last action receipt", RolePlaybook.last_action_receipt(role),
               fn item -> "- #{item.label}: #{item.detail} Signal: #{item.signal}" end},
              {"### Restart packet", RolePlaybook.restart_packet(role),
               fn item -> "- #{item.label}: #{item.detail} Signal: #{item.signal}" end}
            ] do
          assert prompt_section(playbook, heading) == Enum.map_join(items, "\n", render),
                 "#{inspect(role)} must preserve normalized #{heading} with #{inspect(ctx)}"
        end
      end
    end
  end

  defp build_baseline_no_run_prompt do
    %{company: company, goal: goal, ceo: ceo, task: task} = baseline_prompt_fixture()
    prompt = AgentPrompt.build(task, ceo.id)

    normalize_baseline_prompt(prompt, [
      {"<ISSUE_ID>", task.id},
      {"<CEO_ID>", ceo.id},
      {"<COMPANY_ID>", company.id},
      {"<GOAL_ID>", goal.id}
    ])
  end

  defp baseline_prompt_fixture do
    {:ok, company} =
      Companies.create_company(%{
        name: "Baseline Hands-Off Co",
        slug: "baseline-hands-off-co-#{System.unique_integer([:positive])}",
        issue_prefix: "BSL"
      })

    ceo =
      %Agent{}
      |> Agent.changeset(%{
        company_id: company.id,
        name: "Baseline CEO",
        role: :ceo,
        status: :idle,
        context_mode: "company",
        runtime_config: %{"autonomous" => true},
        instructions: RolePlaybook.starter_overrides(:ceo)
      })
      |> Repo.insert!()

    {:ok, goal} = Goals.create_goal(%{title: "Baseline goal", company_id: company.id})

    {:ok, task} =
      Issues.create_issue(%{
        title: "Ship the pricing page",
        description: "Short.",
        company_id: company.id,
        goal_id: goal.id,
        status: :todo,
        assignee_id: ceo.id,
        assigned_role: "ceo"
      })

    %{company: company, goal: goal, ceo: ceo, task: task}
  end

  defp prompt_section(text, heading) do
    [_, rest] = String.split("\n" <> text, "\n#{heading}\n", parts: 2)
    [section | _] = String.split(rest, ~r/^[#]{1,3} /m, parts: 2)
    String.trim(section)
  end

  defp normalize_prompt_text(text) do
    text |> String.replace(~r/\s+/, " ") |> String.trim()
  end

  defp assert_owner_update_template(section) do
    # Frozen agent_prompt_contract.ex:98, including every audited field and both ends.
    line =
      "- When CTO/product/design/engineering evidence is clear, add `[owner_update] " <>
        "What happened: ... Business status: shipped/not shipped/ready for owner signoff. " <>
        "Evidence inspected: ... Verification: ... Remaining risk: ... Current state: ... " <>
        "Next decision: ... Owner decision needed: ... Restart packet: ...` " <>
        "before closing parent work."

    assert line in String.split(section, "\n")
  end

  defp normalize_baseline_prompt(text, pairs) do
    Enum.reduce(pairs, text, fn {placeholder, id}, acc ->
      String.replace(acc, id, placeholder)
    end)
  end

  defp with_upload_dir(fun) do
    previous = Application.get_env(:cympho, :uploads_dir)

    dir =
      Path.join(System.tmp_dir!(), "cympho-agent-prompt-#{System.unique_integer([:positive])}")

    Application.put_env(:cympho, :uploads_dir, dir)

    try do
      fun.(dir)
    after
      if previous do
        Application.put_env(:cympho, :uploads_dir, previous)
      else
        Application.delete_env(:cympho, :uploads_dir)
      end

      File.rm_rf!(dir)
    end
  end
end
