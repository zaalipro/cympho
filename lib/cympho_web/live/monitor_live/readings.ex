defmodule CymphoWeb.MonitorLive.Readings do
  @moduledoc """
  Headroom readings for the operator Monitor: the server line, the
  two capacity rulers (Simple), the compact strip (Advanced), server history and
  memory by agent.

  Pure function components over `Cympho.Monitor.read/2` data; `CymphoWeb.MonitorLive`
  owns every event (`history`, `interval`, `agent`, `review_cache`). A missing
  reading stays missing: it is drawn as a gap or written as unknown, never as zero.
  Charts are server SVG; `assets/js/monitor_chart.js` only adds the hover and arrow-key
  readout from each plot's `data-tips`.
  """
  use CymphoWeb, :html

  alias Cympho.Monitor

  @gib 1024 * 1024 * 1024
  @mib 1024 * 1024
  @warn 80
  @ticks 60
  @review_ttl 120
  @units [{1024 * @gib, "TiB"}, {@gib, "GiB"}, {1024 * 1024, "MiB"}, {1024, "KiB"}]

  @icons %{
    ram:
      "M3 5.7h14v8.6H3zM6 3.2v2.5m4-2.5v2.5m4-2.5v2.5M6 14.3v2.5m4-2.5v2.5m4-2.5v2.5M6.4 9v2m3.6-2v2m3.6-2v2",
    disk: "M3.1 10.4l2-6.1h9.8l2 6.1M3 10h14v5.7H3zM6.2 13h.1m2.4 0h.1",
    server:
      "M4 3.5h12a1.5 1.5 0 0 1 1.5 1.5v3A1.5 1.5 0 0 1 16 9.5H4A1.5 1.5 0 0 1 2.5 8V5A1.5 1.5 0 0 1 4 3.5ZM4 10.5h12a1.5 1.5 0 0 1 1.5 1.5v3a1.5 1.5 0 0 1-1.5 1.5H4A1.5 1.5 0 0 1 2.5 15v-3A1.5 1.5 0 0 1 4 10.5ZM6 6.5h.25M6 13.5h.25",
    timer: "M10 5.4v5l3.2 1.7M3.1 7.4a7.25 7.25 0 1 1 .2 6.1M1.9 4.1v4h4",
    table: "M3 4h14v12H3zM3 8h14M3 12h14M8 8v8",
    brush:
      "M7 10l6.5-6.5a1.85 1.85 0 0 1 2.6 2.6L9.5 12.7M7 10c-3.3-.2-2.4 4.3-5.5 5.2 3.9 2.4 8.8 1.2 8-2.5ZM13 15.8h4.7"
  }

  # The DIMM's five chips and 22 gold pins, fixed at compile time.
  @chips for i <- 0..4,
             do: "translate(#{:erlang.float_to_binary(4 + 13.5 * i, [:compact, decimals: 2])} 6)"
  @pins Enum.map_join(0..21, fn i ->
          "M#{:erlang.float_to_binary(3 + 3.15 * i, [:compact, decimals: 2])} 27v4"
        end)

  ## ── Overview ──────────────────────────────────────────────────

  attr :data, :map, required: true
  attr :interval, :atom, required: true
  attr :history?, :boolean, default: false
  attr :inventory, :any, default: nil
  attr :storage, :any, default: nil
  attr :scanning?, :boolean, default: false

  @doc "The server line, Next step at 80% disk, Simple bands, Advanced strip and (Simple) server history."
  def overview(assigns) do
    %{current: current, stale?: stale?} = assigns.data
    ram = usage(current, :ram)
    disk = usage(current, :disk)

    assigns =
      assign(assigns,
        ram: ram,
        disk: disk,
        state: state(current, stale?, ram, disk),
        stamp: stamp(current, stale?),
        low?: warn?(disk),
        review: review(assigns),
        unverified: "Claude Code files could not be verified, so unused cache is unknown."
      )

    ~H"""
    <div class="mon-overview">
      <div class="mon-context">
        <%!-- Focus lands here when a cleanup dialog closes and its opener has gone. --%>
        <div id="monitor-server" class="mon-origin" tabindex="-1">
          <.glyph name={:server} /><b>This server</b>
          <span class={["mon-state", "c-" <> elem(@state, 2)]}>
            <.status_glyph kind={elem(@state, 0)} color={false} />{elem(@state, 1)}
          </span>
        </div>
        <span class="mon-stamp mono">{@stamp}</span>
        <button
          id="monitor-history"
          type="button"
          class="pl ui-simple-only"
          phx-click="history"
          aria-expanded={to_string(@history?)}
        >
          <.glyph name={:timer} />{if @history?, do: "Hide history", else: "History"}
        </button>
      </div>

      <p :if={@data.stale?} class="mon-notice" role="status">
        <.r3_icon name="i-alert" />
        <span>
          <b>Readings delayed.</b>
          Last known values are shown. Cleanup is paused until readings resume.
        </span>
      </p>

      <.next_step :if={@low?} id="mon-disk-">
        <:problem>
          <.problem_card title={"Disk is #{percent(@disk)}% full"} title_id="mon-disk-t">
            <:eyebrow><.status_glyph kind={:waiting} /> Disk space</:eyebrow>
            <p class="obj">{size(@disk.available)} left on this server's disk.</p>
            <p :if={@review.bytes == 0 and @review.current?} class="obj">
              No disposable cache to remove. Work files and saved sessions are protected.
            </p>
            <p :if={@review.unverified?} class="obj">{@unverified}</p>
          </.problem_card>
        </:problem>
        <:resolution :if={positive?(@review.bytes)}>
          <.ink_card heading={"Free up to #{size(@review.bytes)}"} heading_id="mon-disk-i">
            <.ink_note>Only unused Claude Code cache. Work files and saved sessions stay.</.ink_note>
            <.ink_note :if={@review.reason}>{@review.reason}</.ink_note>
            <.ink_foot>
              <:secondary :if={@review.rescan?}>
                <.ghost_pill id="monitor-rescan" phx-click="scan">Rescan</.ghost_pill>
              </:secondary>
              <:primary>
                <.primary_pill
                  id="monitor-review-cache"
                  phx-click={JS.push_focus(to: "#monitor-server") |> JS.push("review_cache")}
                  disabled={@review.reason != nil}
                >
                  Review cleanup
                </.primary_pill>
              </:primary>
            </.ink_foot>
          </.ink_card>
        </:resolution>
      </.next_step>

      <div class="mon-bands ui-simple-only">
        <.band kind={:memory} usage={@ram} />
        <.band kind={:disk} usage={@disk}>
          <span :if={@review.bytes == nil} class="mon-review">
            <span class="mon-note">
              {cond do
                @scanning? -> "Checking disk use…"
                @review.unverified? -> @unverified
                true -> "Disk use not checked."
              end}
            </span>
            <.pill :if={!@scanning?} id="monitor-rescan" phx-click="scan">Rescan</.pill>
          </span>
          <span :if={!@low? and positive?(@review.bytes)} class="mon-review">
            <span :if={@review.reason} class="mon-note">{@review.reason}</span>
            <.pill :if={@review.rescan?} id="monitor-rescan" phx-click="scan">Rescan</.pill>
            <.pill
              id="monitor-review-cache"
              phx-click={JS.push_focus(to: "#mon-band-disk") |> JS.push("review_cache")}
              disabled={@review.reason != nil}
            >
              <.glyph name={:brush} />Review cleanup
            </.pill>
          </span>
          <%!-- An old scan that found no cache may be wrong now: one Rescan, no claim. --%>
          <span :if={@review.bytes == 0 and @review.rescan?} class="mon-review">
            <span class="mon-note">{@review.reason}</span>
            <.pill id="monitor-rescan" phx-click="scan">Rescan</.pill>
          </span>
        </.band>
      </div>

      <section class="paper mon-strip ui-advanced-only" aria-label="Server usage">
        <.strip_metric kind={:memory} usage={@ram} />
        <.strip_metric kind={:disk} usage={@disk} />
      </section>

      <div :if={@history?} id="monitor-server-history" class="mon-history ui-simple-only">
        <.server_history
          id="monitor-server-history"
          data={@data}
          interval={@interval}
          ram={@ram}
          disk={@disk}
        />
      </div>
    </div>
    """
  end

  attr :kind, :atom, required: true
  attr :usage, :any, required: true
  slot :inner_block

  defp band(assigns) do
    assigns = assign(assigns, split: assigns.usage && split(assigns.usage.used))

    ~H"""
    <section class={["paper mon-band", @kind]} aria-labelledby={"mon-band-#{@kind}"}>
      <div class="mon-band-text">
        <.device kind={@kind} />
        <div class="mon-band-read">
          <h2 id={"mon-band-#{@kind}"} tabindex={@kind == :disk && "-1"}>
            {name(@kind)}<span :if={@kind == :memory} class="mon-muted"> (RAM)</span>
          </h2>
          <%= if @usage do %>
            <p class="mon-figure">{elem(@split, 0)}<small>{elem(@split, 1)}</small></p>
            <p class="mon-of">of {size(@usage.total)} used</p>
          <% else %>
            <p class="mon-figure" aria-hidden="true">–</p>
            <p class="mon-of">No reading</p>
          <% end %>
        </div>
      </div>
      <div class="mon-meter-side">
        <.ruler usage={@usage} kind={@kind} />
        <div class="mon-meter-foot">
          <span :if={@usage} class="mon-left">
            <.status_glyph kind={if warn?(@usage), do: :waiting, else: :done} />
            <strong>{size(@usage.available)}</strong> {left_word(@kind)}
          </span>
          {render_slot(@inner_block)}
        </div>
      </div>
    </section>
    """
  end

  attr :kind, :atom, required: true
  attr :usage, :any, required: true

  defp strip_metric(assigns) do
    ~H"""
    <div class="mon-short">
      <div class="mon-short-h">
        <.glyph name={glyph_name(@kind)} />
        <h2>{name(@kind)}</h2>
        <span class="mono">{if @usage, do: "#{percent(@usage)}%", else: "–"}</span>
      </div>
      <.ruler usage={@usage} kind={@kind} compact />
      <div class="mon-short-f">
        <%= if @usage do %>
          <span><strong>{size(@usage.used)}</strong> of {size(@usage.total)} used</span>
          <span>{size(@usage.available)} {left_word(@kind)}</span>
        <% else %>
          <span>No reading</span>
        <% end %>
      </div>
    </div>
    """
  end

  attr :usage, :any, required: true
  attr :kind, :atom, required: true
  attr :compact, :boolean, default: false

  # The 60-tooth ruler: one tooth per full sixtieth of the total, every fifth taller.
  defp ruler(%{usage: nil} = assigns) do
    assigns =
      assign(assigns,
        filled: 0,
        pct: nil,
        warn: false,
        label: "#{name(assigns.kind)}: no reading"
      )

    ruler_markup(assigns)
  end

  defp ruler(%{usage: u, kind: kind} = assigns) do
    pct = percent(u)

    label =
      "#{name(kind)}: #{size(u.used)} of #{size(u.total)} used, #{pct}%, " <>
        "#{size(u.available)} #{left_word(kind)}"

    assigns
    |> assign(
      filled: div(u.used |> max(0) |> min(u.total) |> Kernel.*(@ticks), u.total),
      pct: pct,
      warn: warn?(u),
      label: label
    )
    |> ruler_markup()
  end

  defp ruler_markup(assigns) do
    assigns = assign(assigns, :teeth, 0..(@ticks - 1))

    ~H"""
    <div
      class={["mon-meter", @compact && "compact", @warn && "warn"]}
      role="img"
      aria-label={@label}
      style={@pct && "--at:#{@pct}%"}
    >
      <span :if={@pct && !@compact} class="mon-needle mono" aria-hidden="true">{@pct}%</span>
      <div class="mon-teeth" aria-hidden="true">
        <i :for={i <- @teeth} class={[i < @filled && "on", rem(i, 5) == 0 && "tall"]}></i>
      </div>
      <div :if={!@compact} class="mon-ticks mono" aria-hidden="true">
        <span>0%</span><span>25%</span><span>50%</span><span>75%</span><span>100%</span>
      </div>
    </div>
    """
  end

  ## ── Server history ────────────────────────────────────────────

  # Simple and the breakdown can both show it, so each caller names its own id.
  attr :id, :string, required: true
  attr :data, :map, required: true
  attr :interval, :atom, required: true
  attr :ram, :any, required: true
  attr :disk, :any, required: true

  defp server_history(assigns) do
    history = assigns.data.history
    interval = assigns.interval

    assigns =
      assign(assigns,
        memory: place(history, Enum.map(history, &used(&1, :ram)), interval),
        drive: place(history, Enum.map(history, &used(&1, :disk)), interval),
        ram_total: total(assigns.ram, history, :ram),
        disk_total: total(assigns.disk, history, :disk)
      )

    ~H"""
    <div class="mon-rulebar">
      <.interval_seg interval={@interval} />
      <span class="mon-range">{range(@interval)} · UTC</span>
    </div>
    <%= if @memory == [] do %>
      <p class="paper mon-none">No samples yet. The first appears within a minute.</p>
    <% else %>
      <.trend kind={:memory} points={@memory} usage={@ram} total={@ram_total} interval={@interval} />
      <.trend kind={:disk} points={@drive} usage={@disk} total={@disk_total} interval={@interval} />
      <.samples
        id={@id <> "-samples"}
        caption={"Server samples, #{String.downcase(range(@interval))}, UTC"}
        columns={["Memory used", "Disk used"]}
        rows={table_rows([@memory, @drive])}
      />
      <p class="mon-under">End of each {tick(@interval)}. A gap is a missing sample.</p>
    <% end %>
    """
  end

  attr :kind, :atom, required: true
  attr :points, :list, required: true
  attr :usage, :any, required: true
  attr :total, :any, required: true
  attr :interval, :atom, required: true

  defp trend(assigns) do
    %{kind: kind, points: points, usage: usage, total: total} = assigns
    values = for %{value: v} <- points, v, do: v
    peak = points |> Enum.filter(& &1.value) |> Enum.max_by(& &1.value, fn -> nil end)
    {lo, hi} = if kind == :disk, do: tight_axis(values, total), else: zero_axis(values, total)

    assigns =
      assign(assigns,
        peak: peak,
        lo: lo,
        hi: hi,
        split: usage && split(usage.used),
        label:
          "#{name(kind)} used, #{String.downcase(range(assigns.interval))}" <>
            if(peak, do: ", peak #{size(peak.value)} at #{hm(peak.at)} UTC", else: ", no samples")
      )

    ~H"""
    <section class={["paper mon-timeline", @kind]}>
      <div class="mon-readout">
        <h2>
          <.glyph name={glyph_name(@kind)} />{name(@kind)}<span
            :if={@kind == :memory}
            class="mon-muted"
          > (RAM)</span>
        </h2>
        <%= if @usage do %>
          <p class="mon-figure">{elem(@split, 0)}<small>{elem(@split, 1)}</small></p>
          <p class="mon-of">of {size(@usage.total)} used · {percent(@usage)}%</p>
        <% else %>
          <p class="mon-of">No current reading</p>
        <% end %>
        <dl class="mon-stats">
          <div>
            <dt>{if @kind == :disk, do: "Free", else: "Available"}</dt>
            <dd class="mono">{(@usage && size(@usage.available)) || "–"}</dd>
          </div>
          <div>
            <dt>Peak</dt>
            <dd class="mono">{(@peak && size(@peak.value)) || "–"}</dd>
          </div>
        </dl>
      </div>
      <div class="mon-plot-wrap">
        <p class="mon-plot-label">
          <span>{if @kind == :disk, do: "Disk used", else: "RAM used"} · GiB</span>
          <span>{if @peak, do: "Peak at #{hm(@peak.at)} UTC", else: "No samples"}</span>
        </p>
        <.plot points={@points} lo={@lo} hi={@hi} label={@label} />
      </div>
    </section>
    """
  end

  ## ── Memory by agent ───────────────────────────────────────────

  attr :data, :map, required: true
  attr :interval, :atom, required: true
  attr :expanded, :any, default: nil

  @doc "Memory by agent: one row per local agent (subagents under their creator) and the server breakdown."
  def agents(assigns) do
    %{data: data, interval: interval, expanded: expanded} = assigns
    rows = data.agents
    roots = Enum.filter(rows, &(&1.depth == 0))
    by_id = Map.new(rows, &{&1.id, &1})

    # A row running here now with no such ancestor already holds its local descendants once.
    measured =
      for %{ram: ram} = row <- rows,
          is_integer(ram),
          local_now?(row),
          top_local?(row, by_id),
          do: ram

    open = Enum.find(roots, &(&1.id == expanded or expanded in &1.children))
    peaks = for %{peak: p} <- rows, is_integer(p), do: p

    shown =
      Enum.filter(rows, &(&1.depth == 0 or (open != nil and &1.id in open.children)))

    measured = if measured != [], do: Enum.sum(measured)

    assigns =
      assign(assigns,
        shown: Enum.map(shown, &{&1, place(data.history, &1.series, interval)}),
        names: Map.new(rows, &{&1.id, &1.name}),
        measured: measured,
        mini_hi: elem(zero_axis(peaks, nil), 1),
        ram: usage(data.current, :ram),
        disk: usage(data.current, :disk),
        account: account(data.current, measured)
      )

    ~H"""
    <div class="mon-agents">
      <section :if={!@data.enabled?} class="paper mon-empty">
        <.r3_icon name="i-pause" />
        <div>
          <h2>Agent execution is off</h2>
          <p>No local agent samples. Server readings and saved files are still available.</p>
        </div>
      </section>

      <section :if={@data.enabled?} class="paper mon-ledger" aria-labelledby="mon-agents-h">
        <div class="mon-ledger-head">
          <div>
            <h2 id="mon-agents-h">Memory by agent</h2>
            <p>
              {if @measured,
                do: "#{size(@measured)} measured on this server",
                else: "No agent memory measured on this server"}
            </p>
          </div>
          <div class="mon-time">
            <.interval_seg interval={@interval} />
            <span class="mon-range">{range(@interval)}</span>
          </div>
        </div>

        <p :if={@data.agents == []} class="mon-none">No agents in this company yet.</p>

        <div :if={@data.agents != []} class="mon-rows">
          <div class="mon-arow mon-cols" aria-hidden="true">
            <span>Agent</span>
            <span class="mon-harness">Harness</span>
            <span class="mon-mini-h">{range(@interval)} · UTC</span>
            <span class="mon-now">{if @data.stale?, do: "Last", else: "Now"}</span>
            <span class="mon-peak">Peak</span>
            <span></span>
          </div>
          <%= for {row, points} <- @shown do %>
            <.agent_row
              row={row}
              open={row.id == @expanded}
              points={points}
              hi={@mini_hi}
              stale?={@data.stale?}
            />
            <.agent_detail
              :if={row.id == @expanded and local_row?(row)}
              row={row}
              points={points}
              names={@names}
              interval={@interval}
            />
          <% end %>
        </div>

        <p class="mon-base">End of each {tick(@interval)} · Peak is the highest sample shown.</p>
      </section>

      <details
        id="monitor-account"
        class="paper mon-account"
        phx-mounted={JS.ignore_attributes("open")}
      >
        <summary>
          <.glyph name={:server} />Server history &amp; breakdown<.r3_icon name="i-chev-down" />
        </summary>
        <div class="mon-account-in">
          <p :if={@account} class="mon-account-line">{@account}</p>
          <.server_history
            id="monitor-account-history"
            data={@data}
            interval={@interval}
            ram={@ram}
            disk={@disk}
          />
        </div>
      </details>
    </div>
    """
  end

  attr :row, :map, required: true
  attr :open, :boolean, required: true
  attr :points, :list, required: true
  attr :hi, :integer, required: true
  attr :stale?, :boolean, required: true

  defp agent_row(assigns) do
    ~H"""
    <div
      class={["mon-arow", @row.depth > 0 && "child", @open && "open"]}
      style={@row.depth > 0 && "--depth:#{@row.depth}"}
    >
      <div class="mon-who">
        <span class="mon-av" aria-hidden="true">{String.first(@row.name || "?")}</span>
        <span class="mon-person">
          <b>{@row.name}</b>
          <small :if={@row.children != []}>
            Includes {length(@row.children)} {if length(@row.children) == 1,
              do: "subagent",
              else: "subagents"}
          </small>
          <small class="mon-narrow"><.harness row={@row} /></small>
        </span>
      </div>
      <span class="mon-harness"><.harness row={@row} /></span>
      <%= if local_row?(@row) do %>
        <div class="mon-mini" aria-hidden="true">
          <.plot points={@points} lo={0} hi={@hi} label="" mini />
        </div>
        <span class="mon-now mono">
          <span class="sr">{if @stale?, do: "Last", else: "Now"}</span>{size(@row.ram) ||
            if(local_now?(@row),
              do: "Unavailable",
              else: if(@row.adapter == :native, do: "Inside Cympho now", else: "Remote now")
            )}
        </span>
        <span class="mon-peak mono">
          <span class="sr">Peak</span>{size(@row.peak) || "–"}
        </span>
      <% else %>
        <span :if={@row.adapter == :native} class="mon-remote">
          Inside Cympho &middot; per-agent memory not measured
        </span>
        <span :if={@row.adapter != :native} class="mon-remote">Remote · not measured</span>
      <% end %>
      <%!-- A remote parent opens only to list its subagents; it has no local history. --%>
      <button
        :if={local_row?(@row) or @row.children != []}
        type="button"
        class="mon-disc"
        phx-click="agent"
        phx-value-id={@row.id}
        aria-expanded={to_string(@open)}
        aria-label={"#{if @open, do: "Hide", else: "Show"} #{@row.name} #{if local_row?(@row), do: "memory history", else: "subagents"}"}
      >
        <.r3_icon name={if @open, do: "i-chev-down", else: "i-chev-right"} class="ico s16" />
      </button>
    </div>
    """
  end

  attr :row, :map, required: true

  # The harness running here now; after a fallback it also names the configured one.
  defp harness(assigns) do
    runtime = Map.get(assigns.row, :runtime)

    assigns =
      assign(assigns,
        runtime: runtime,
        fallback?: runtime != nil and runtime != assigns.row.adapter
      )

    ~H"""
    <%= if @fallback? do %>
      {Monitor.label(@runtime)} · fallback<span class="sr">, configured {Monitor.label(@row.adapter)}</span>
    <% else %>
      {Monitor.label(@row.adapter)}
    <% end %>
    """
  end

  attr :row, :map, required: true
  attr :points, :list, required: true
  attr :names, :map, required: true
  attr :interval, :atom, required: true

  defp agent_detail(assigns) do
    values = for %{value: v} <- assigns.points, v, do: v
    {lo, hi, unit} = agent_axis(values)

    assigns =
      assign(assigns,
        lo: lo,
        hi: hi,
        unit: unit,
        unit_name: if(unit == @mib, do: "MiB", else: "GiB"),
        # A local agent never measured gets "No samples yet", not an empty frame.
        points: if(values == [], do: [], else: assigns.points),
        kids: Enum.map(assigns.row.children, &Map.get(assigns.names, &1, "Unknown"))
      )

    ~H"""
    <div class="mon-inline">
      <p class="mon-inline-h">
        <b>{@row.name} · {String.downcase(range(@interval))} in {@unit_name}</b>
        <span><.harness row={@row} /> · Peak {size(@row.peak) || "unknown"} · UTC</span>
      </p>
      <.plot
        points={@points}
        lo={@lo}
        hi={@hi}
        unit={@unit}
        label={"#{@row.name} memory, #{String.downcase(range(@interval))}, peak #{size(@row.peak) || "unknown"}"}
      />
      <p :if={@kids != []} class="mon-foot">
        Includes {Enum.join(@kids, ", ")}. Each subagent is counted once in this total.
      </p>
      <.samples
        id={"monitor-agent-#{@row.id}-samples"}
        caption={"#{@row.name} memory samples, UTC"}
        columns={["Memory"]}
        rows={table_rows([@points])}
      />
    </div>
    """
  end

  ## ── Shared pieces ─────────────────────────────────────────────

  attr :interval, :atom, required: true

  defp interval_seg(assigns) do
    ~H"""
    <div class="seg mon-seg" role="group" aria-label="History interval">
      <button
        :for={{value, label} <- [minute: "By minute", hour: "By hour"]}
        type="button"
        value={value}
        phx-click="interval"
        phx-value-value={value}
        aria-pressed={to_string(@interval == value)}
      >
        {label}
      </button>
    </div>
    """
  end

  attr :points, :list, required: true
  attr :lo, :integer, required: true
  attr :hi, :integer, required: true
  attr :label, :string, required: true
  attr :mini, :boolean, default: false
  attr :unit, :integer, default: @gib

  # One series (--cat-1) on fixed slots: a nil slot breaks the line, the last sample gets the end dot.
  defp plot(%{points: []} = assigns) do
    ~H"""
    <p class={["mon-none", @mini && "mini"]}>No samples yet</p>
    """
  end

  defp plot(assigns) do
    %{points: points, lo: lo, hi: hi, mini: mini, unit: unit} = assigns
    n = length(points)

    coords =
      for {%{value: v}, i} <- Enum.with_index(points), v != nil do
        {i, 1000 * (i + 0.5) / n, 100 - clamp((v - lo) * 100 / (hi - lo))}
      end

    runs = Enum.chunk_while(coords, [], &run/2, &run_end/1)
    last = List.last(coords)

    assigns =
      assign(assigns,
        line: Enum.map_join(runs, " ", &line/1),
        wash: Enum.map_join(runs, " ", &wash/1),
        dot: last && "left:#{fmt(elem(last, 1) / 10)}%;bottom:#{fmt(100 - elem(last, 2))}%",
        tips:
          !mini &&
            Jason.encode!(
              Enum.map(points, &"#{hm(&1.at)} UTC · #{size(&1.value) || "No sample"}")
            ),
        y_labels: Enum.map([hi, (lo + hi) / 2, lo], &num(&1 / unit)),
        x_labels:
          Enum.map([0, 0.25, 0.5, 0.75, 1], &hm(Enum.at(points, round(&1 * (n - 1))).slot))
      )

    ~H"""
    <div class={["mon-chart", @mini && "mini"]}>
      <div :if={!@mini} class="mon-y mono" aria-hidden="true">
        <span :for={l <- @y_labels}>{l}</span>
      </div>
      <div class="mon-box">
        <div
          class="mon-plot"
          role={!@mini && "img"}
          tabindex={!@mini && "0"}
          aria-label={!@mini && @label <> ". Arrow keys read each sample; the table lists them all."}
          data-tips={!@mini && @tips}
        >
          <div :if={!@mini} class="mon-grid" aria-hidden="true"><i></i><i></i><i></i></div>
          <svg class="mon-curve" viewBox="0 0 1000 100" preserveAspectRatio="none" aria-hidden="true">
            <path :if={@lo == 0} class="mon-wash" d={@wash} />
            <path class="mon-line" d={@line} />
          </svg>
          <i :if={@dot} class="mon-dot" style={@dot}></i>
          <i :if={!@mini} class="mon-hair" hidden></i>
        </div>
        <p :if={!@mini} class="mon-tip mono sr" role="status" aria-live="polite"></p>
      </div>
      <div :if={!@mini} class="mon-x mono" aria-hidden="true">
        <span :for={l <- @x_labels}>{l}</span>
      </div>
    </div>
    """
  end

  defp run({i, _, _} = c, [{j, _, _} | _] = acc) when i == j + 1, do: {:cont, [c | acc]}
  defp run(c, []), do: {:cont, [c]}
  defp run(c, acc), do: {:cont, Enum.reverse(acc), [c]}

  defp run_end([]), do: {:cont, []}
  defp run_end(acc), do: {:cont, Enum.reverse(acc), []}

  # A lone sample between gaps is a zero-length segment: its round caps draw a dot.
  defp line([{_, x, y}]), do: "M#{fmt(x)} #{fmt(y)} L#{fmt(x)} #{fmt(y)}"
  defp line([{_, x, y} | rest]), do: "M#{fmt(x)} #{fmt(y)}" <> to_points(rest)

  defp wash([{_, x0, _} | _] = run) do
    {_, xn, _} = List.last(run)
    "M#{fmt(x0)} 100" <> to_points(run) <> " L#{fmt(xn)} 100Z"
  end

  defp to_points(coords), do: Enum.map_join(coords, fn {_, x, y} -> " L#{fmt(x)} #{fmt(y)}" end)

  attr :id, :string, required: true
  attr :caption, :string, required: true
  attr :columns, :list, required: true
  attr :rows, :list, required: true

  # The keyboard and screen-reader view of a chart: one stop (the summary), newest sample first.
  defp samples(assigns) do
    ~H"""
    <details
      :if={@rows != []}
      id={@id}
      class="mon-samples"
      phx-mounted={JS.ignore_attributes("open")}
    >
      <summary class="pl"><.glyph name={:table} />Table</summary>
      <div class="mon-scroll">
        <table>
          <caption class="sr">{@caption}</caption>
          <thead>
            <tr>
              <th scope="col">Time</th>
              <th :for={c <- @columns} scope="col">{c}</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={{at, cells} <- @rows}>
              <th scope="row">{hm(at)}</th>
              <td :for={c <- cells}>{size(c) || "No sample"}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </details>
    """
  end

  attr :name, :atom, required: true

  defp glyph(assigns) do
    assigns = assign(assigns, :d, Map.fetch!(@icons, assigns.name))

    ~H"""
    <svg class="ico s16" viewBox="0 0 20 20" aria-hidden="true"><path d={@d} /></svg>
    """
  end

  attr :kind, :atom, required: true

  # A hand-drawn memory module and drive.
  defp device(assigns) do
    assigns = assign(assigns, chips: @chips, pins: @pins)

    ~H"""
    <svg
      class="mon-device"
      viewBox="0 0 100 100"
      aria-hidden="true"
      fill="none"
      stroke="currentColor"
      stroke-width="1.35"
      stroke-linejoin="round"
      stroke-linecap="round"
    >
      <%= if @kind == :disk do %>
        <path class="ground" d="M5 74l31 18 58-32-31-17z" />
        <path class="edge" d="M6 43 61 13l30 16v29L36 88 6 71z" />
        <path class="face" d="M6 43 61 13l30 16-55 31zM6 43l30 17v28L6 71z" />
        <path d="M6 51l30 17 55-31M6 61l30 17 55-31M36 60v28M14 53l12 7m-12 3 12 7m-12 3 12 7" />
        <g transform="matrix(.82 -.45 .82 .45 48.5 36.5)">
          <circle class="edge" r="14" /><circle class="face" r="11" /><circle r="4" />
          <path d="M-14 18 4 7l-8 9z" />
        </g>
        <path class="pins" d="M42 61l23-13m-23 23 23-13m-23 23 23-13" />
        <path d="M83 38l3-2m-3 12 3-2m-3 12 3-2" />
      <% else %>
        <path class="ground" d="M8 81l12 7 75-41-13-7z" />
        <path class="face" d="M9 48 82 9l6 3v32L15 84l-6-4z" />
        <path class="edge" d="M9 48l6 4v32l-6-4zM15 52l73-40v32L15 84z" />
        <g transform="matrix(1 -.55 0 1 15 52)">
          <path class="face" d="M0 0h73v31H0z" />
          <g :for={t <- @chips} transform={t}>
            <rect class="edge" width="10" height="15" rx="1" />
            <path d="M1 4h8M3 0v-2m4 2v-2m-4 17v2m4-2v2" />
          </g>
          <path d="M0 26h73" /><path class="pins" d={@pins} />
        </g>
      <% end %>
    </svg>
    """
  end

  ## ── Values ────────────────────────────────────────────────────

  @doc "Bytes as a short binary size (`9.4 GiB`, `768 MiB`); nil stays nil."
  def size(nil), do: nil

  def size(bytes) when is_number(bytes) do
    {n, unit} = split(bytes)
    n <> " " <> unit
  end

  defp split(bytes) do
    case Enum.find(@units, fn {factor, _} -> bytes >= factor end) do
      {factor, unit} -> {num(bytes / factor), unit}
      nil -> {Integer.to_string(round(bytes)), "B"}
    end
  end

  defp num(x) when x >= 100, do: x |> round() |> Integer.to_string()

  defp num(x) do
    x
    |> Kernel.*(1.0)
    |> Float.round(1)
    |> :erlang.float_to_binary(decimals: 1)
    |> String.trim_trailing(".0")
  end

  defp usage(%{} = sample, key) do
    case Map.get(sample, key) do
      %{used: used, total: total, available: available} = u
      when is_integer(used) and is_integer(total) and total > 0 and is_integer(available) ->
        u

      _ ->
        nil
    end
  end

  defp usage(_sample, _key), do: nil

  defp used(sample, key), do: (u = usage(sample, key)) && u.used

  # Rounded for display, but never up onto the warning line (79.5% reads 79%).
  defp percent(%{used: used, total: total} = u) do
    pct = used |> Kernel.*(100 / total) |> clamp() |> round()
    if warn?(u), do: pct, else: min(pct, @warn - 1)
  end

  defp warn?(nil), do: false
  defp warn?(%{used: used, total: total}), do: used * 100 >= @warn * total

  defp positive?(n), do: is_integer(n) and n > 0

  defp clamp(x), do: x |> max(0) |> min(100)

  defp fmt(x),
    do: x |> Kernel.*(1.0) |> Float.round(1) |> :erlang.float_to_binary([:compact, decimals: 1])

  defp hm(%DateTime{} = at), do: Calendar.strftime(at, "%H:%M")

  defp state(nil, _stale?, _ram, _disk), do: {:idle, "No reading", "idle"}
  defp state(_current, true, _ram, _disk), do: {:waiting, "Delayed", "wait"}

  defp state(_current, false, ram, disk) do
    cond do
      warn?(disk) -> {:waiting, "Disk low", "wait"}
      ram == nil or disk == nil -> {:idle, "Incomplete reading", "idle"}
      true -> {:done, "Normal", "done"}
    end
  end

  defp stamp(%{at: %DateTime{} = at}, true), do: "Last reading #{hm(at)} UTC"
  defp stamp(%{at: %DateTime{} = at}, false), do: "#{hm(at)} UTC"
  defp stamp(_current, _stale?), do: "No reading yet"

  # What Simple may offer: the reviewed, eligible Claude Code cache only, why it is paused,
  # and whether a Rescan would lift the pause (nothing rescans on its own).
  defp review(%{data: data, storage: storage, inventory: inventory, scanning?: scanning?}) do
    {reason, rescan?} =
      cond do
        data.stale? -> {"Paused while readings are delayed.", false}
        scanning? -> {"Checking disk use…", false}
        not fresh?(inventory) -> {"Scan is over two minutes old.", true}
        true -> {nil, false}
      end

    bytes = eligible_cache(storage)

    %{
      bytes: bytes,
      reason: reason,
      rescan?: rescan?,
      # Only a finished scan under two minutes old may say there is no cache.
      current?: not scanning? and fresh?(inventory),
      # A finished scan that could not verify the homes measured no cache at all.
      unverified?: storage != nil and bytes == nil and not scanning?
    }
  end

  # Measured only when the homes were verified; otherwise unknown, never 0.
  defp eligible_cache(%{harnesses: harnesses}) do
    Enum.find_value(harnesses, fn
      %{adapter: :claude_code, status: :managed, eligible_cache_bytes: bytes} -> bytes
      _ -> nil
    end)
  end

  defp eligible_cache(_storage), do: nil

  defp fresh?(%{at: %DateTime{} = at}), do: DateTime.diff(DateTime.utc_now(), at) <= @review_ttl
  defp fresh?(_inventory), do: false

  # Two separate measures, never parts of host RAM used: the BEAM's own allocation (not its
  # resident size) and the summed RSS of local agent process trees, which counts shared pages
  # once per process.
  defp account(current, measured) do
    app = current && Map.get(current, :app_ram)

    [
      is_integer(app) && "Cympho (BEAM allocation) #{size(app)}",
      measured && "Local agent processes (RSS) #{size(measured)}"
    ]
    |> Enum.filter(& &1)
    |> case do
      [] ->
        nil

      parts ->
        Enum.join(parts, " · ") <>
          ". Measured separately; shared pages count in each process, so these do not add up to memory used."
    end
  end

  defp top_local?(%{parent_id: nil}, _by_id), do: true

  defp top_local?(%{parent_id: id}, by_id),
    do: is_map(by_id[id]) and not local_now?(by_id[id]) and top_local?(by_id[id], by_id)

  # Runs here now: configured local, or a gateway agent on a local fallback.
  defp local_now?(row), do: not row.remote? or Map.get(row, :runtime) != nil

  # Has local readings to show: runs here now or ran here in the window.
  defp local_row?(row), do: local_now?(row) or row.peak != nil

  @doc """
  Places one value per history sample on the interval's fixed slots (60 minutes or 24
  hours) that end at the newest sample. A slot without a sample keeps `value: nil`.
  """
  def place([], _values, _interval), do: []

  def place(history, values, interval) do
    {n, step} = if interval == :hour, do: {24, 3600}, else: {60, 60}
    last = history |> List.last() |> Map.fetch!(:at) |> DateTime.to_unix() |> div(step)

    # The newest sample in a slot wins; a placeholder never hides a measured value.
    taken =
      history
      |> Enum.zip(values)
      |> Enum.reduce(%{}, fn {%{at: at}, value}, acc ->
        slot = n - 1 - (last - div(DateTime.to_unix(at), step))

        cond do
          slot not in 0..(n - 1) -> acc
          value == nil and Map.has_key?(acc, slot) -> acc
          true -> Map.put(acc, slot, {at, value})
        end
      end)

    for slot <- 0..(n - 1) do
      start = DateTime.from_unix!((last - (n - 1 - slot)) * step)
      {at, value} = Map.get(taken, slot, {start, nil})
      %{slot: start, at: at, value: value}
    end
  end

  # Newest first, from the oldest slot that has any value; gaps inside stay as "No sample".
  defp table_rows(series) do
    series
    |> Enum.zip_with(fn cells -> {hd(cells).at, Enum.map(cells, & &1.value)} end)
    |> Enum.drop_while(fn {_at, values} -> Enum.all?(values, &is_nil/1) end)
    |> Enum.reverse()
  end

  defp zero_axis(values, total) do
    hi = total || values |> Enum.max(fn -> 0 end) |> ceil_to(@gib)
    {0, max(hi, @gib)}
  end

  # Disk barely moves, so its trend uses whole 4 GiB steps around the samples.
  defp tight_axis([], total), do: zero_axis([], total)

  defp tight_axis(values, total) do
    {min, max} = Enum.min_max(values)
    step = 4 * @gib
    lo = max(div(max(min - @gib, 0), step) * step, 0)
    hi = ceil_to(max + @gib, step)
    hi = if total, do: min(hi, total), else: hi
    if hi > lo, do: {lo, hi}, else: {0, max(hi, @gib)}
  end

  defp ceil_to(value, step), do: div(value + step - 1, step) * step

  # An agent peaking under 1 GiB reads in MiB, up to the next power of two (1, 2, 4 … 1024),
  # so a few MiB is not a flat line on a 1 GiB floor; from 1 GiB, the GiB axis as before.
  defp agent_axis(values) do
    case Enum.max(values, fn -> 0 end) do
      peak when peak < @gib ->
        {0, @mib |> Stream.iterate(&(&1 * 2)) |> Enum.find(&(&1 >= peak)), @mib}

      _peak ->
        {lo, hi} = zero_axis(values, nil)
        {lo, hi, @gib}
    end
  end

  # The chart's full scale: the current total, else the newest total in history.
  defp total(%{total: total}, _history, _key), do: total

  defp total(nil, history, key) do
    history |> Enum.reverse() |> Enum.find_value(&((u = usage(&1, key)) && u.total))
  end

  defp name(:memory), do: "Memory"
  defp name(:disk), do: "Disk storage"
  defp glyph_name(:memory), do: :ram
  defp glyph_name(:disk), do: :disk
  defp left_word(:memory), do: "available"
  defp left_word(:disk), do: "free"
  defp range(:hour), do: "Last 24 hours"
  defp range(_minute), do: "Last hour"
  defp tick(:hour), do: "hour"
  defp tick(_minute), do: "minute"
end
