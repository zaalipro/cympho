defmodule CymphoWeb.IssueLive.Sheet.Decision do
  @moduledoc """
  The task sheet's decision card (spec 04 §A.4.4, R-A19–R-A23, R-A56,
  R-A60, R-A62, R-A63, R-A67, R-A72): one paper `.ink.dc` card when the
  owner has something to decide, holding the page's only primary (`.pw`),
  and right under it the other pending requests (`ul.others`).

  Pure function components over `CymphoWeb.IssueLive.Sheet.view/1`'s `v`
  (`v.card`, `v.others`, `v.writable?`, `v.owner`, `v.brief.draft`,
  `v.results.kinds`); every control pushes an existing `IssueLive.Show`
  event. Viewers get the card's content and "Only members can decide", no
  control. Inline confirms (S10) never use `data-confirm`.
  """
  use CymphoWeb, :html

  import CymphoWeb.Components.Rooms, only: [inline_confirm: 1, segs: 1]

  @composer_textarea "task-composer-i"

  attr :v, :map, required: true, doc: "`Sheet.view/1`"
  attr :work_product_form, :any, required: true, doc: "the attach form (`Phoenix.HTML.Form`)"
  attr :issue, :map, required: true

  @doc """
  The decision card for `v.card.kind` (nothing when `v.card` is nil), then
  `ul.others` when other requests are pending.
  """
  def decision(assigns) do
    ~H"""
    <.dc :if={@v.card} card={@v.card} v={@v} issue={@issue} form={@work_product_form} />
    <ul :if={@v.others != []} class="others" aria-label="Other requests">
      <li :for={other <- @v.others} class="oth-r">
        <b>{other.word}</b>
        · <span>{other.summary}</span>
        {if Map.get(other, :at), do: "·"}
        <span :if={Map.get(other, :at)} class="mono">{other.at}</span>
        <button
          :if={@v.writable?}
          type="button"
          class="lnk"
          phx-click="select_request"
          phx-value-id={other.id}
        >
          Open
        </button>
      </li>
    </ul>
    """
  end

  ## ── Question (S7): one step per question ─────────────────────

  defp dc(%{card: %{kind: :question}} = assigns) do
    assigns =
      assign(assigns,
        iid: assigns.card.interaction_id,
        n: length(assigns.card.steps)
      )

    ~H"""
    <form
      :if={@v.writable?}
      class="ink dc"
      id="ns-answer"
      aria-label={plain(@card.eyebrow)}
      data-iid={@iid}
      data-last={@n == 1}
      phx-submit="respond_questions"
      phx-hook="QuestionPicker"
      phx-mounted={JS.ignore_attributes(["data-last"])}
    >
      <.question_head card={@card} n={@n} />
      <input type="hidden" name="_id" value={@iid} />
      <fieldset
        :for={{step, i} <- Enum.with_index(@card.steps)}
        class="qstep"
        id={"q-#{@iid}-#{i}"}
        hidden={i > 0}
        phx-mounted={JS.ignore_attributes(["hidden"])}
      >
        <input type="hidden" name={"answers[#{i}][q]"} value={step.q} />
        <legend class="qq">{step.q}</legend>
        <div :if={step.options != []} class="tiles">
          <div :for={{option, k} <- Enum.with_index(step.options)} class="tw">
            <input
              class="tin"
              type="radio"
              name={"answers[#{i}][response]"}
              id={"q-#{@iid}-#{i}-#{k}"}
              value={option}
            />
            <label class="tile" for={"q-#{@iid}-#{i}-#{k}"}>
              <span class="n mono">{k + 1}</span>{option}<.r3_icon name="i-check" class="ico ck" />
            </label>
          </div>
          <div class="tw">
            <input
              class="tin"
              type="radio"
              name={"answers[#{i}][response]"}
              id={"q-#{@iid}-#{i}-own"}
              value="own"
            />
            <label class="tile" for={"q-#{@iid}-#{i}-own"}>
              <span class="n mono">{length(step.options) + 1}</span><span class="own-l">Your own answer</span>
              <input
                class="own-i"
                type="text"
                name={"answers[#{i}][own_response]"}
                placeholder="Type your answer"
                aria-label="Your own answer"
              />
            </label>
          </div>
        </div>
        <div :if={step.options == []} class="fe">
          <textarea
            name={"answers[#{i}][own_response]"}
            rows="3"
            placeholder="Type your answer"
            aria-label={step.q}
          ></textarea>
        </div>
      </fieldset>
      <%!-- task.css shows .q-type when the open step's own answer or free text is empty. --%>
      <p class="q-err" hidden phx-mounted={JS.ignore_attributes(["hidden"])}>
        <span class="q-pick">Pick one to continue</span><span class="q-type">Write your answer first</span>
      </p>
      <footer class="dc-f">
        <span class="dc-r">
          <.ghost_pill id="q-back" hidden phx-mounted={JS.ignore_attributes(["hidden"])}>
            Back
          </.ghost_pill>
          <.primary_pill type="submit">
            <span class="lb-next">Next</span><span class="lb-send">Send answer</span>
          </.primary_pill>
        </span>
      </footer>
    </form>
    <section :if={!@v.writable?} class="ink dc" id="ns-answer" aria-label={plain(@card.eyebrow)}>
      <%!-- Every step shows at once here, so no "1 of N" counter. --%>
      <.question_head card={@card} n={1} />
      <fieldset :for={step <- @card.steps} class="qstep">
        <legend class="qq">{step.q}</legend>
        <div :if={step.options != []} class="tiles">
          <div :for={{option, k} <- Enum.with_index(step.options)} class="tw">
            <span class="tile"><span class="n mono">{k + 1}</span>{option}</span>
          </div>
        </div>
      </fieldset>
      <p class="ro-line">Only members can decide</p>
    </section>
    """
  end

  ## ── Confirm: the plan (pinned revision) or a plain confirmation ──

  defp dc(%{card: %{kind: :confirm}} = assigns) do
    asker = Map.get(assigns.card, :asker) || assigns.v.owner.name || "the agent"
    assigns = assign(assigns, asker: asker, iid: assigns.card.interaction_id)

    ~H"""
    <section class="ink dc" id="ns-confirm" aria-label={plain(@card.eyebrow)}>
      <.card_head card={@card} />
      <h2 class="rvh">{@card.message}</h2>
      <div :if={@card.details} class="note">
        <p>{@card.details}</p>
      </div>
      <div :if={@card.doc} class="dc-doc">
        <span class="mono">{@card.doc.title}<span :if={@card.doc.revision}> · Revision {@card.doc.revision}</span></span>{@card.doc.html}
      </div>
      <p :if={@card.stale?} class="stale">
        This plan changed after {@asker} asked. Ask {@asker} to send it again.
      </p>
      <footer :if={@v.writable?} class="dc-f">
        <.inline_confirm
          id="dc-decline"
          label="Decline"
          question="Decline?"
          confirm={JS.push("resolve_interaction", value: %{id: @iid, status: "rejected"})}
        />
        <span :if={!@card.stale?} class="dc-r">
          <.primary_pill
            phx-click="resolve_interaction"
            phx-value-id={@iid}
            phx-value-status="accepted"
          >
            {@card.primary_label}
          </.primary_pill>
        </span>
      </footer>
      <p :if={!@v.writable?} class="ro-line">Only members can decide</p>
    </section>
    """
  end

  ## ── Proposed tasks ───────────────────────────────────────────

  defp dc(%{card: %{kind: :tasks}} = assigns) do
    assigns = assign(assigns, :iid, assigns.card.interaction_id)

    ~H"""
    <section class="ink dc" id="ns-tasks" aria-label={plain(@card.eyebrow)}>
      <.card_head card={@card} />
      <h2 :if={@card.heading} class="rvh">{@card.heading}</h2>
      <ol class="tk-l">
        <li :for={task <- @card.tasks}>
          {task.title}<.r3_icon :if={task.marked?} name="i-check" class="ico" />
        </li>
      </ol>
      <footer :if={@v.writable?} class="dc-f">
        <.inline_confirm
          id="dc-reject"
          label="Reject"
          question="Reject?"
          confirm={JS.push("resolve_interaction", value: %{id: @iid, status: "rejected"})}
        />
        <span class="dc-r">
          <.primary_pill
            phx-click="resolve_interaction"
            phx-value-id={@iid}
            phx-value-status="accepted"
          >
            Accept tasks
          </.primary_pill>
        </span>
      </footer>
      <p :if={!@v.writable?} class="ro-line">Only members can decide</p>
    </section>
    """
  end

  ## ── Review (S8): each missing close item with its fix ────────

  defp dc(%{card: %{kind: :review}} = assigns) do
    ~H"""
    <section class="ink dc" id="dc-r" aria-labelledby="dc-r-h">
      <.card_head card={@card} />
      <h2 class="rvh" id="dc-r-h">{@card.heading}</h2>
      <.dc_note note={@card.note} />
      <div :if={@card.rows != []} class="fx">
        <ul>
          <.fix_row
            :for={row <- @card.rows}
            row={row}
            card={@card}
            v={@v}
            form={@form}
          />
        </ul>
      </div>
      <form
        :if={@v.writable? && @card.changes}
        class="fe"
        id="ns-changes"
        phx-submit="submit_review_changes"
      >
        <textarea
          name="review[reason]"
          rows="3"
          aria-label="What should change"
          placeholder={"What should #{owner_name(@v)} change?"}
          aria-describedby={@card.changes.error && "ns-changes-err"}
          phx-mounted={JS.focus()}
        >{@card.changes.reason}</textarea>
        <p :if={@card.changes.error} id="ns-changes-err" class="ink-err" role="alert">
          {@card.changes.error}
        </p>
        <div class="fe-f">
          <.ghost_pill phx-click="cancel_review_changes">Cancel</.ghost_pill>
          <.submit pw={@card.primary == :submit_form}>Send back</.submit>
        </div>
      </form>
      <footer :if={@v.writable? && !@card.changes} class="dc-f">
        <.primary_pill
          :if={@card.primary == :request_changes}
          phx-click="request_changes"
          phx-value-id={@issue.id}
        >
          Request changes
        </.primary_pill>
        <.ghost_pill
          :if={@card.primary != :request_changes}
          phx-click="request_changes"
          phx-value-id={@issue.id}
        >
          Request changes
        </.ghost_pill>
        <span class="dc-r">
          <.primary_pill
            :if={@card.primary == :accept}
            phx-click="approve_review"
            phx-value-id={@issue.id}
          >
            Accept &amp; close
          </.primary_pill>
          <button
            :if={@card.primary != :accept}
            type="button"
            class="pd acc"
            phx-click="approve_review"
            phx-value-id={@issue.id}
            disabled={@card.left > 0}
          >
            Accept &amp; close<span class="left mono">{@card.left} left</span>
          </button>
        </span>
      </footer>
      <p :if={!@v.writable?} class="ro-line">Only members can decide</p>
    </section>
    """
  end

  ## ── CEO sign-off ─────────────────────────────────────────────

  defp dc(%{card: %{kind: :signoff}} = assigns) do
    ~H"""
    <section class="ink dc" id="dc-signoff" aria-label={plain(@card.eyebrow)}>
      <.card_head card={@card} />
      <h2 class="rvh">{@card.heading}</h2>
      <.dc_note note={@card.note} />
      <footer :if={@v.writable?} class="dc-f">
        <.inline_confirm
          id="dc-revise"
          label="Request revision"
          question={"Send back to #{owner_name(@v)}?"}
          confirm={JS.push("request_owner_revision")}
        />
        <span class="dc-r">
          <.primary_pill phx-click="accept_owner_verification">Accept and close</.primary_pill>
        </span>
      </footer>
      <p :if={!@v.writable?} class="ro-line">Only members can decide</p>
    </section>
    """
  end

  ## ── Who retries: agent tiles, or nobody can take it ──────────

  defp dc(%{card: %{kind: :retry, none?: true}} = assigns) do
    ~H"""
    <section class="ink dc" id="ns-retry-none" aria-label={@card.heading}>
      <.card_head card={@card} />
      <h2 class="rvh">{@card.heading}</h2>
      <div class="note">
        <p>No agent with this task's role is available.</p>
      </div>
      <footer :if={@v.writable?} class="dc-f">
        <span class="dc-r">
          <.primary_pill navigate="/agents">Open Team</.primary_pill>
        </span>
      </footer>
      <p :if={!@v.writable?} class="ro-line">Only members can decide</p>
    </section>
    """
  end

  defp dc(%{card: %{kind: :retry}} = assigns) do
    ~H"""
    <form
      :if={@v.writable?}
      class="ink dc"
      id="ns-retry"
      aria-label={plain(@card.eyebrow)}
      phx-submit="assign_and_retry"
      phx-change="pick_retry_agent"
    >
      <.card_head card={@card} />
      <fieldset class="qstep">
        <legend class="qq">{@card.heading}</legend>
        <div class="tiles">
          <div :for={option <- @card.options} class="tw">
            <input
              class="tin"
              type="radio"
              name="agent_id"
              id={"retry-#{option.value}"}
              value={option.value}
              checked={option.value == @card.choice}
              disabled={option.disabled? || @card.none_enabled?}
            />
            <label class="tile" for={"retry-#{option.value}"}>
              <.agent_option option={option} /><.r3_icon name="i-check" class="ico ck" />
            </label>
          </div>
        </div>
      </fieldset>
      <footer class="dc-f">
        <span class="dc-r">
          <.primary_pill :if={@card.none_enabled?} navigate="/agents">Open Team</.primary_pill>
          <.submit :if={!@card.none_enabled?} pw={@card.choice != nil} disabled={@card.choice == nil}>
            Assign and retry
          </.submit>
        </span>
      </footer>
    </form>
    <section :if={!@v.writable?} class="ink dc" id="ns-retry" aria-label={plain(@card.eyebrow)}>
      <.card_head card={@card} />
      <fieldset class="qstep">
        <legend class="qq">{@card.heading}</legend>
        <div class="tiles">
          <div :for={option <- @card.options} class="tw">
            <span class="tile"><.agent_option option={option} /></span>
          </div>
        </div>
      </fieldset>
      <p class="ro-line">Only members can decide</p>
    </section>
    """
  end

  ## ── Cancelled ────────────────────────────────────────────────

  defp dc(%{card: %{kind: :cancelled}} = assigns) do
    ~H"""
    <section class="ink dc" id="dc-cancel" aria-label={plain(@card.eyebrow)}>
      <.card_head card={@card} />
      <h2 :if={@card.heading} class="rvh">{@card.heading}</h2>
      <.dc_note note={@card.last_note} />
      <footer :if={@v.writable?} class="dc-f">
        <span class="dc-r">
          <.primary_pill phx-click="update_status" phx-value-status="todo">Reopen</.primary_pill>
        </span>
      </footer>
      <p :if={!@v.writable?} class="ro-line">Only members can decide</p>
    </section>
    """
  end

  ## ── Parts ────────────────────────────────────────────────────

  attr :card, :map, required: true
  attr :n, :integer, required: true

  # "{Asker} asks · 1 of N" (the QuestionPicker hook keeps #q-n current) and,
  # in Advanced, where the question came from.
  defp question_head(assigns) do
    ~H"""
    <header class="dc-h">
      <span>
        <b><.text value={@card.eyebrow} /></b><span :if={@n > 1}> · <span
          class="mono"
          id="q-n"
          phx-update="ignore"
        >1 of {@n}</span></span>
      </span>
      <span :if={@card.source} class="mono dc-src ui-advanced-only">
        <.segs segs={@card.source} />
      </span>
    </header>
    """
  end

  attr :card, :map, required: true

  defp card_head(assigns) do
    ~H"""
    <header :if={@card.eyebrow} class="dc-h">
      <b><.text value={@card.eyebrow} /></b><span :if={Map.get(@card, :at)} class="mono">{@card.at}</span>
    </header>
    """
  end

  attr :note, :map, default: nil, doc: "%{text} plus an optional `initials` (the author's tile)"

  defp dc_note(assigns) do
    ~H"""
    <blockquote :if={@note} class="note">
      <span :if={Map.get(@note, :initials)} class="tav" data-i={@note.initials} aria-hidden="true">
      </span>
      <p>{@note.text}</p>
    </blockquote>
    """
  end

  attr :option, :map, required: true

  defp agent_option(assigns) do
    ~H"""
    <span class="tav" data-i={@option.initials} aria-hidden="true"></span><span>{@option.name} <small>{@option.sub}</small></span>
    """
  end

  attr :pw, :boolean, required: true, doc: "the card's primary: `.pw`, else a quiet `.pd`"
  attr :rest, :global, include: ~w(disabled)
  slot :inner_block, required: true

  # A form's submit: the page's one primary when it is the card's, else quiet.
  defp submit(assigns) do
    ~H"""
    <.primary_pill :if={@pw} type="submit" {@rest}>{render_slot(@inner_block)}</.primary_pill>
    <.ghost_pill :if={!@pw} type="submit" {@rest}>{render_slot(@inner_block)}</.ghost_pill>
    """
  end

  attr :value, :any, required: true, doc: "a string or a list of segments"

  defp text(%{value: value} = assigns) when is_list(value), do: ~H"<.segs segs={@value} />"
  defp text(assigns), do: ~H"{@value}"

  defp plain(segs) when is_list(segs) do
    Enum.map_join(segs, fn
      {:link, label, _path} -> label
      {_kind, text} -> text
    end)
  end

  defp plain(text), do: text

  defp owner_name(v), do: v.owner.name || "the agent"

  ## ── Fix rows (S8, R-A19, R-A60, R-A67) ───────────────────────

  @fix_labels %{
    brief: "Add context",
    result: "Attach result",
    pr: "Set PR link",
    update: "Write update",
    check: "Check again"
  }

  # Simple's words for the internal gate labels a row shows as is (the
  # IssueDigest review gates `Sheet` gives no phrase); Advanced keeps the
  # label (R-A19).
  @simple_phrases %{
    "Runtime verification" => "Needs a run check",
    "CTO/CEO review decision" => "Needs a reviewer's decision",
    "Agent completion note" => "Needs a closing note",
    "Last action receipt" => "Last note needs more detail",
    "Delivery comment" => "Needs a delivery note",
    "Sub-issue closure" => "Sub-tasks still open"
  }

  attr :row, :map, required: true
  attr :card, :map, required: true
  attr :v, :map, required: true
  attr :form, :any, required: true

  defp fix_row(assigns) do
    row = assigns.row
    writable? = assigns.v.writable?
    fix? = Map.has_key?(@fix_labels, row.fix)

    assigns =
      assign(assigns,
        writable?: writable?,
        # Only a PR that needs fixes shows its gap text (R-A60); other
        # rows' prompts are agent-facing and stay out of the card.
        prompt: row.fix == :check && row.prompt && truncate(row.prompt, 160),
        fix?: fix?,
        main?: fix? && !row.open?,
        primary?: assigns.card.primary == {:fix, row.key},
        open?: writable? && row.open?,
        simple_phrase: Map.get(@simple_phrases, row.phrase)
      )

    # A row without an owner fix keeps its ask in both modes, so every row
    # has an action in Simple too.
    ~H"""
    <li class="fxr" data-k={@row.key} data-s="miss">
      <span :if={@row.key == :work_product} class="anc" id="issue-work-product-form"></span>
      <span :if={@row.key == :code_reference} class="anc" id="issue-github-pr"></span>
      <span class="fg" aria-hidden="true"><.r3_icon name="i-check" class="ico" /></span>
      <span class={["fx-t", @simple_phrase && "ui-advanced-only"]}>{@row.phrase}</span>
      <span :if={@simple_phrase} class="fx-o ui-simple-only">{@simple_phrase}</span>
      <p :if={@prompt} class="fx-p">{@prompt}</p>
      <span :if={@writable?} class="fb">
        <button
          :if={@row.ask}
          type="button"
          class={["pd", @fix? && "ui-advanced-only"]}
          {ask_attrs(@row)}
        >
          {@row.ask.label}
        </button>
        <button
          :if={@row.fix == :queue}
          type="button"
          class="pd ui-advanced-only"
          phx-click="resolve_review_gate"
          phx-value-action="queue_child_dispatch"
        >
          Queue runnable
        </button>
        <.primary_pill :if={@main? && @primary?} {fix_attrs(@row.fix)}>
          {fix_label(@row.fix)}
        </.primary_pill>
        <.ghost_pill :if={@main? && !@primary?} {fix_attrs(@row.fix)}>
          {fix_label(@row.fix)}
        </.ghost_pill>
      </span>
      <.fix_form :if={@open?} fix={@row.fix} card={@card} v={@v} form={@form} />
    </li>
    """
  end

  defp fix_label(fix), do: Map.fetch!(@fix_labels, fix)

  defp fix_attrs(:brief), do: %{"phx-click": "start_editing", "phx-value-field": "description"}

  defp fix_attrs(:result),
    do: %{"phx-click": "resolve_review_gate", "phx-value-action": "work_product"}

  defp fix_attrs(:pr),
    do: %{"phx-click": "resolve_review_gate", "phx-value-action": "code_reference"}

  defp fix_attrs(:update) do
    %{
      "phx-click":
        JS.push("resolve_review_gate", value: %{action: "owner_update"})
        |> JS.focus(to: "#" <> @composer_textarea)
    }
  end

  defp fix_attrs(:check), do: %{"phx-click": "check_github_pr_quality"}

  # A linked PR that needs fixes asks through the prompt contract
  # (`pr_quality`); every other row asks through its review nudge.
  defp ask_attrs(%{fix: :check, ask: ask}),
    do: %{"phx-click": "queue_contract_nudge", "phx-value-contract": ask.key}

  defp ask_attrs(%{ask: ask}), do: %{"phx-click": "queue_review_nudge", "phx-value-key": ask.key}

  attr :fix, :atom, required: true
  attr :card, :map, required: true
  attr :v, :map, required: true
  attr :form, :any, required: true

  defp fix_form(%{fix: :brief} = assigns) do
    ~H"""
    <form class="fe" id="fx-brief" phx-submit="save_description">
      <textarea
        name="description"
        rows="3"
        aria-label={"Context for #{owner_name(@v)}"}
        placeholder={"What should #{owner_name(@v)} know about this task?"}
        phx-mounted={JS.focus()}
      >{@v.brief.draft}</textarea>
      <div class="fe-f">
        <.ghost_pill phx-click="cancel_editing">Cancel</.ghost_pill>
        <.submit pw={@card.primary == :submit_form}>Save</.submit>
      </div>
    </form>
    """
  end

  defp fix_form(%{fix: :result} = assigns) do
    assigns = assign(assigns, :kind, assigns.form.params["kind"])

    ~H"""
    <form class="fe" id="fx-result" phx-submit="attach_work_product">
      <input
        type="text"
        name="work_product[title]"
        value={@form[:title].value}
        required
        aria-label="Result title"
        placeholder="Title"
        phx-mounted={JS.focus()}
      />
      <input
        type="url"
        name="work_product[url]"
        value={@form[:url].value}
        aria-label="Link"
        placeholder="Link (optional)"
      />
      <textarea
        name="work_product[description]"
        rows="2"
        aria-label="Note"
        placeholder="Note (optional)"
      >{@form[:description].value}</textarea>
      <fieldset class="kc ui-advanced-only">
        <legend>Kind</legend>
        <label :for={{label, value} <- @v.results.kinds}>
          <input type="radio" name="work_product[kind]" value={value} checked={@kind == value} />
          <span>
            {label}
          </span>
        </label>
      </fieldset>
      <div class="fe-f">
        <.ghost_pill phx-click="cancel_work_product">Cancel</.ghost_pill>
        <.submit pw={@card.primary == :submit_form}>Attach</.submit>
      </div>
    </form>
    """
  end

  defp fix_form(%{fix: :pr} = assigns) do
    ~H"""
    <form class="fe" id="fx-pr" phx-submit="set_github_pr_url">
      <input
        type="text"
        name="url"
        required
        aria-label="Pull request link or number"
        placeholder="Pull request link or number"
        phx-mounted={JS.focus()}
      />
      <div class="fe-f">
        <.ghost_pill phx-click="cancel_pr_form">Cancel</.ghost_pill>
        <.submit pw={@card.primary == :submit_form}>Save</.submit>
      </div>
    </form>
    """
  end

  defp fix_form(assigns), do: ~H""

  defp truncate(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end
end
