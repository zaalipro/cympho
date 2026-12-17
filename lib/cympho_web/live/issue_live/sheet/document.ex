defmodule CymphoWeb.IssueLive.Sheet.Document do
  @moduledoc """
  The task sheet's document column (`article.doc` on `/issues/:id`): the head
  (eyebrow, title, execution plate, Why? well, flash), the brief, Results,
  native to-dos, sub-tasks, the Advanced swarm monitor, the task thread with
  its scoped composer, and the narrow-screen details row.

  Every component renders the `v` map of `CymphoWeb.IssueLive.Sheet.view/1`
  (spec 04 §A.5.3, R-A74) and nothing else: no database access. Write
  controls render only when `v.writable?` (R-A71); admin ones only when
  `v.admin?`. Class names follow `task.css` and `rooms.css`.
  """
  use CymphoWeb, :html

  import CymphoWeb.Components.Rooms

  alias CymphoWeb.IssueLive.Sheet.Inspector
  alias CymphoWeb.IssueLive.Show.Helpers

  ## ── Head: eyebrow, title, plate, Why?, flash ──────────────────

  attr :v, :map, required: true
  attr :flash, :map, default: %{}

  @doc """
  The eyebrow, the title (click to rename), the legacy alias anchors, the
  execution plate with its one Why?, "Choose owner" and the Start picker, the
  Why? well and the flash line.
  """
  def doc_head(assigns) do
    assigns = assign(assigns, :editing?, assigns.v.writable? and assigns.v.editing_title?)

    ~H"""
    <p :if={@v.eyebrow != []} class="eyb mono"><.segs segs={@v.eyebrow} /></p>
    <h1 class="ttl" id="ttl-h" hidden={@editing?}>
      <%= if @v.writable? do %>
        <button type="button" class="ttl-b" phx-click="start_editing" phx-value-field="title">
          {@v.title}
        </button>
      <% else %>
        {@v.title}
      <% end %>
    </h1>
    <form :if={@editing?} id="ttl-f" class="ttl-f" phx-submit="save_title">
      <input
        id="ttl-i"
        class="ttl-i"
        type="text"
        name="title"
        value={@v.title}
        aria-label="Task title"
        autocomplete="off"
        required
        phx-keydown="cancel_editing"
        phx-key="Escape"
        phx-mounted={JS.focus()}
      />
      <div class="bed-f">
        <button type="button" class="pl" phx-click="cancel_editing">Cancel</button>
        <button type="submit" class="pl fill">Save</button>
      </div>
    </form>
    <span id="issue-agent-panel" class="anc"></span>
    <span id="issue-ceo-flow-checklist" class="anc"></span>
    <.exec_plate id="plate" name={@v.plate.initials} tile={@v.plate.tile} live={@v.plate.live?}>
      <:line>
        <b>{@v.plate.lead}</b><span :if={@v.plate.rest != []} class="dt2"> · </span><span
          :if={@v.plate.rest != []}
          class="p2"
        ><.segs segs={@v.plate.rest} /></span>
      </:line>
      <:tail>
        <.why_button controls="why-t" lines={@v.plate.why} />
        <button
          :if={@v.plate.assign? and @v.writable?}
          type="button"
          class="why-b act"
          aria-haspopup="dialog"
          aria-controls="pop-owner"
          aria-expanded="false"
          phx-click={Inspector.open_sheet() |> open_pop("pop-owner", "pv-owner")}
        >
          Choose owner
        </button>
        <.start_picker :if={@v.writable? and @v.start.show?} start={@v.start} />
      </:tail>
    </.exec_plate>
    <.why_well id="why-t" lines={@v.plate.why} />
    <.flash_line flash={@flash} />
    """
  end

  attr :start, :map, required: true

  # R-A58: the Start picker. The trigger is Advanced, and shows only when a
  # start can work and the task is not in review (`pill?`); the pop always
  # renders and is not mode-gated, so a server-opened picker (`open?`, e.g. the
  # verification gate) shows in Simple too, and closing it tells the server.
  defp start_picker(assigns) do
    ~H"""
    <div class="popw" id="start-w">
      <button
        :if={@start.pill?}
        type="button"
        id="start-b"
        class="why-b act ui-advanced-only"
        aria-haspopup="dialog"
        aria-controls="pop-start"
        aria-expanded={to_string(@start.open?)}
        phx-click={open_pop("pop-start", "start-b")}
      >
        Start…
      </button>
      <.pop
        id="pop-start"
        label="Start an agent"
        open={@start.open?}
        trigger="start-b"
        on_close={@start.open? && JS.push("toggle_agent_panel") |> close_pop("pop-start")}
      >
        <p :if={@start.disabled_reason} class="pop-err">{@start.disabled_reason}</p>
        <p :if={!@start.disabled_reason and @start.options == []} class="pop-err">
          No idle agents available.
        </p>
        <%!-- The pop always closes itself on Start: an open done in the browser
             (its trigger, or the server's "rooms:open") outlives server patches,
             so the server's `hidden` alone would not close it. --%>
        <form
          :if={!@start.disabled_reason and @start.options != []}
          id="start-f"
          phx-submit={JS.push("spawn_agent") |> close_pop("pop-start")}
        >
          <label :for={option <- @start.options} class="st-o">
            <input
              type="radio"
              name="agent_id"
              value={option.id}
              checked={option.id == @start.default}
              required
            />
            <span>{option.name}</span><small :if={option.sub}>{option.sub}</small>
          </label>
          <button type="submit" class="pl fill">Start</button>
        </form>
      </.pop>
    </div>
    """
  end

  ## ── Brief ──────────────────────────────────────────────────────

  attr :v, :map, required: true

  @doc """
  The brief (long text folds with "Show all"), or the dashed "Add context" row
  for members; its editor `form#bed` when `v.brief.editor == :brief`.
  """
  def brief(assigns) do
    brief = assigns.v.brief
    writable? = assigns.v.writable?

    assigns =
      assign(assigns,
        brief: brief,
        editing?: writable? and brief.editor == :brief,
        # R-A22/R-A55: the review card's owner_request row is the brief's home,
        # open or not, so the region adds no second "Add context".
        in_card?: brief.editor == :card or brief_row_in_card?(assigns.v),
        owner: assigns.v.owner.name
      )

    ~H"""
    <section
      :if={@brief.text || (@v.writable? and not @in_card?)}
      id="brief"
      class="brf"
      aria-label="Brief"
    >
      <%= if @editing? do %>
        <form id="bed" class="bed" phx-submit="save_description">
          <textarea
            id="bed-i"
            name="description"
            aria-label={if @owner, do: "Context for #{@owner}", else: "Task brief"}
            placeholder={
              if @owner,
                do: "What should #{@owner} know about this task?",
                else: "What should the owner know about this task?"
            }
            phx-hook="AutoGrow"
            phx-mounted={JS.focus()}
            phx-keydown="cancel_editing"
            phx-key="Escape"
          >{@brief.draft}</textarea>
          <div class="bed-f">
            <button
              :if={@brief.template}
              type="button"
              class="pl ui-advanced-only"
              phx-click={template_event(@brief.template)}
            >
              Use template
            </button>
            <button type="button" class="pl" phx-click="cancel_editing">Cancel</button>
            <button type="submit" class="pl fill">Save</button>
          </div>
        </form>
      <% else %>
        <p
          :if={@brief.text}
          class={["brf-t", @brief.long? && "clamp"]}
          role={@v.writable? && "button"}
          tabindex={@v.writable? && "0"}
          phx-click={@v.writable? && "start_editing"}
          phx-keydown={@v.writable? && "start_editing"}
          phx-key={@v.writable? && "Enter"}
          phx-value-field={@v.writable? && "description"}
          phx-no-format
        >{@brief.text}</p>
        <button
          :if={@brief.text && @brief.long?}
          type="button"
          class="brf-more"
          phx-click={JS.toggle_class("clamp", to: "#brief .brf-t")}
        >
          Show all
        </button>
        <button
          :if={!@brief.text and @v.writable? and @brief.editor == :none}
          type="button"
          id="addc"
          class="addc"
          phx-click="start_editing"
          phx-value-field="description"
        >
          <span class="plus" aria-hidden="true"><.r3_icon name="i-plus" /></span>Add context
        </button>
      <% end %>
    </section>
    """
  end

  defp brief_row_in_card?(%{card: %{kind: :review, rows: rows}}),
    do: Enum.any?(rows, &(&1.key == :owner_request))

  defp brief_row_in_card?(_v), do: false

  defp template_event(:delivery), do: "draft_delivery_brief_repair"
  defp template_event(:owner), do: "draft_owner_brief_repair"

  ## ── Results ────────────────────────────────────────────────────

  attr :v, :map, required: true
  attr :form_value, :any, default: nil, doc: "the attach form's values (`@work_product_form`)"

  @doc """
  `section#deliverables` "Results": the task's results (a link out, or a
  document that opens in place), the quiet "Attach result" / "Set PR link"
  pills (R-A55) and, when open here, the attach form or the PR form.
  """
  def results(assigns) do
    results = assigns.v.results
    form = if assigns.v.writable?, do: results.form, else: :none

    assigns =
      assign(assigns,
        items: results.items,
        actions: if(assigns.v.writable?, do: results.actions, else: []),
        form: form,
        kinds: results.kinds
      )

    ~H"""
    <section
      :if={@items != [] or @actions != [] or @form in [:attach, :pr]}
      id="deliverables"
      class="res"
      aria-labelledby="res-h"
    >
      <h2 class="res-h" id="res-h">
        Results<span :if={@items != []} class="mono">{length(@items)}</span>
      </h2>
      <div :if={@actions != []} class="res-a">
        <.result_action :for={action <- @actions} action={action.action} />
      </div>
      <.result_row :for={item <- @items} item={item} />
      <%= if @form == :attach do %>
        <span id="issue-work-product-form" class="anc"></span>
        <form id="attach-result" class="res-f" phx-submit="attach_work_product">
          <input
            type="text"
            name="work_product[title]"
            value={field_value(@form_value, :title)}
            aria-label="Result title"
            placeholder="Result title"
            required
            phx-mounted={JS.focus()}
          />
          <input
            type="url"
            name="work_product[url]"
            value={field_value(@form_value, :url)}
            aria-label="Link"
            placeholder="Link (optional)"
          />
          <textarea
            name="work_product[description]"
            rows="3"
            aria-label="Note"
            placeholder="Note (optional)"
          >{field_value(@form_value, :description)}</textarea>
          <fieldset :if={@kinds != []} class="kc ui-advanced-only">
            <legend>Kind</legend>
            <label :for={{label, value} <- @kinds}>
              <input
                type="radio"
                name="work_product[kind]"
                value={value}
                checked={to_string(field_value(@form_value, :kind)) == value}
              /><span>{label}</span>
            </label>
          </fieldset>
          <div class="bed-f">
            <button type="button" class="pl" phx-click="cancel_work_product">Cancel</button>
            <button type="submit" class="pl fill">Attach</button>
          </div>
        </form>
      <% end %>
      <%= if @form == :pr do %>
        <span id="issue-github-pr" class="anc"></span>
        <form id="res-pr" class="res-pr" phx-submit="set_github_pr_url">
          <input
            type="text"
            name="url"
            aria-label="Pull request link or number"
            placeholder="Pull request link or number"
            autocomplete="off"
            required
            phx-mounted={JS.focus()}
          />
          <div class="bed-f">
            <button type="button" class="pl" phx-click="cancel_pr_form">Cancel</button>
            <button type="submit" class="pl fill">Save</button>
          </div>
        </form>
      <% end %>
    </section>
    """
  end

  attr :action, :string, required: true

  defp result_action(%{action: "work_product"} = assigns) do
    ~H"""
    <button
      type="button"
      id="res-attach"
      class="pl"
      phx-click="resolve_review_gate"
      phx-value-action="work_product"
    >
      Attach result
    </button>
    """
  end

  defp result_action(%{action: "code_reference"} = assigns) do
    ~H"""
    <button
      type="button"
      id="res-pr-b"
      class="pl"
      phx-click="resolve_review_gate"
      phx-value-action="code_reference"
    >
      Set PR link
    </button>
    """
  end

  attr :item, :map, required: true

  # A result with a link opens it in a new tab; one without opens in place.
  defp result_row(assigns) do
    item = assigns.item

    meta =
      [Map.get(item, :sub), Map.get(item, :stamp)]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" · ")

    assigns = assign(assigns, meta: meta, body: Map.get(item, :body))

    ~H"""
    <a :if={@item.href} class="res-r" href={@item.href} target="_blank" rel="noopener">
      <.r3_icon name="i-doc" /><b>{@item.title}</b><span :if={@meta != ""} class="mono">{@meta}</span>
      <.r3_icon name="i-external" />
    </a>
    <details
      :if={!@item.href}
      id={"deliverable-#{@item.id}"}
      class="res-r"
      phx-mounted={JS.ignore_attributes("open")}
    >
      <summary>
        <.r3_icon name="i-doc" /><b>{@item.title}</b><span :if={@meta != ""} class="mono">{@meta}</span>
        <.r3_icon name="i-chev-down" />
      </summary>
      <p class="res-b">{@body || "Nothing was attached to read here."}</p>
    </details>
    """
  end

  defp field_value(nil, _field), do: nil
  defp field_value(form, field), do: form[field] && form[field].value

  ## ── Native to-dos, sub-tasks, swarm ────────────────────────────

  attr :v, :map, required: true

  @doc "The native agent's to-do list (`native-todos` document), in both modes."
  def todos(assigns) do
    ~H"""
    <section
      :if={@v.todos}
      id="native-todos"
      class="todo-w"
      data-testid="native-todos"
      aria-labelledby="todo-h"
    >
      <h2 id="todo-h">{@v.todos.title}</h2>
      <pre>{@v.todos.body}</pre>
    </section>
    """
  end

  attr :v, :map, required: true

  @doc """
  `section#subtasks`: one task reference per child (depth ≤ 3, indented).
  Advanced adds "Queue runnable" and, on pinned children, "Focus queued" with
  "Copy command" and "Clear" (direct children only, R-A64, R-A71).
  """
  def subtasks(assigns) do
    open = Enum.count(assigns.v.subtasks, &(&1.ref.status not in [:done, :cancelled]))
    assigns = assign(assigns, :open, open)

    ~H"""
    <section
      :if={@v.subtasks != []}
      id="subtasks"
      class="sub"
      aria-labelledby="sub-h"
      phx-hook="CopyToClipboard"
    >
      <h2 id="sub-h">Sub-tasks<span :if={@open > 0} class="mono">{@open} open</span></h2>
      <button
        :if={@v.writable? and @open > 0}
        type="button"
        class="pl ui-advanced-only"
        phx-click="resolve_review_gate"
        phx-value-action="queue_child_dispatch"
      >
        Queue runnable
      </button>
      <ul>
        <li :for={sub <- @v.subtasks} data-depth={sub.depth}>
          <.task_ref ref={sub.ref} />
          <span :if={sub.pinned?} class="tg ui-advanced-only">Focus queued</span>
          <button
            :if={sub.pinned? and sub.direct? and @v.writable? and sub.copy_command}
            type="button"
            class="lnk ui-advanced-only"
            data-copy-text={sub.copy_command}
          >
            Copy command
          </button>
          <button
            :if={sub.pinned? and sub.direct? and @v.writable?}
            type="button"
            class="lnk ui-advanced-only"
            phx-click="clear_child_dispatch_focus"
            phx-value-issue-id={sub.issue_id}
          >
            Clear
          </button>
        </li>
      </ul>
    </section>
    """
  end

  attr :v, :map, required: true
  attr :issue, :map, required: true
  attr :child_tree, :list, default: []
  attr :swarm_events, :list, default: []

  @doc "The Advanced swarm monitor (the existing panel), closed by default; swarm tasks only."
  def swarm(assigns) do
    ~H"""
    <details
      :if={@v.swarm?}
      id="swarm"
      class="adv-x ui-advanced-only"
      phx-mounted={JS.ignore_attributes("open")}
    >
      <summary>Swarm<.r3_icon name="i-chev-down" /></summary>
      <CymphoWeb.IssueLive.Show.SwarmPanel.swarm_panel
        issue={@issue}
        child_tree={@child_tree}
        swarm_events={@swarm_events}
      />
    </details>
    """
  end

  ## ── Task thread and composer ───────────────────────────────────

  attr :v, :map, required: true

  @doc """
  `section#thread`: "Task thread" with the mono task id, the folded earlier
  messages, the visible ones, then the scoped composer (S1) for members or
  "View only" for viewers.
  """
  def thread(assigns) do
    earlier = length(assigns.v.thread.earlier)
    assigns = assign(assigns, :earlier, earlier)

    ~H"""
    <section id="thread" class="thr" aria-labelledby="thr-h">
      <h2 class="thr-h" id="thr-h">Task thread <span class="idb mono">{@v.id}</span></h2>
      <details
        :if={@earlier > 0}
        id="thread-earlier"
        class="earlier"
        phx-mounted={JS.ignore_attributes("open")}
      >
        <summary>
          <span>{@earlier} earlier {if @earlier == 1, do: "message", else: "messages"}</span>
          <.r3_icon name="i-chev-down" />
        </summary>
        <ol class="tl">
          <.message :for={msg <- @v.thread.earlier} msg={msg} admin?={@v.admin?} />
        </ol>
      </details>
      <ol :if={@v.thread.visible != []} class="tl">
        <.message :for={msg <- @v.thread.visible} msg={msg} admin?={@v.admin?} />
      </ol>
      <span id="issue-comments" class="anc"></span>
      <%= if @v.writable? do %>
        <.scoped_composer
          id="task-composer"
          scope={@v.composer.scope}
          draft_key={@v.composer.draft_key}
          event="add_comment"
          name="comment[body]"
          textarea_id={@v.composer.textarea_id}
          badge={@v.composer.badge}
          placeholder="Add a task update"
          label={"Add a task update on #{@v.id} (everyone on the task sees it)"}
          verb="Post"
          hint={@v.composer.hint}
          mentions={@v.composer.mentions}
        >
          <:extra>
            <button
              type="button"
              id="tpl-b"
              class="pl ui-advanced-only"
              aria-haspopup="menu"
              aria-controls="pop-tpl"
              aria-expanded="false"
              phx-click={open_pop("pop-tpl", "tpl-b")}
            >
              Templates
            </button>
          </:extra>
        </.scoped_composer>
        <%!-- The pop is a div, so it cannot sit in the composer's hint paragraph;
             it hangs from the composer's end, under the Templates pill. --%>
        <div class="popw ui-advanced-only">
          <.pop id="pop-tpl" label="Comment templates" role="menu" align={:end}>
            <button
              :for={template <- Helpers.comment_templates()}
              type="button"
              class="po"
              role="menuitem"
              phx-click={
                JS.push("use_comment_template", value: %{template: template.key})
                |> close_pop("pop-tpl")
              }
            >
              {template.label}<small>{template.hint}</small>
            </button>
          </.pop>
        </div>
      <% else %>
        <p class="ro-line">View only</p>
      <% end %>
    </section>
    """
  end

  attr :msg, :map, required: true
  attr :admin?, :boolean, default: false

  # A task message (face, author line, Markdown body) or a one-line system entry.
  defp message(%{msg: %{type: :sys}} = assigns) do
    ~H"""
    <li class="tm sys" id={"m-#{@msg.id}"}>
      <p>{@msg.html}<span :if={@msg.stamp} class="mono"> · {@msg.stamp}</span></p>
    </li>
    """
  end

  defp message(assigns) do
    ~H"""
    <li class="tm" id={"m-#{@msg.id}"}>
      <span :if={@msg.face == :agent} class="tav" data-i={@msg.initials} aria-hidden="true"></span>
      <span :if={@msg.face == :person} class="av2" data-i={@msg.initials} aria-hidden="true"></span>
      <div>
        <p class="mh">
          <b>{@msg.by}</b><span :if={@msg.stamp} class="mono">{@msg.stamp}</span><span
            :if={@msg.tag}
            class="tg"
          >{@msg.tag}</span><span :if={@admin? and @msg.deletable?} class="ui-advanced-only"><.inline_confirm
            id={"del-#{@msg.id}"}
            label="Delete"
            question="Delete this message?"
            trigger_class="lnk"
            confirm={JS.push("delete_comment", value: %{id: @msg.id})}
          /></span>
        </p>
        <div class="mb">{@msg.html}</div>
      </div>
    </li>
    """
  end

  ## ── Narrow screens: the details row ────────────────────────────

  attr :v, :map, required: true

  @doc """
  `button#prow` (≤1180 px only, CSS): "{stage} · {owner} · {priority}" opens
  the inspector as a bottom sheet and focuses its close button (R-A68).
  """
  def prow(assigns) do
    ~H"""
    <button
      type="button"
      id="prow"
      class="prow nar"
      aria-controls="insp"
      aria-expanded="false"
      phx-click={Inspector.open_sheet() |> JS.focus(to: "#insp .sh-h .ib")}
    >
      <span>{@v.prow}</span> <.r3_icon name="i-chev-right" />
    </button>
    """
  end
end
