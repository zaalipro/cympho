defmodule CymphoWeb.MonitorLive.Files do
  @moduledoc """
  Monitor's local files: the storage breakdown, the cleanup dialog and the
  recent cleanup log.

  Function components over plain read-model maps: `@storage` from
  `Cympho.Monitor.storage_rows/2` and `@inventory` from `Cympho.Monitor.Storage.scan/1`.
  They render no path, fingerprint or issue id, and every event names an action,
  never a file: the LiveView keeps the reviewed inventory and `Storage.clean/5`
  rechecks it. Unknown sizes read "Not measured", never zero, and nothing is
  subtracted from the server's disk totals (the homes may sit on another volume).
  """
  use CymphoWeb, :html

  # Cleanup is refused on an inventory older than 120 s.
  @ttl 120
  @log 10
  @gib 1024 * 1024 * 1024
  @mib 1024 * 1024

  ## ── Storage breakdown ─────────────────────────────────────────

  attr :data, :map, default: nil
  attr :inventory, :map, default: nil
  attr :storage, :map, default: nil
  attr :scanning?, :boolean, default: false
  attr :group, :atom, default: :harness

  def storage(assigns) do
    inv = assigns.inventory
    claude = harness(assigns.storage, :claude_code)
    {parts, total, partial?} = footprint(inv)

    assigns =
      assign(assigns,
        parts: parts,
        total: total,
        partial?: partial?,
        free: get_in(assigns.data || %{}, [:current, :disk, :available]),
        cache: (managed?(claude) && claude.eligible_cache_bytes) || 0,
        notice: storage_notice(assigns.data, inv, assigns.scanning?),
        hold: assigns.scanning? || hold(assigns.data, inv),
        harnesses: (assigns.storage && assigns.storage.harnesses) || [],
        agents: (assigns.storage && assigns.storage.agents) || [],
        log: (inv && Enum.take(inv[:log] || [], @log)) || []
      )

    ~H"""
    <section id="monitor-storage" class="paper mon-store" aria-labelledby="monitor-storage-t">
      <div class="mon-store-h">
        <div>
          <%!-- Focus returns here when a cleanup dialog closes, even if its opener has gone. --%>
          <h2 class="h2" id="monitor-storage-t" tabindex="-1">
            Cympho on disk <span class="muted">· {footprint_total(@total, @partial?)}</span>
          </h2>
          <p class="mon-sub">
            <span :if={@free}>{size(@free)} free on the app's disk</span><span :if={
              @free && @inventory
            }> · </span><span :if={@inventory}>scanned {clock(@inventory.at)}</span>
          </p>
        </div>
        <div class="mon-acts">
          <button
            :if={@cache > 0}
            id="monitor-storage-review"
            type="button"
            class="pl"
            phx-click={JS.push_focus(to: "#monitor-storage-t") |> JS.push("review_cache")}
            disabled={@hold != nil}
          >
            Review cleanup · {size(@cache)}
          </button>
          <button
            id="monitor-scan"
            type="button"
            class="pl"
            phx-click="scan"
            disabled={@scanning?}
          >
            {if @scanning?, do: "Scanning…", else: "Rescan"}
          </button>
        </div>
      </div>

      <p :if={@notice} class="mon-file-note" role="status">{@notice}</p>

      <table :if={@parts != []} class="mon-file-kinds">
        <caption class="sr">Cympho's local files by kind</caption>
        <tbody>
          <tr :for={{label, bytes, hint} <- @parts}>
            <th scope="row">{label}<small>{hint}</small></th>
            <td aria-hidden="true">
              <span class="mon-bar" title={"#{label} · #{size(bytes)}"}>
                <i :if={bytes} style={"width:#{share(bytes, @total)}%"}></i>
              </span>
            </td>
            <td class="mono">{size(bytes)}</td>
          </tr>
        </tbody>
      </table>

      <div :if={@storage} class="mon-group-bar">
        <div class="seg mon-group" role="group" aria-label="Group local files">
          <button
            :for={{value, label} <- [harness: "By harness", agent: "By agent"]}
            type="button"
            value={value}
            phx-click="group"
            phx-value-value={value}
            aria-pressed={to_string(@group == value)}
          >
            {label}
          </button>
        </div>
        <span class="muted">This server · local files</span>
      </div>

      <%!-- Phones stack each row as a grid (monitor-files.css); the explicit roles keep it a table in Safari. --%>
      <div :if={@storage && @group != :agent} class="tbl-w">
        <table class="tbl mon-h" role="table">
          <caption class="sr">Local files by harness</caption>
          <thead role="rowgroup">
            <tr role="row">
              <th scope="col" role="columnheader">Harness</th>
              <th scope="col" role="columnheader" class="num">On disk</th>
              <th scope="col" role="columnheader" class="num mon-cache">Cache</th>
              <th scope="col" role="columnheader">Sessions</th>
              <th scope="col" role="columnheader"><span class="sr">Action</span></th>
            </tr>
          </thead>
          <tbody role="rowgroup">
            <tr :for={h <- @harnesses} role="row" data-status={h.status}>
              <th scope="row" role="rowheader">
                <span class="mon-file-who">
                  <span class="kt"><.r3_icon name={harness_icon(h.status)} /></span>
                  <span class="mon-name"><b>{h.label}</b><small>{harness_sub(h)}</small></span>
                </span>
              </th>
              <td role="cell" class="num mono mon-file-size">{size(h.bytes)}</td>
              <td role="cell" class="num mono mon-cache">{size(h.cache_bytes)}</td>
              <%= if h.status == :managed do %>
                <td role="cell" class="mon-file-sess">
                  {saved(h)} <span class="muted">· {active(h.active)}</span>
                </td>
                <td role="cell" class="mon-act">
                  <%!-- During a scan it stays focusable (focus may return here) but does nothing. --%>
                  <button
                    type="button"
                    class="pl"
                    phx-click={!@scanning? && JS.push_focus() |> JS.push("manage")}
                    phx-value-adapter={h.adapter}
                    aria-label={"Manage #{h.label}"}
                    aria-disabled={@scanning? && "true"}
                  >
                    Manage <.r3_icon name="i-chev-right" />
                  </button>
                </td>
              <% else %>
                <td role="cell" class="mon-file-sess mon-file-none">{status_line(h.status)}</td>
                <td role="cell" class="mon-act">
                  <span class="mon-lock"><.r3_icon name="i-shield" />Nothing to clean</span>
                </td>
              <% end %>
            </tr>
          </tbody>
        </table>
      </div>
      <p :if={@storage && @group != :agent} class="mon-foot-n">
        Sizes include cache, saved sessions and protected settings. Temporary, remote and unverified files cannot be cleaned here.
      </p>

      <div :if={@storage && @group == :agent} class="tbl-w">
        <table class="tbl mon-file-agents">
          <caption class="sr">Local files by agent</caption>
          <thead>
            <tr>
              <th scope="col">Agent</th>
              <th scope="col" class="num">Workspaces</th>
              <th scope="col" class="num">Harness</th>
              <th scope="col" class="num">Total</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={a <- @agents} data-depth={min(a.depth, 3)}>
              <th scope="row">
                <span class="mon-name"><b>{a.name}</b><small>{agent_sub(a, @harnesses)}</small></span>
              </th>
              <%= if a.remote? and local_bytes(a) == 0 do %>
                <td colspan="3" class="mon-file-none">{remote_line(a)}</td>
              <% else %>
                <td class="num mono">{size(a.workspace_bytes)}</td>
                <td class="num mono">{agent_harness(a, @harnesses)}</td>
                <td class="num mono">
                  {agent_total(a)}<small
                    :if={a.remote? and a.adapter != :native}
                    class="mon-file-remote"
                  >+ remote not measured</small>
                </td>
              <% end %>
            </tr>
          </tbody>
        </table>
      </div>
      <p :if={@storage && @group == :agent} class="mon-foot-n">
        Workspaces follow each task's current assignee. A parent includes its subagents once. The installed app is shared and not split by agent.
      </p>
    </section>

    <details
      :if={@inventory}
      id="monitor-log"
      class="paper mon-log"
      phx-mounted={JS.ignore_attributes("open")}
    >
      <summary>Cleanup log <span class="muted">· recent</span></summary>
      <ul :if={@log != []}>
        <li :for={r <- @log}>{log_line(r, @harnesses)}</li>
      </ul>
      <p :if={@log == []} class="muted">No cleanups since the app last started.</p>
    </details>
    """
  end

  ## ── Cleanup dialog ────────────────────────────────────────────

  attr :data, :map, default: nil
  attr :inventory, :map, default: nil
  attr :storage, :map, default: nil
  attr :dialog, :atom, default: nil
  attr :harness, :atom, default: nil
  attr :ack?, :boolean, default: false
  attr :receipt, :map, default: nil
  attr :cleaning?, :boolean, default: false
  attr :scanning?, :boolean, default: false
  attr :current_company, :any, default: nil
  attr :review, :string, default: nil

  def dialog(%{dialog: kind} = assigns) when kind in [:manage, :cache, :sessions, :receipt] do
    h = harness(assigns.storage, assigns.harness)
    homes = (h && h.sessions) || []
    eligible = Enum.filter(homes, &(&1.eligible? == true))
    company = Map.get(assigns.current_company || %{}, :name) || "This company"
    label = (h && h.label) || "Local files"
    session_homes = Enum.filter(eligible, &(&1.session_count > 0))

    assigns =
      assign(assigns,
        h: h,
        managed?: managed?(h),
        homes: homes,
        cache_homes: Enum.filter(eligible, &(&1.cache_bytes > 0)),
        session_homes: session_homes,
        kept: length(homes) - length(eligible),
        hold: dialog_hold(assigns, h),
        rescan?:
          kind != :receipt and !assigns.cleaning? and !assigns.scanning? and
            old?(assigns.inventory),
        scope: "#{company} · This server",
        label: label,
        who: session_homes |> Enum.map(&(&1.agent_name || "An agent")) |> Enum.uniq() |> names(),
        title: dialog_title(kind, h, label, assigns.receipt)
      )

    ~H"""
    <%!-- One opener pushed focus; it comes back once, when this wrapper leaves (not on each step).
         Once files are being removed nothing closes it: the result replaces it when the removal ends. --%>
    <div
      id="monitor-dialog"
      class="dlg-w mon-dlg"
      phx-window-keydown={!@cleaning? && close()}
      phx-key="Escape"
      phx-remove={JS.pop_focus()}
    >
      <div class="dlg-s" phx-click={!@cleaning? && close()}></div>
      <.focus_wrap
        id={"monitor-dialog-#{@dialog}"}
        class="dlg"
        role="dialog"
        aria-modal="true"
        aria-labelledby="monitor-dialog-t"
        phx-mounted={JS.focus_first()}
      >
        <div class="mon-dh">
          <div>
            <p class="eyebrow">{@scope}</p>
            <h2 class="mon-dt" id="monitor-dialog-t">{@title}</h2>
          </div>
          <button
            type="button"
            class="ib"
            phx-click={close()}
            aria-label="Close"
            title="Close"
            disabled={@cleaning?}
          >
            <.r3_icon name="i-x" />
          </button>
        </div>

        <div :if={@rescan?} class="mon-file-line">
          <span class="muted">{rescan_text(@inventory)}</span>
          <button id="monitor-dialog-rescan" type="button" class="pl" phx-click="scan">
            Rescan
          </button>
        </div>

        <%= case @dialog do %>
          <% :manage -> %>
            <%= cond do %>
              <% is_nil(@h) -> %>
                <p class="mon-intro">Local files are not measured yet. Rescan and try again.</p>
              <% !@managed? -> %>
                <p class="mon-intro">{manage_text(@h)}</p>
                <p :if={@h.active} class="mon-perm">
                  <.r3_icon name="i-shield" /><span>{active(@h.active)} on this server.</span>
                </p>
              <% true -> %>
                <dl class="mon-split">
                  <div>
                    <dt>On disk</dt>
                    <dd class="mono">{size(@h.bytes)}</dd>
                  </div>
                  <div>
                    <dt>Cache</dt>
                    <dd class="mono">{size(@h.cache_bytes)}</dd>
                  </div>
                  <div>
                    <dt>Saved sessions</dt>
                    <dd class="mono">{size(@h.session_bytes)}</dd>
                  </div>
                </dl>
                <p class="mon-perm">
                  <.r3_icon name="i-shield" />
                  <span>
                    {active(@h.active)} · {protected(@h)} Active, changed and shared files stay.
                  </span>
                </p>
                <div class="mon-file-line">
                  <span>
                    <b>Unused cache</b><small>{cache_text(@h)}</small>
                  </span>
                  <button
                    type="button"
                    class="pl"
                    phx-click="review_cache"
                    disabled={@hold != nil or @h.eligible_cache_bytes == 0}
                  >
                    Review cache
                  </button>
                </div>
                <h3 class="mon-st">
                  Saved locally <span class="muted">· {count(length(@homes), "home")}</span>
                </h3>
                <.homes rows={@homes} kind={:manage} />
                <div class="mon-file-line">
                  <span class="muted">
                    {@hold || "Deleting saved sessions ends the ability to resume them."}
                  </span>
                  <button
                    type="button"
                    class="pl warn"
                    phx-click="review_sessions"
                    disabled={@hold != nil or @h.eligible_session_count == 0}
                  >
                    <.r3_icon name="i-stop" />Delete saved sessions…
                  </button>
                </div>
            <% end %>
          <% :cache -> %>
            <p class="mon-intro">
              Unused cache in {count(length(@cache_homes), "inactive home")}. It is rebuilt on the next run.
            </p>
            <.homes rows={@cache_homes} kind={:cache} />
            <p class="mon-perm">
              <.r3_icon name="i-shield" />
              <span>
                Saved sessions, settings, sign-ins, work files and active runs stay untouched. {count(
                  @kept,
                  "home"
                )} kept.
              </span>
            </p>
            <.ink_card
              heading={"Remove #{size(@managed? && @h.eligible_cache_bytes)} of cache"}
              heading_id="monitor-ink-h"
            >
              <.ink_note>
                {@label} · estimated size; free space may change by a different amount.
              </.ink_note>
              <.hold hold={@hold} cleaning?={@cleaning?} />
              <.ink_foot>
                <:secondary>
                  <.ghost_pill phx-click={close()} disabled={@cleaning?}>Cancel</.ghost_pill>
                </:secondary>
                <:primary>
                  <.primary_pill
                    id="monitor-confirm"
                    phx-click="confirm"
                    phx-value-review={@review}
                    disabled={@hold != nil}
                  >
                    Clear cache
                  </.primary_pill>
                </:primary>
              </.ink_foot>
            </.ink_card>
          <% :sessions -> %>
            <p class="mon-intro">
              {@who} will lose the ability to resume these saved conversations. This cannot be undone.
            </p>
            <ul class="mon-facts">
              <li>
                <b>{count(@managed? && @h.eligible_session_count, "session")}</b>
                · {size(@managed? && @h.eligible_session_bytes)} from {count(
                  length(@session_homes),
                  "home"
                )}
              </li>
              <li>{excluded(@h && @h.active)}</li>
              <li>{count(@kept, "home")} kept (active, recent or changed)</li>
            </ul>
            <.homes rows={@session_homes} kind={:sessions} />
            <p class="mon-perm">
              <.r3_icon name="i-shield" />
              <span>
                Only {@label} on this server. No work files, settings, sign-ins, remote history or other companies.
              </span>
            </p>
            <.ink_card heading="Delete permanently" heading_id="monitor-ink-h">
              <label class="mon-ack">
                <input
                  id="monitor-ack"
                  type="checkbox"
                  phx-click="ack"
                  checked={@ack?}
                  disabled={@cleaning?}
                />
                <span>
                  I understand these sessions are deleted permanently and cannot be resumed.
                </span>
              </label>
              <.hold hold={@hold} cleaning?={@cleaning?} />
              <.ink_foot>
                <:secondary>
                  <.ghost_pill phx-click={close()} disabled={@cleaning?}>Cancel</.ghost_pill>
                </:secondary>
                <:primary>
                  <.primary_pill
                    id="monitor-confirm"
                    phx-click="confirm"
                    phx-value-review={@review}
                    disabled={@hold != nil or !@ack?}
                  >
                    Delete {count(@managed? && @h.eligible_session_count, "session")}
                  </.primary_pill>
                </:primary>
              </.ink_foot>
            </.ink_card>
          <% :receipt -> %>
            <%= if @receipt do %>
              <p class="mon-done">
                <.status_glyph kind={receipt_glyph(@receipt)} big />
                <%= cond do %>
                  <% @receipt.count != 0 -> %>
                    <span>
                      Removed <b>{count(@receipt.count, unit(@receipt.kind))}</b>
                      · {size(@receipt.bytes)}
                    </span>
                  <% removed?(@receipt) -> %>
                    <span>
                      Removed <b>{size(@receipt.bytes)}</b> · no {unit(@receipt.kind)} fully removed
                    </span>
                  <% unknown(@receipt) > 0 -> %>
                    <span>No removal was confirmed</span>
                  <% true -> %>
                    <span>No {unit(@receipt.kind)}s were removed</span>
                <% end %>
              </p>
              <ul class="mon-facts">
                <li>{kind_label(@receipt.kind)} · {harness_label(@receipt.harness, [@h])}</li>
                <li :if={@receipt.kind == :sessions}>Each session includes its subagent files</li>
                <li :if={unknown(@receipt) > 0}>
                  <b>{unknown_line(@receipt)}</b>: it stopped without a result, so some of its files may be gone. Rescan to see what is left.
                </li>
                <li>{skipped(@receipt.skipped)}</li>
                <li>Ended {clock(@receipt.at)}</li>
              </ul>
              <p :if={removed?(@receipt)} class="mon-intro">
                Sizes are what was removed; free disk space may change by a different amount.
              </p>
            <% else %>
              <p class="mon-intro">No cleanup result to show.</p>
            <% end %>
            <div class="dlg-f">
              <button type="button" class="pl" phx-click={close()}>Done</button>
            </div>
        <% end %>
      </.focus_wrap>
    </div>
    """
  end

  def dialog(assigns), do: ~H""

  attr :rows, :list, required: true
  attr :kind, :atom, required: true

  # Every home is listed; the dialog's table scrolls instead of truncating.
  defp homes(assigns) do
    ~H"""
    <p :if={@rows == []} class="muted">No saved homes on this server.</p>
    <div :if={@rows != []} class="tbl-w">
      <table class="tbl mon-homes">
        <caption class="sr">Agent homes</caption>
        <thead>
          <tr>
            <th scope="col">Agent</th>
            <th scope="col">Last changed</th>
            <th scope="col" class="num">{if @kind == :cache, do: "Cache", else: "Sessions"}</th>
            <th :if={@kind == :manage} scope="col">State</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={e <- @rows}>
            <th scope="row">{e.agent_name || "Unknown agent"}</th>
            <td class="mono">{date(e.last_modified)}</td>
            <td :if={@kind == :cache} class="num mono">{size(e.cache_bytes)}</td>
            <td :if={@kind != :cache} class="num mono">
              {e.session_count} · {size(e.session_bytes)}
            </td>
            <td :if={@kind == :manage}>{if e.eligible?, do: "Eligible", else: "Kept"}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :hold, :string, default: nil
  attr :cleaning?, :boolean, required: true

  # Why the confirm waits; while files go, the progress takes focus inside the dialog.
  defp hold(assigns) do
    ~H"""
    <p
      :if={@cleaning?}
      id="monitor-progress"
      class="mon-hold"
      role="status"
      tabindex="-1"
      phx-mounted={JS.focus()}
    >
      Removing files… This cannot be stopped; the result shows here when it ends.
    </p>
    <p :if={@hold && !@cleaning?} class="mon-hold" role="status">{@hold}</p>
    """
  end

  ## ── Helpers ───────────────────────────────────────────────────

  defp close, do: JS.push("close")

  defp harness(%{harnesses: rows}, adapter) when is_list(rows),
    do: Enum.find(rows, &(&1.adapter == adapter))

  defp harness(_storage, _adapter), do: nil

  defp managed?(h), do: is_map(h) and h.status == :managed

  # Why cleanup is paused, from the readings and the review's age; nil when it may go ahead.
  defp hold(data, inventory) do
    cond do
      !is_map(data) or Map.get(data, :stale?) != false ->
        "Readings are delayed. Cleanup is paused until the next reading."

      old?(inventory) ->
        "Rescan before cleaning: this review is older than two minutes."

      true ->
        nil
    end
  end

  # The dialog adds: a cleanup or scan in flight, a missing single-use review, nothing eligible.
  defp dialog_hold(%{dialog: kind} = assigns, h) do
    cond do
      assigns.cleaning? -> "Removing files…"
      assigns.scanning? -> "Scanning local files…"
      reason = hold(assigns.data, assigns.inventory) -> reason
      kind not in [:cache, :sessions] -> nil
      is_nil(assigns.review) -> "Review again to confirm."
      !managed?(h) -> "Nothing is eligible right now."
      kind == :cache and h.eligible_cache_bytes == 0 -> "Nothing is eligible right now."
      kind == :sessions and h.eligible_session_count == 0 -> "Nothing is eligible right now."
      true -> nil
    end
  end

  defp old?(%{at: %DateTime{} = at}), do: DateTime.diff(DateTime.utc_now(), at) > @ttl
  defp old?(_inventory), do: true

  defp storage_notice(_data, nil, true), do: "Scanning local files…"

  defp storage_notice(_data, nil, false),
    do: "Local files could not be measured. Rescan to try again."

  defp storage_notice(_data, _inv, true), do: "Scanning local files…"

  defp storage_notice(data, inv, false) do
    cond do
      old?(inv) -> "Scanned #{clock(inv[:at])}. Rescan before cleaning."
      reason = hold(data, inv) -> reason
      inv[:harness_status] == :unavailable -> "Harness homes could not be verified."
      true -> nil
    end
  end

  defp footprint(nil), do: {[], nil, false}

  defp footprint(inv) do
    parts = [
      {"Workspaces", inv[:workspace_bytes], "Task folders"},
      {"Harness homes", inv[:harness_bytes], "Agent CLI files"},
      {"Installed app", inv[:app_bytes], "The running release"}
    ]

    known = for {_, b, _} <- parts, is_integer(b), do: b
    total = if known == [], do: nil, else: Enum.sum(known)
    {parts, total, length(known) < length(parts)}
  end

  defp footprint_total(nil, _partial?), do: "Not measured"
  defp footprint_total(total, true), do: "at least #{size(total)}"
  defp footprint_total(total, false), do: size(total)

  defp share(_bytes, total) when total in [nil, 0], do: 0
  defp share(bytes, total), do: Float.round(bytes * 100 / total, 2)

  defp harness_icon(status) when status in [:managed, :temporary, :in_process], do: "i-term"
  defp harness_icon(_status), do: "i-question"

  defp harness_sub(%{status: :managed, sessions: homes}) do
    case homes |> Enum.map(& &1.agent_name) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] -> "No saved homes"
      list -> names(list)
    end
  end

  defp harness_sub(%{status: :temporary}), do: "Temporary home"
  defp harness_sub(%{status: :in_process}), do: "Inside Cympho"
  defp harness_sub(%{status: :remote}), do: "Remote"
  defp harness_sub(_h), do: "Not verified"

  defp status_line(:temporary), do: "Temporary · discarded after each run"
  defp status_line(:in_process), do: "Inside Cympho \u00B7 no harness files on this server"
  defp status_line(:remote), do: "Remote · not on this server"
  defp status_line(_status), do: "Not available · could not be verified"

  defp manage_text(%{status: :temporary, label: label}),
    do:
      "Temporary · #{label} runs in a home that is discarded after each run. Nothing is saved on this server to clean."

  defp manage_text(%{status: :in_process, label: label}),
    do:
      "Inside Cympho \u00B7 #{label} runs inside the Cympho server. It keeps no harness files to clean; its saved conversations are in the database."

  defp manage_text(%{status: :remote, label: label}),
    do: "Remote · #{label} runs on its own gateway. Its files are not on this server."

  defp manage_text(_h),
    do: "Not available · these files could not be verified, so they cannot be cleaned here."

  defp saved(%{session_count: n}) when is_integer(n), do: "#{n} saved"
  defp saved(_h), do: "Sessions not measured"

  defp active(n) when is_integer(n), do: "#{n} active"
  defp active(_n), do: "Active runs unknown"

  defp excluded(1), do: "1 active run excluded"
  defp excluded(n) when is_integer(n), do: "#{n} active runs excluded"
  defp excluded(_n), do: "Active runs unknown; active homes are excluded"

  defp protected(%{bytes: b, cache_bytes: c, session_bytes: s})
       when is_integer(b) and is_integer(c) and is_integer(s),
       do: "#{size(max(b - c - s, 0))} of settings and history protected."

  defp protected(_h), do: "Settings and history are protected."

  defp cache_text(%{eligible_cache_bytes: 0}), do: "No unused cache in inactive homes."
  defp cache_text(h), do: "#{size(h.eligible_cache_bytes)} can be rebuilt on the next run."

  defp agent_sub(%{children: [_ | _] = kids}, _harnesses),
    do: "Includes #{count(length(kids), "subagent")}"

  defp agent_sub(a, harnesses), do: harness_label(a.adapter, harnesses)

  # A remote agent's own harness runs on its gateway; only local subagent homes are measured.
  defp agent_harness(%{adapter: :native, harness_bytes: b}, _harnesses)
       when not (is_integer(b) and b > 0),
       do: "None"

  defp agent_harness(%{remote?: true, harness_bytes: b}, _harnesses)
       when not (is_integer(b) and b > 0),
       do: "Remote"

  defp agent_harness(%{harness_bytes: b}, _harnesses) when is_integer(b), do: size(b)

  defp agent_harness(a, harnesses) do
    case harness(%{harnesses: harnesses}, a.adapter) do
      %{status: :temporary} -> "Temporary"
      _ -> "Not measured"
    end
  end

  defp agent_total(%{workspace_bytes: w, harness_bytes: h}) do
    case Enum.filter([w, h], &is_integer/1) do
      [] -> "Not measured"
      [_, _] = both -> size(Enum.sum(both))
      [one] -> "≥ " <> size(one)
    end
  end

  # Local bytes a remote agent has here: assigned workspaces and local subagent homes.
  defp local_bytes(a),
    do: [a.workspace_bytes, a.harness_bytes] |> Enum.filter(&is_integer/1) |> Enum.sum()

  defp remote_line(%{adapter: :native, workspace_bytes: 0, harness_bytes: 0}),
    do: "Inside Cympho \u00B7 no files yet"

  defp remote_line(%{adapter: :native}), do: "Inside Cympho \u00B7 local files not measured"
  defp remote_line(%{workspace_bytes: 0, harness_bytes: 0}), do: "Remote · not on this server"
  defp remote_line(_a), do: "Remote · local files not measured"

  defp rescan_text(%{at: %DateTime{} = at}),
    do: "Scanned #{clock(at)}. Rescan to review the current files."

  defp rescan_text(_inventory), do: "No current scan. Rescan to review the files."

  defp harness_label(adapter, harnesses) do
    case Enum.find(harnesses, &(is_map(&1) and &1.adapter == adapter)) do
      %{label: label} -> label
      _ -> adapter |> to_string() |> String.replace("_", " ") |> String.capitalize()
    end
  end

  defp log_line(r, harnesses) do
    Enum.join(
      [
        clock(r.at),
        kind_label(r.kind),
        harness_label(r.harness, harnesses),
        count(r.count, unit(r.kind)),
        size(r.bytes),
        unknown(r) > 0 && unknown_line(r),
        skipped(r.skipped)
      ]
      |> Enum.filter(& &1),
      " · "
    )
  end

  # Homes whose removal stopped without a result: some of their files may be gone.
  defp unknown(receipt), do: Map.get(receipt, :unknown) || 0
  defp unknown_line(receipt), do: "#{count(unknown(receipt), "home")} with an unknown result"

  defp kind_label(:sessions), do: "Saved sessions"
  defp kind_label(_kind), do: "Cache"

  # A saved session is counted once, with its subagent files.
  defp unit(:sessions), do: "session"
  defp unit(_kind), do: "file"

  defp skipped(n), do: "#{count(n, "home")} skipped or incomplete"

  # A partly removed session frees bytes without counting as a whole session.
  defp removed?(%{count: n, bytes: b}),
    do: (is_integer(n) and n > 0) or (is_integer(b) and b > 0)

  defp receipt_glyph(r) do
    cond do
      unknown(r) > 0 -> :waiting
      r.count == 0 -> if(removed?(r), do: :waiting, else: :stopped)
      is_integer(r.skipped) and r.skipped > 0 -> :waiting
      true -> :done
    end
  end

  defp dialog_title(:manage, _h, label, _receipt), do: label
  defp dialog_title(:cache, _h, label, _receipt), do: "Review #{label} cache"

  defp dialog_title(:sessions, h, label, _receipt) do
    n = (managed?(h) && h.eligible_session_count) || 0
    "Delete #{n} saved #{label} #{if n == 1, do: "session", else: "sessions"}?"
  end

  defp dialog_title(:receipt, _h, _label, receipt) do
    if receipt && unknown(receipt) > 0,
      do: "Cleanup result unknown",
      else: receipt_title(receipt && receipt_glyph(receipt))
  end

  defp receipt_title(:stopped), do: "Nothing was removed"
  defp receipt_title(:waiting), do: "Cleanup incomplete"
  defp receipt_title(_glyph), do: "Cleanup finished"

  defp names([]), do: "These agents"
  defp names([a]), do: a
  defp names([a, b]), do: "#{a} & #{b}"
  defp names([a, b, c]), do: "#{a}, #{b} & #{c}"
  defp names([a, b | rest]), do: "#{a}, #{b} & #{length(rest)} more"

  defp count(n, word) when is_integer(n), do: "#{n} #{word}#{if n == 1, do: "", else: "s"}"
  defp count(_n, word), do: "Unknown #{word}s"

  defp clock(%DateTime{} = at), do: Calendar.strftime(at, "%H:%M UTC")
  defp clock(_at), do: "at an unknown time"

  defp date(%DateTime{} = at), do: Calendar.strftime(at, "%-d %b %H:%M UTC")
  defp date(_at), do: "Unknown"

  defp size(bytes) when is_integer(bytes) and bytes >= 0 do
    Enum.find_value([{@gib, "GiB"}, {@mib, "MiB"}, {1024, "KiB"}], "#{bytes} B", fn {unit, word} ->
      bytes >= unit && "#{tidy(bytes / unit)} #{word}"
    end)
  end

  defp size(_bytes), do: "Not measured"

  defp tidy(x) do
    r = Float.round(x, 1)
    if r == trunc(r), do: trunc(r), else: r
  end
end
