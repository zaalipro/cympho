defmodule CymphoWeb.IssueLive.Sheet.Inspector do
  @moduledoc """
  The task sheet's inspector (spec 04 §A.5.3, R-A5, R-A24, R-A25, R-A59,
  R-A60, R-A65, R-A68, R-A71): the properties of a task, as tall as its rows,
  beside the document, and the Advanced "…" task menu of the page header.

  Pure function components over the `v` map of `CymphoWeb.IssueLive.Sheet.view/1`
  (R-A74); no database access. Popovers are `Rooms.pop/1`, opened and closed by
  JS commands; each option pushes an existing IssueLive.Show event. Viewers
  (`v.writable?` false) get static `.pv.ro` values, no popovers and no Ask,
  Check, Clear or Fix controls.

  On narrow screens (≤1180 px) the inspector is a bottom sheet:
  `open_sheet/0` and `close_sheet/0` (R-A68).
  """
  use CymphoWeb, :html

  import CymphoWeb.Components.Rooms

  alias CymphoWeb.IssueLive.Sheet.Facts
  alias CymphoWeb.IssueLive.Show.Helpers
  alias CymphoWeb.IssueLive.Show.RunProgress

  ## ── The narrow-screen sheet (R-A68) ───────────────────────────

  @doc "Shows the inspector as a bottom sheet (≤1180 px) and marks the details row expanded."
  def open_sheet do
    JS.add_class("is-sheet", to: "#insp")
    |> JS.set_attribute({"aria-expanded", "true"}, to: "#prow")
  end

  @doc "Closes the sheet, marks the details row collapsed and returns focus to it (scrim, close button)."
  def close_sheet do
    JS.remove_class("is-sheet", to: "#insp")
    |> JS.set_attribute({"aria-expanded", "false"}, to: "#prow")
    |> JS.focus(to: "#prow")
  end

  # Chained, never nested: `:has()` inside `:has()` is an invalid selector.
  @calm_body "body:has(#insp.is-sheet):not(:has(#insp .pop:not([hidden])))"

  @doc """
  `#insp`'s window Escape. It runs on every Escape, so it acts only on an open
  sheet, and an open popover inside the sheet takes the Escape first (its own
  binding closes it). Window bindings run in document order, `#insp` before
  its pops, so these selectors still see that pop open; the class goes last,
  after the selectors that read it.
  """
  def escape_sheet do
    JS.focus(to: @calm_body <> " #prow")
    |> JS.set_attribute({"aria-expanded", "false"}, to: @calm_body <> " #prow")
    |> JS.remove_class("is-sheet", to: @calm_body <> " #insp")
  end

  ## ── The inspector ─────────────────────────────────────────────

  attr :v, :map, required: true, doc: "the task sheet view model (`Sheet.view/1`)"
  attr :issue, :map, required: true, doc: "the task (`%{id}` is enough)"

  @doc """
  `aside#insp.insp` with three groups of rows (status and people; project and
  goal; cost, runs and the Advanced operator rows), then the sheet's scrim.
  """
  def inspector(assigns) do
    i = assigns.v.inspector

    assigns =
      assign(assigns,
        i: i,
        w?: assigns.v.writable?,
        ask_name: ask_name(assigns.v.owner),
        group2?: i.project != nil or i.goal != nil or i.due != nil,
        ready: Facts.task_readiness(i.ready, assigns.issue, assigns.v.owner.agent),
        open?: Map.get(assigns.issue, :status) not in [:done, :cancelled]
      )

    ~H"""
    <aside
      class="insp"
      id="insp"
      aria-label="Task details"
      phx-window-keydown={escape_sheet()}
      phx-key="Escape"
    >
      <div class="sh-h">
        <span class="grab" aria-hidden="true"></span>
        <b>Details</b>
        <button type="button" class="ib" aria-label="Close details" phx-click={close_sheet()}>
          <.r3_icon name="i-x" class="ico" />
        </button>
      </div>
      <dl class="pg">
        <div class="pr" id="pr-status">
          <dt>Status</dt>
          <dd>
            <.prop w?={@w?} row="status" label="Status">
              <:value>
                <span class="pv-v"><.status_glyph kind={@i.status.kind} />{@i.status.word}</span>
              </:value>
              <.status_options options={@i.status.options} />
            </.prop>
          </dd>
        </div>
        <div class="pr" id="pr-owner">
          <dt>Owner</dt>
          <dd class="ow">
            <.prop w?={@w?} row="owner" label="Owner" role="dialog">
              <:value><.owner_face owner={@v.owner} />{@v.owner.name || "Nobody"}</:value>
              <.owner_options owner={@v.owner} pick={@i.owner} />
            </.prop>
            <.private_chat_pill
              :if={@i.chat_href && @v.owner.type == :agent && @v.owner.agent}
              agent={@v.owner.agent}
              issue={@issue}
            />
          </dd>
        </div>
        <div class="pr" id="pr-priority">
          <dt>Priority</dt>
          <dd>
            <.prop w?={@w?} row="priority" label="Priority">
              <:value><.bars n={bar_count(@i.priority.bars)} />{@i.priority.word}</:value>
              <.priority_options value={@i.priority.value} />
            </.prop>
          </dd>
        </div>
        <div :if={@open?} class="pr ui-advanced-only" id="pr-work_mode">
          <dt>Begin with</dt>
          <dd>
            <.prop w?={@w?} row="work_mode" label="Begin with">
              <:value>{@i.work_mode.word}</:value>
              <.work_mode_options work_mode={@i.work_mode} />
            </.prop>
          </dd>
        </div>
      </dl>
      <dl :if={@group2?} class={["pg", !@i.project && !@i.goal && "ui-advanced-only"]}>
        <div :if={@i.project} class="pr" id="pr-project">
          <dt>Project</dt>
          <dd><.link_value link={@i.project} /></dd>
        </div>
        <div :if={@i.goal} class="pr" id="pr-goal">
          <dt>Goal</dt>
          <dd><.link_value link={@i.goal} /></dd>
        </div>
        <div :if={@i.due} class="pr ui-advanced-only" id="pr-due">
          <dt>Due</dt>
          <dd><span class="pv ro">{@i.due}</span></dd>
        </div>
      </dl>
      <dl class="pg">
        <div :if={@i.cost != []} class="pr" id="pr-cost">
          <dt>Cost</dt>
          <dd><span class="pv ro"><span><.segs segs={@i.cost} /></span></span></dd>
        </div>
        <div :if={@i.runs.total > 0} class="pr ui-simple-only" id="pr-runs-s">
          <dt>Runs</dt>
          <dd>
            <span class="pv ro">
              <span>
                {@i.runs.total} run{Helpers.count_suffix(@i.runs.total)}<span :if={
                  @i.runs.minutes && !@i.runs.truncated?
                }> · <span class="mono">{@i.runs.minutes} min</span></span>
              </span>
            </span>
          </dd>
        </div>
        <div class="pr ui-advanced-only" id="pr-runs">
          <dt>Runs</dt>
          <dd><.run_list runs={@i.runs} /></dd>
        </div>
        <div :if={@w? or @i.pr} class="pr ui-advanced-only" id="pr-pr">
          <dt>PR</dt>
          <dd><.pr_value w?={@w?} pr={@i.pr} ask_name={@ask_name} /></dd>
        </div>
        <div :if={@i.to_close != [] or @i.gaps != []} class="pr ui-advanced-only" id="pr-close">
          <dt>To close</dt>
          <dd>
            <.to_close w?={@w?} to_close={@i.to_close} gaps={@i.gaps} />
          </dd>
        </div>
        <div :if={@ready} class="pr ui-advanced-only" id="pr-ready">
          <dt>Ready</dt>
          <dd><.ready w?={@w?} ready={@ready} /></dd>
        </div>
        <div :if={@i.wake} class="pr ui-advanced-only" id="pr-wake">
          <dt>Wake</dt>
          <dd>
            <span class="pv ro">
              <span>
                {@i.wake.word}<span :if={@i.wake.stamp}> <span class="mono">{@i.wake.stamp}</span></span>
              </span>
            </span>
          </dd>
        </div>
        <div :if={@i.pinned?} class="pr ui-advanced-only" id="pr-next">
          <dt>Run next</dt>
          <dd><span class="pv ro">Pinned</span></dd>
        </div>
        <div :if={@i.docs != []} class="pr ui-advanced-only" id="pr-docs">
          <dt>Docs</dt>
          <dd>
            <details
              :for={doc <- @i.docs}
              class="dd"
              id={"doc-#{doc.id}"}
              phx-mounted={JS.ignore_attributes("open")}
            >
              <summary>{doc.title}<.r3_icon name="i-chev-down" class="ico" /></summary>
              <div>{doc.html}</div>
            </details>
          </dd>
        </div>
      </dl>
    </aside>
    <div class="sh-scrim" id="sh-scrim" aria-hidden="true" phx-click={close_sheet()}></div>
    """
  end

  # One property value: a popover trigger with its pop for members, a static
  # `.pv.ro` for viewers (S-19).
  attr :w?, :boolean, required: true
  attr :row, :string, required: true
  attr :label, :string, required: true
  attr :role, :string, default: "listbox", doc: "the pop's role and the trigger's aria-haspopup"
  slot :value, required: true
  slot :inner_block, required: true, doc: "the pop's body"

  defp prop(assigns) do
    ~H"""
    <span :if={!@w?} class="pv ro" id={"pv-" <> @row}>{render_slot(@value)}</span>
    <div :if={@w?} class="popw">
      <button
        type="button"
        class="pv"
        id={"pv-" <> @row}
        aria-haspopup={@role}
        aria-expanded="false"
        aria-controls={"pop-" <> @row}
        phx-click={open_pop("pop-" <> @row, "pv-" <> @row)}
      >
        {render_slot(@value)}<.r3_icon name="i-chev-down" class="ico cv dn" />
      </button>
      <.pop id={"pop-" <> @row} label={@label} role={@role}>
        {render_slot(@inner_block)}
      </.pop>
    </div>
    """
  end

  attr :options, :list, required: true

  defp status_options(assigns) do
    ~H"""
    <button
      :for={o <- @options}
      type="button"
      class="po"
      role="option"
      aria-selected={to_string(o.current?)}
      phx-click={pick("update_status", %{status: o.value}, o.current?, "pop-status")}
    >
      <.status_glyph kind={o.kind} />{o.word}<.r3_icon
        :if={o.current?}
        name="i-check"
        class="ico ck"
      />
    </button>
    """
  end

  attr :owner, :map, required: true, doc: "v.owner"
  attr :pick, :map, required: true, doc: "v.inspector.owner: %{options, search}"

  defp owner_options(assigns) do
    ~H"""
    <form class="pop-s" phx-change="search_assignee" phx-submit="search_assignee">
      <.r3_icon name="i-search" class="ico" />
      <input
        type="text"
        name="q"
        value={@pick.search}
        placeholder="Find a teammate"
        aria-label="Find a teammate"
        autocomplete="off"
        phx-debounce="150"
      />
    </form>
    <div role="listbox" aria-label="Owner">
      <button
        :for={o <- @pick.options}
        type="button"
        class="po"
        role="option"
        aria-selected={to_string(o.current?)}
        phx-click={pick("assign_issue", %{agent_id: o.id}, o.current?, "pop-owner")}
      >
        <.tav name={o.name} size={:sm} />{o.name}<small>{o.word}</small>
      </button>
      <button
        type="button"
        class="po"
        role="option"
        aria-selected={to_string(@owner.type == :none)}
        phx-click={pick("unassign_issue", %{}, @owner.type == :none, "pop-owner")}
      >
        <.tav size={:sm} none />Nobody
      </button>
    </div>
    <p :if={@pick.options == [] and @pick.search not in [nil, ""]} class="pop-err">
      Nobody matches
    </p>
    """
  end

  attr :value, :any, required: true, doc: "the current priority (atom or string)"

  defp priority_options(assigns) do
    assigns =
      assign(assigns,
        options:
          Enum.map(Cympho.Issues.Issue.priority_options(), fn p ->
            %{
              value: p,
              word: p |> to_string() |> String.capitalize(),
              current?: same?(p, assigns.value)
            }
          end)
      )

    ~H"""
    <button
      :for={o <- @options}
      type="button"
      class="po"
      role="option"
      aria-selected={to_string(o.current?)}
      phx-click={pick("update_priority", %{priority: o.value}, o.current?, "pop-priority")}
    >
      <.bars n={bar_count(o.value)} />{o.word}<.r3_icon
        :if={o.current?}
        name="i-check"
        class="ico ck"
      />
    </button>
    """
  end

  attr :work_mode, :map, required: true, doc: "%{value, word, options: [%{value, word}]}"

  defp work_mode_options(assigns) do
    ~H"""
    <button
      :for={o <- @work_mode.options}
      type="button"
      class="po"
      role="option"
      aria-selected={to_string(same?(o.value, @work_mode.value))}
      phx-click={
        pick(
          "update_work_mode",
          %{work_mode: o.value},
          same?(o.value, @work_mode.value),
          "pop-work_mode"
        )
      }
    >
      {o.word}<.r3_icon :if={same?(o.value, @work_mode.value)} name="i-check" class="ico ck" />
    </button>
    """
  end

  # An option pushes its event and closes its pop; the current one only closes.
  defp pick(_event, _value, true, pop), do: close_pop(pop)
  defp pick(event, value, _current?, pop), do: JS.push(event, value: value) |> close_pop(pop)

  defp same?(a, b), do: to_string(a) == to_string(b)

  attr :owner, :map, required: true

  defp owner_face(%{owner: %{type: :user}} = assigns) do
    ~H|<span class="av2 sm" data-i={initials(@owner.name)} aria-hidden="true"></span>|
  end

  defp owner_face(assigns) do
    ~H|<.tav name={@owner.name} size={:sm} none={@owner.type == :none} />|
  end

  attr :n, :integer, required: true

  defp bars(assigns) do
    ~H"""
    <span class="pri" aria-hidden="true"><i :for={k <- 1..4} class={k <= @n && "on"}></i></span>
    """
  end

  defp bar_count(n) when is_integer(n), do: n
  defp bar_count(:critical), do: 4
  defp bar_count(:high), do: 3
  defp bar_count(:medium), do: 2
  defp bar_count(_low), do: 1

  attr :link, :map, required: true, doc: "%{label, href}"

  defp link_value(assigns) do
    ~H"""
    <.link navigate={@link.href} class="pv lk">
      {@link.label}<.r3_icon name="i-chev-right" class="ico cv" />
    </.link>
    """
  end

  ## ── Runs (R-A25, R-A65) ───────────────────────────────────────

  attr :runs, :map,
    required: true,
    doc: "%{total, shown, truncated?, minutes, items, earlier, progress}"

  defp run_list(assigns) do
    ~H"""
    <p class="rp mono" id="issue-run-progress">
      {progress_text(@runs.progress)}
    </p>
    <ul :if={@runs.items != []} class="rl">
      <li :for={run <- @runs.items}><.run run={run} /></li>
    </ul>
    <details
      :if={@runs.earlier != []}
      class="rl-more"
      id="runs-more"
      phx-mounted={JS.ignore_attributes("open")}
    >
      <summary>
        {length(@runs.earlier)} earlier run{Helpers.count_suffix(length(@runs.earlier))}<.r3_icon
          name="i-chev-down"
          class="ico"
        />
      </summary>
      <ul class="rl">
        <li :for={run <- @runs.earlier}><.run run={run} /></li>
      </ul>
    </details>
    <p :if={@runs.truncated?} class="mono">Showing {@runs.shown} of {@runs.total}</p>
    """
  end

  attr :run, :map,
    required: true,
    doc: "%{id, n, glyph, label, duration, cost, agent, adapter, tokens, diag, summary, source}"

  defp run(assigns) do
    ~H"""
    <details class="run2" id={"run-#{@run.id}"} phx-mounted={JS.ignore_attributes("open")}>
      <summary>
        <.status_glyph kind={@run.glyph} />
        <span>Run {@run.n}</span>
        <span class="mono rdu">{@run.duration || @run.label}</span>
        <span class="mono rc">{@run.cost}</span>
      </summary>
      <div class="rd">
        <p :if={@run.agent || @run.adapter} class="mono">
          {[@run.agent, @run.adapter] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")}
        </p>
        <p :if={@run.tokens} class="mono">{@run.tokens}</p>
        <.diag :if={@run.diag} diag={@run.diag} id={"run-#{@run.id}-x"} />
        <p :if={@run.summary}>{@run.summary}</p>
        <p :if={@run.source}>{@run.source}</p>
      </div>
    </details>
    """
  end

  # A failed run's diagnostics (`Cympho.Adapters.Error.from_run/1`).
  attr :diag, :map, required: true, doc: "%{category, title, message, hint, detail}"
  attr :id, :string, required: true

  defp diag(assigns) do
    ~H"""
    <p>
      <b>{Helpers.adapter_error_category_label(@diag.category)}</b> · {@diag.title}
    </p>
    <p :if={@diag.message}>{@diag.message}</p>
    <p :if={@diag.hint}>{@diag.hint}</p>
    <details
      :if={@diag.detail not in [nil, ""]}
      class="rd-x"
      id={@id}
      phx-mounted={JS.ignore_attributes("open")}
    >
      <summary>Adapter details</summary>
      <pre>{@diag.detail}</pre>
    </details>
    """
  end

  # The progress line (R-A25) over the raw `@run_progress` state: nil is
  # "No run yet"; else "{label} · {detail} · Elapsed Ns · B bytes · C chunks".
  defp progress_text(nil), do: "No run yet"

  defp progress_text(state) do
    p = RunProgress.presentation(state)

    [
      p.label,
      p.detail,
      p.elapsed && "Elapsed #{p.elapsed}s",
      state.sample && "#{state.sample.bytes} bytes · #{state.sample.chunks} chunks"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  ## ── PR (R-A60, F-52) ──────────────────────────────────────────

  attr :w?, :boolean, required: true
  attr :pr, :map, default: nil, doc: "nil | %{href, label, quality, repair, nudge?}"
  attr :ask_name, :string, required: true

  # A viewer reads the link and every quality detail in place (R-A71, S-19).
  defp pr_value(%{w?: false} = assigns) do
    ~H"""
    <a class="pv lk" id="pv-pr" href={@pr.href} target="_blank" rel="noopener">
      {@pr.label}<.r3_icon name="i-ext" class="ico cv" />
    </a>
    <.pr_detail pr={@pr} />
    """
  end

  defp pr_value(assigns) do
    ~H"""
    <div class="popw">
      <button
        type="button"
        class="pv"
        id="pv-pr"
        aria-haspopup="dialog"
        aria-expanded="false"
        aria-controls="pop-pr"
        phx-click={open_pop("pop-pr", "pv-pr")}
      >
        <span :if={@pr} id="pr-l">{@pr.label}</span><span :if={!@pr} id="pr-l" class="dim">Set</span>
        <.r3_icon :if={@pr} name="i-chev-down" class="ico cv dn" /><.r3_icon
          :if={!@pr}
          name="i-plus"
          class="ico cv"
        />
      </button>
      <.pop id="pop-pr" label="Pull request" align={:end}>
        <form
          class="pp"
          id="pr-form"
          phx-submit={JS.push("set_github_pr_url") |> close_pop("pop-pr")}
        >
          <p class="pp-h">Pull request</p>
          <a :if={@pr} class="lnk" id="pr-open" href={@pr.href} target="_blank" rel="noopener">
            Open {@pr.label}<.r3_icon name="i-ext" class="ico" />
          </a>
          <.pr_detail :if={@pr} pr={@pr} />
          <div :if={@pr} class="pp-t">
            <button type="button" class="pl" id="pr-check" phx-click="check_github_pr_quality">
              Check
            </button>
            <.inline_confirm
              id="pr-clear"
              label="Clear"
              question="Clear the PR?"
              trigger_class="pl"
              confirm={JS.push("clear_github_pr_number")}
            />
            <button
              :if={@pr.nudge?}
              type="button"
              class="pl"
              id="pr-ask"
              phx-click="queue_contract_nudge"
              phx-value-contract="pr_quality"
            >
              Ask {@ask_name} to fix
            </button>
          </div>
          <input
            type="text"
            name="url"
            inputmode="url"
            value={@pr && @pr.href}
            placeholder="https://github.com/…/pull/12 or 12"
            aria-label="Pull request link or number"
            autocomplete="off"
          />
          <div class="pp-f">
            <button type="button" class="pl" phx-click={close_pop("pop-pr")}>Cancel</button>
            <button type="submit" class="pl fill">Save</button>
          </div>
        </form>
      </.pop>
    </div>
    """
  end

  # Quality, gaps ("label: detail", `Helpers.pr_quality_gaps/1` maps) and the
  # repair packet (`Helpers.pr_repair_packet/1`): read-only, for every role.
  attr :pr, :map, required: true

  defp pr_detail(assigns) do
    ~H"""
    <div :if={@pr.quality} class="pr-q">
      <span>
        <b>{@pr.quality.status_label}</b><span :if={@pr.quality.checked} class="mono"> · {@pr.quality.checked}</span>
      </span>
      <span :if={@pr.quality.summary}>{@pr.quality.summary}</span>
    </div>
    <ul :if={@pr.quality && @pr.quality.gaps != []} class="pr-g">
      <li :for={gap <- @pr.quality.gaps}>{gap["label"]}: {gap["detail"]}</li>
    </ul>
    <details :if={@pr.repair} class="pr-rp" id="pr-repair" phx-mounted={JS.ignore_attributes("open")}>
      <summary>Repair packet<.r3_icon name="i-chev-down" class="ico" /></summary>
      <p>Branch <span class="mono">{@pr.repair.branch_name}</span></p>
      <p>Title <span class="mono">{@pr.repair.title}</span></p>
      <p>Missing: {Enum.join(Helpers.pr_repair_missing_fields(@pr.repair), ", ")}</p>
      <pre>{Helpers.pr_repair_commands(@pr.repair)}</pre>
      <pre>{@pr.repair.body_template}</pre>
    </details>
    """
  end

  ## ── To close and Ready ────────────────────────────────────────

  attr :w?, :boolean, required: true

  attr :to_close, :list,
    required: true,
    doc: "[%{key, label, ask: nil | %{key, label}}]: ask.key is the review nudge"

  attr :gaps, :list,
    required: true,
    doc: "[%{key, label, ask: nil | %{key, label}}]: ask.key is the contract"

  defp to_close(assigns) do
    ~H"""
    <button
      type="button"
      class="pv"
      id="pv-close"
      aria-expanded="false"
      aria-controls="tc-l"
      phx-click={toggle("tc-l")}
    >
      {close_word(@to_close, @gaps)}<.r3_icon name="i-chev-down" class="ico cv dn" />
    </button>
    <ul class="tcl" id="tc-l" hidden>
      <li :for={row <- @to_close}>
        {row.label}
        <button
          :if={@w? && row.ask}
          type="button"
          class="lnk"
          phx-click="queue_review_nudge"
          phx-value-key={row.ask.key}
        >
          {row.ask.label}
        </button>
      </li>
      <li :for={gap <- @gaps}>
        {gap.label}
        <button
          :if={@w? && gap.ask}
          type="button"
          class="lnk"
          phx-click="queue_contract_nudge"
          phx-value-contract={gap.ask.key}
        >
          {gap.ask.label}
        </button>
      </li>
    </ul>
    """
  end

  defp close_word([], gaps), do: "#{length(gaps)} gap#{Helpers.count_suffix(length(gaps))}"
  defp close_word(to_close, _gaps), do: "#{length(to_close)} left"

  attr :w?, :boolean, required: true
  attr :ready, :map, required: true, doc: "Facts.readiness/2: %{label, routes_to, items}"

  defp ready(%{ready: %{items: [], routes_to: nil}} = assigns) do
    ~H|<span class="pv ro" id="pv-ready">{@ready.label}</span>|
  end

  defp ready(assigns) do
    ~H"""
    <button
      type="button"
      class="pv"
      id="pv-ready"
      aria-expanded="false"
      aria-controls="rdy-l"
      phx-click={toggle("rdy-l")}
    >
      {@ready.label}<.r3_icon name="i-chev-down" class="ico cv dn" />
    </button>
    <ul class="rdy" id="rdy-l" hidden>
      <li :if={@ready.routes_to}>{@ready.routes_to}</li>
      <li :for={item <- @ready.items}>
        {item.text}
        <.link :if={@w? && item.href} navigate={item.href} class="lnk">
          {item.href_label}<.r3_icon name="i-chev-right" class="ico" />
        </.link>
      </li>
    </ul>
    """
  end

  defp toggle(list_id) do
    JS.toggle_attribute({"hidden", "hidden"}, to: "#" <> list_id)
    |> JS.toggle_attribute({"aria-expanded", "true", "false"})
  end

  # "Ask {A}": the owner agent's name, else a plain word.
  defp ask_name(%{type: :agent, name: name}) when is_binary(name), do: name
  defp ask_name(_owner), do: "the agent"

  ## ── The "…" task menu (header end, Advanced) ──────────────────

  attr :v, :map, required: true, doc: "the task sheet view model; reads `v.menu`"

  @doc """
  The Advanced "…" task menu in the deep header's end slot. Items are
  `%{id, label, icon, kind, event, values, href, text, question}`:
  `:event` pushes, `:nav` navigates, `:copy` copies `text` (CopyToClipboard),
  `:confirm` asks first (S10), `:pop` opens another popover (`pop`, `trigger`).
  """
  def task_menu(assigns) do
    ~H"""
    <div :if={@v.menu != []} class="popw ui-advanced-only" id="task-menu-w" phx-hook="CopyToClipboard">
      <button
        type="button"
        class="ib kebab"
        id="task-menu-b"
        aria-label="Task actions"
        aria-haspopup="menu"
        aria-expanded="false"
        aria-controls="task-menu"
        phx-click={open_pop("task-menu", "task-menu-b")}
      >
        <.r3_icon name="i-more" class="ico" />
      </button>
      <.pop id="task-menu" label="Task actions" role="menu" align={:end}>
        <div :for={group <- Enum.chunk_by(@v.menu, &(&1.kind == :copy))} class="pg" role="group">
          <.menu_entry :for={item <- group} item={item} />
        </div>
      </.pop>
    </div>
    """
  end

  attr :item, :map, required: true

  defp menu_entry(%{item: %{kind: :nav}} = assigns) do
    ~H"""
    <.link navigate={@item.href} class="po" role="menuitem" id={"tm-#{@item.id}"}>
      <.item_icon icon={@item[:icon]} />{@item.label}
    </.link>
    """
  end

  defp menu_entry(%{item: %{kind: :copy}} = assigns) do
    ~H"""
    <button
      type="button"
      class="po"
      role="menuitem"
      id={"tm-#{@item.id}"}
      data-copy-text={@item.text}
    >
      <.item_icon icon={@item[:icon]} />{@item.label}
    </button>
    """
  end

  defp menu_entry(%{item: %{kind: :confirm}} = assigns) do
    ~H"""
    <.inline_confirm
      id={"tm-#{@item.id}"}
      label={@item.label}
      question={@item.question}
      icon={@item[:icon]}
      trigger_class="po"
      confirm={JS.push(@item.event, value: @item[:values] || %{}) |> close_pop("task-menu")}
    />
    """
  end

  defp menu_entry(%{item: %{kind: :pop}} = assigns) do
    ~H"""
    <button
      type="button"
      class="po"
      role="menuitem"
      id={"tm-#{@item.id}"}
      phx-click={close_pop("task-menu") |> open_pop(@item.pop, @item.trigger)}
    >
      <.item_icon icon={@item[:icon]} />{@item.label}
    </button>
    """
  end

  defp menu_entry(%{item: %{kind: :event}} = assigns) do
    ~H"""
    <button
      type="button"
      class="po"
      role="menuitem"
      id={"tm-#{@item.id}"}
      phx-click={JS.push(@item.event, value: @item[:values] || %{}) |> close_pop("task-menu")}
    >
      <.item_icon icon={@item[:icon]} />{@item.label}
    </button>
    """
  end

  attr :icon, :string, default: nil

  defp item_icon(assigns), do: ~H|<.r3_icon :if={@icon} name={@icon} class="ico" />|
end
