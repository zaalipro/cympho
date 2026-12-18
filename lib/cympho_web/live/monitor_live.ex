defmodule CymphoWeb.MonitorLive do
  @moduledoc """
  Monitor (Team → Monitor): host RAM and disk headroom, agent RAM history and
  the company's local files, for server operators only.

  `CymphoWeb.MonitorAccess` gates the live session and every callback. This
  view owns all state. Cleanup only ever submits the inventory the operator
  reviewed, with the single-use review token that review issued, and
  `Cympho.Monitor.Storage.clean/5` rechecks access, activity and age again.
  Nothing from the browser names a file, path or target.
  """
  use CymphoWeb, :live_view

  require Logger

  alias Cympho.Monitor
  alias Cympho.Monitor.{Sampler, Storage}
  alias CymphoWeb.MonitorLive.{Files, Readings}

  @refresh_ms 10_000
  @review_ttl_seconds 120
  # Same bound as Cympho.Monitor's stale flag, checked again at confirm time.
  @reading_ttl_seconds 90
  @log_limit 10
  @stale_message "Readings are out of date. Scan storage, then review again."

  @intervals %{"minute" => :minute, "hour" => :hour}
  @tabs %{"agents" => :agents, "storage" => :storage}
  @groups %{"harness" => :harness, "agent" => :agent}

  @impl true
  def mount(_params, session, socket) do
    socket =
      socket
      |> assign(
        page_title: "Monitor",
        # Cleanup hands it to Storage.clean/5, which rechecks the session before removing.
        monitor_session_version: session["session_version"],
        interval: :minute,
        tab: :agents,
        history?: false,
        expanded: nil,
        group: :harness,
        inventory: nil,
        storage: nil,
        dialog: nil,
        harness: nil,
        ack?: false,
        receipt: nil,
        review: nil,
        scanning?: false,
        cleaning?: false,
        visit_log: []
      )
      |> read_data()

    if connected?(socket) do
      Sampler.subscribe()
      schedule_refresh()
      {:ok, start_scan(socket)}
    else
      {:ok, socket}
    end
  end

  @impl true
  def handle_event("interval", params, socket) do
    case Map.fetch(@intervals, params["value"]) do
      {:ok, interval} ->
        {:noreply,
         socket
         |> assign(:interval, interval)
         |> read_data()
         |> push_event("monitor:interval", %{value: params["value"]})}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("tab", params, socket),
    do: {:noreply, pick(socket, :tab, @tabs, params["value"])}

  def handle_event("group", params, socket),
    do: {:noreply, pick(socket, :group, @groups, params["value"])}

  def handle_event("history", _params, socket),
    do: {:noreply, update(socket, :history?, &(!&1))}

  def handle_event("agent", params, socket) do
    %{expanded: expanded, data: data} = socket.assigns
    id = params["id"]

    expanded =
      cond do
        id != nil and id == expanded -> nil
        Enum.any?(list(data, :agents), &(&1.id == id)) -> id
        true -> expanded
      end

    {:noreply, assign(socket, :expanded, expanded)}
  end

  def handle_event("scan", _params, socket), do: {:noreply, start_scan(socket)}

  def handle_event("manage", params, socket) do
    adapter = params["adapter"]

    case Enum.find(list(socket.assigns.storage, :harnesses), &(to_string(&1.adapter) == adapter)) do
      %{adapter: harness} -> {:noreply, open(socket, :manage, harness)}
      nil -> {:noreply, socket}
    end
  end

  # Only one retained home exists (Claude Code), so both reviews name it here, never the client.
  def handle_event("review_cache", _params, socket),
    do: {:noreply, open(socket, :cache, :claude_code)}

  def handle_event("review_sessions", _params, socket),
    do: {:noreply, open(socket, :sessions, :claude_code)}

  # A confirmed cleanup cannot be called back: the dialog stays until its result arrives.
  def handle_event(event, _params, %{assigns: %{cleaning?: true}} = socket)
      when event in ["ack", "close"],
      do: {:noreply, socket}

  def handle_event("ack", _params, %{assigns: %{dialog: :sessions}} = socket),
    do: {:noreply, update(socket, :ack?, &(!&1))}

  def handle_event("ack", _params, socket), do: {:noreply, socket}

  def handle_event("close", _params, socket), do: {:noreply, close_dialog(socket)}

  def handle_event("confirm", params, socket) do
    case confirmable(socket.assigns, params["review"], DateTime.utc_now()) do
      {:ok, kind} ->
        {:noreply, start_clean(socket, kind)}

      {:error, :stale} ->
        {:noreply, put_flash(socket, :error, @stale_message)}

      {:error, :nothing} ->
        {:noreply, put_flash(socket, :error, "Nothing is eligible for cleanup now.")}

      {:error, _reason} ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_info(:refresh, socket) do
    schedule_refresh()
    {:noreply, socket |> read_data() |> expire_review(DateTime.utc_now())}
  end

  # The sampler broadcasts only the newest reading's time; the page re-reads
  # the ETS live window from the roster it already holds, so a live tick
  # never queries the database. The MonitorAccess hook still rechecks access
  # before this runs.
  def handle_info({:monitor_live, _at}, socket) do
    %{current_company: %{id: company_id}, data: data} = socket.assigns

    live =
      Monitor.live(
        data.roster || [],
        Sampler.live(company_id),
        DateTime.utc_now(),
        data.enabled?,
        data.local_ready?
      )

    {:noreply, assign(socket, :live, live)}
  end

  # Company broadcasts for the shell's badges (UserAuth hooks) also reach this view.
  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:scan, {:ok, {:ok, inventory}}, socket) do
    {:noreply,
     socket
     |> assign(scanning?: false, inventory: inventory)
     |> assign_storage()
     |> drop_review()}
  end

  def handle_async(:scan, result, socket) do
    if match?({:exit, _}, result) do
      Logger.warning("monitor storage scan stopped",
        component: "monitor",
        company_id: socket.assigns.current_company.id
      )
    end

    {:noreply,
     socket
     |> assign(scanning?: false, inventory: nil, storage: nil)
     |> drop_review()
     |> put_flash(:error, "Storage could not be read. Scan again.")}
  end

  def handle_async(:clean, {:ok, {:ok, receipt}}, socket) do
    {:noreply,
     socket
     |> assign(
       cleaning?: false,
       dialog: :receipt,
       receipt: receipt,
       review: nil,
       ack?: false,
       visit_log: merge_log([receipt], socket.assigns.visit_log)
     )
     |> start_scan()}
  end

  # Storage logs and records an unknown outcome itself; the page only says so and rescans.
  def handle_async(:clean, {:ok, {:error, :unknown}}, socket), do: {:noreply, stopped(socket)}

  def handle_async(:clean, {:ok, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(cleaning?: false, dialog: nil, harness: nil, review: nil, ack?: false)
     |> put_flash(:error, clean_error(reason))}
  end

  def handle_async(:clean, {:exit, _reason}, socket) do
    Logger.warning("monitor cleanup stopped",
      component: "monitor",
      company_id: socket.assigns.current_company.id
    )

    {:noreply, stopped(socket)}
  end

  @doc """
  Whether `review` confirms the open cleanup review: `{:ok, :cache | :sessions}`
  or `{:error, reason}`. It must be the exact token of the review on screen,
  with nothing running, the sessions acknowledgement given, a reading at most
  #{@reading_ttl_seconds} seconds old, an inventory at most #{@review_ttl_seconds}
  seconds old and something eligible.
  """
  def confirmable(assigns, review, now) do
    kind = assigns.dialog

    cond do
      kind not in [:cache, :sessions] or not same_review?(assigns.review, review) ->
        {:error, :unreviewed}

      assigns.cleaning? or assigns.scanning? ->
        {:error, :busy}

      kind == :sessions and assigns.ack? != true ->
        {:error, :unacknowledged}

      not fresh?(assigns, now) ->
        {:error, :stale}

      not eligible?(assigns.inventory, kind) ->
        {:error, :nothing}

      true ->
        {:ok, kind}
    end
  end

  @doc "This visit's receipts and the stored log, each once, newest first, at most #{@log_limit}."
  def merge_log(visit, stored) do
    (List.wrap(visit) ++ List.wrap(stored))
    |> Enum.uniq()
    |> Enum.sort_by(& &1.at, {:desc, DateTime})
    |> Enum.take(@log_limit)
  end

  defp same_review?(expected, given) when is_binary(expected) and is_binary(given),
    do: Plug.Crypto.secure_compare(expected, given)

  defp same_review?(_expected, _given), do: false

  defp fresh?(
         %{
           data: %{stale?: false, current: %{at: %DateTime{} = read_at}},
           inventory: %{at: %DateTime{} = at}
         },
         now
       ),
       do:
         DateTime.diff(now, read_at, :second) in 0..@reading_ttl_seconds and
           DateTime.diff(now, at, :second) <= @review_ttl_seconds

  defp fresh?(_assigns, _now), do: false

  defp eligible?(%{eligible: entries}, :cache),
    do: Enum.any?(entries, &match?(%{cache_bytes: b} when is_integer(b) and b > 0, &1))

  defp eligible?(%{eligible: entries}, :sessions),
    do: Enum.any?(entries, &match?(%{session_count: n} when is_integer(n) and n > 0, &1))

  defp eligible?(_inventory, _kind), do: false

  defp clean_error(:forbidden), do: "You no longer have access to clean up."
  defp clean_error(_reason), do: "Cleanup did not go ahead. Scan storage and review again."

  defp stopped(socket) do
    socket
    |> assign(cleaning?: false, dialog: nil, harness: nil, review: nil, ack?: false)
    |> put_flash(
      :error,
      "Cleanup stopped without a result, so some files may already be gone. Storage is being scanned again."
    )
    |> start_scan()
  end

  defp read_data(socket) do
    %{current_company: %{id: company_id}, interval: interval} = socket.assigns
    data = Monitor.read(company_id, interval)

    live =
      Monitor.live(
        data.roster || [],
        Sampler.live(company_id),
        DateTime.utc_now(),
        data.enabled?,
        data.local_ready?
      )

    socket |> assign(:data, data) |> assign(:live, live) |> assign_storage()
  end

  defp assign_storage(%{assigns: %{inventory: nil}} = socket), do: assign(socket, :storage, nil)

  defp assign_storage(%{assigns: %{data: data, inventory: inventory}} = socket),
    do: assign(socket, :storage, Monitor.storage_rows(data, inventory))

  defp start_scan(%{assigns: %{scanning?: true}} = socket), do: socket
  defp start_scan(%{assigns: %{cleaning?: true}} = socket), do: socket

  defp start_scan(socket) do
    company_id = socket.assigns.current_company.id

    socket
    |> assign(:scanning?, true)
    |> start_async(:scan, fn -> Storage.scan(company_id) end)
  end

  # The exact inventory the operator reviewed; Storage.clean/5 revalidates all of it.
  defp start_clean(socket, kind) do
    %{
      current_user: user,
      current_company: %{id: company_id},
      inventory: inventory,
      monitor_session_version: version
    } = socket.assigns

    user = Map.put(user, :session_version, version)

    socket
    |> assign(cleaning?: true, review: nil)
    |> start_async(:clean, fn ->
      Storage.clean(user, company_id, inventory, :claude_code, kind)
    end)
  end

  defp open(%{assigns: %{cleaning?: true}} = socket, _dialog, _harness), do: socket

  # Nothing opens during a scan: what it would show is about to be replaced.
  defp open(%{assigns: %{scanning?: true}} = socket, _dialog, _harness), do: socket

  defp open(%{assigns: %{inventory: nil}} = socket, dialog, _harness)
       when dialog in [:cache, :sessions],
       do: socket

  defp open(socket, dialog, harness) do
    review = if dialog in [:cache, :sessions], do: new_review()
    assign(socket, dialog: dialog, harness: harness, review: review, ack?: false, receipt: nil)
  end

  # Cancel on saved sessions returns to that harness; anything else closes.
  defp close_dialog(socket) do
    {dialog, harness} =
      case socket.assigns do
        %{dialog: :sessions, harness: harness} -> {:manage, harness}
        _ -> {nil, nil}
      end

    assign(socket, dialog: dialog, harness: harness, review: nil, ack?: false, receipt: nil)
  end

  # A new inventory was never reviewed: an open review closes instead of acting on it.
  defp drop_review(%{assigns: %{dialog: dialog}} = socket) when dialog in [:cache, :sessions] do
    socket
    |> close_dialog()
    |> put_flash(:info, "Storage was scanned again. Review the cleanup again.")
  end

  defp drop_review(socket), do: socket

  # A review that can no longer be confirmed closes with the reason, not a dead Confirm.
  defp expire_review(%{assigns: %{dialog: dialog, cleaning?: false} = assigns} = socket, now)
       when dialog in [:cache, :sessions] do
    if fresh?(assigns, now),
      do: socket,
      else: socket |> close_dialog() |> put_flash(:error, @stale_message)
  end

  defp expire_review(socket, _now), do: socket

  defp new_review, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  defp pick(socket, key, allowed, value) do
    case Map.fetch(allowed, value) do
      {:ok, choice} -> assign(socket, key, choice)
      :error -> socket
    end
  end

  defp list(%{} = map, key), do: Map.get(map, key) || []
  defp list(_other, _key), do: []

  defp schedule_refresh, do: Process.send_after(self(), :refresh, @refresh_ms)

  defp with_log(nil, _visit_log), do: nil

  defp with_log(inventory, visit_log),
    do: Map.put(inventory, :log, merge_log(visit_log, Map.get(inventory, :log)))
end
