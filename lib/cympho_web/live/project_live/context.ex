defmodule CymphoWeb.ProjectLive.Context do
  @moduledoc """
  The project Context shelf: attach menu + inline composer + reference rows.

  Rendering/functions only; `ProjectLive.Show` owns the events and state.
  Creation is active-project writer-only; removal is manager-only (including
  archived projects); members can read. Server-side rechecks live in Show.
  """

  use Phoenix.Component

  use Phoenix.VerifiedRoutes,
    endpoint: CymphoWeb.Endpoint,
    router: CymphoWeb.Router,
    statics: CymphoWeb.static_paths()

  import CymphoWeb.Components.R3, only: [r3_icon: 1, pill: 1]
  import CymphoWeb.Components, only: [input: 1]

  @kinds [
    {"link", %{label: "Link", heading: "Link", icon: "i-globe"}},
    {"note", %{label: "Text note", heading: "Text note", icon: "i-pencil"}},
    {"document", %{label: "Document", heading: "Document", icon: "i-doc"}},
    {"media", %{label: "Media", heading: "Media", icon: "i-play"}}
  ]
  @metadata Map.new(@kinds)

  defp kind_meta(kind), do: Map.fetch!(@metadata, to_string(kind))
  defp kind_icon(kind), do: kind_meta(kind).icon

  @doc "Human file size for shelf metadata."
  def format_size(size) when is_integer(size) and size >= 1024 * 1024,
    do: "#{Float.round(size / (1024 * 1024), 1)} MB"

  def format_size(size) when is_integer(size) and size >= 1024,
    do: "#{Float.round(size / 1024, 1)} KB"

  def format_size(size) when is_integer(size), do: "#{size} B"
  def format_size(_size), do: ""

  @doc "Short slug preview mirroring the server key (final key is server-generated)."
  def key_preview(name) when is_binary(name) and name != "" do
    slug =
      name
      |> String.normalize(:nfd)
      |> String.replace(~r/[̀-ͯ]/u, "")
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/u, "-")
      |> String.trim("-")
      |> String.slice(0, 24)
      |> String.trim_trailing("-")

    if slug == "", do: nil, else: slug
  end

  def key_preview(_name), do: nil

  attr :id, :string, required: true
  attr :project, :any, required: true
  attr :can_attach, :boolean, default: false
  attr :align, :string, default: "right"
  attr :patch, :boolean, default: false

  @doc """
  The Attach disclosure. From the index these are navigable real links to
  `?attach=KIND#project-context-form` (a live_redirect to show); on show the
  same hrefs are `patch`es so only the matching inline form replaces. Both
  keep the href, so the choice still works as a plain link.
  """
  def attach_menu(assigns) do
    assigns =
      assigns
      |> assign(:kinds, @kinds)
      |> assign(:links, fn kind ->
        "/projects/#{assigns.project.id}?attach=#{kind}#project-context-form"
      end)

    ~H"""
    <details
      id={@id}
      class="cympho-menu pj-attach-menu"
      phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}
    >
      <summary class="pl kebab pj-attach-trigger" aria-label={"Attach to #{@project.name}"}>
        <.r3_icon name="i-plus" />Attach<.r3_icon name="i-chev-down" class="ico s14" />
      </summary>
      <div class={["menu pj-attach-panel", @align == "left" && "al"]}>
        <.link
          :for={{kind, meta} <- @kinds}
          patch={@patch && @links.(kind)}
          navigate={!@patch && @links.(kind)}
          class="pj-attach-item"
        >
          <.r3_icon name={meta.icon} />{meta.label}
        </.link>
      </div>
    </details>
    """
  end

  attr :project, :any, required: true
  attr :resources, :list, default: []
  attr :can_attach, :boolean, default: false
  attr :can_remove, :boolean, default: false
  attr :attach_kind, :any, default: nil
  attr :context_form, :any, default: nil
  attr :uploads, :any, default: nil
  attr :key_preview, :any, default: nil
  attr :file_error, :any, default: nil

  @doc "The shelf: optional inline composer band plus the reference rows."
  def context_shelf(assigns) do
    ~H"""
    <section
      id="project-context"
      class="card pj-context"
      aria-labelledby="pj-context-h"
      data-testid="project-context"
    >
      <div class="card-h band">
        <h2 class="h2" id="pj-context-h">Context</h2>
        <span class="meta mono">{length(@resources)}</span>
        <.attach_menu :if={@can_attach} id="project-context-attach-menu" project={@project} patch />
      </div>

      <p :if={@file_error && !@attach_kind} class="pj-file-error" role="alert">
        {@file_error}
      </p>

      <div
        :if={@attach_kind}
        id={"project-context-form-wrap-#{@project.id}-#{@attach_kind}"}
        class="pj-context-form-wrap"
        phx-mounted={Phoenix.LiveView.JS.focus_first()}
      >
        <.context_form
          project={@project}
          attach_kind={@attach_kind}
          context_form={@context_form}
          uploads={@uploads}
          key_preview={@key_preview}
          file_error={@file_error}
        />
      </div>

      <ul :if={@resources != []} class="rows pj-context-rows">
        <li
          :for={resource <- @resources}
          id={"project-context-#{resource.id}"}
          class="row lrow pj-context-row"
        >
          <span class="kt"><.r3_icon name={kind_icon(resource.kind)} /></span>
          <span class="row-main">
            <span class="rt pn-wrap">
              <span class="pj-ctx-name">{resource.name}</span>
              <span class="mono pj-ctx-key">{resource.key}</span>
              <span :if={resource.description not in [nil, ""]} class="pj-ctx-desc" phx-no-format>{resource.description}</span>
              <span
                :if={resource.kind == :link and resource.url not in [nil, ""]}
                class="mono pj-ctx-meta pn-wrap"
              >
                {resource.url}
              </span>
              <span
                :if={resource.kind in [:document, :media] and resource.filename not in [nil, ""]}
                class="pj-ctx-meta pn-wrap"
              >
                {resource.filename}<span :if={resource.file_size}>
                  · {format_size(resource.file_size)}
                </span>
              </span>
            </span>
            <details
              :if={resource.kind == :note and resource.body not in [nil, ""]}
              id={"project-context-note-#{resource.id}"}
              class="pj-ctx-note"
              phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}
            >
              <summary class="pl">Read<.r3_icon name="i-chev-down" class="ico s14" /></summary>
              <p class="pj-ctx-body">{resource.body}</p>
            </details>
          </span>
          <span class="lr-acts pj-ctx-acts">
            <a
              :if={resource.kind == :link}
              class="pl"
              href={resource.url}
              target="_blank"
              rel="noopener noreferrer"
            >
              Open<.r3_icon name="i-external" />
            </a>
            <a
              :if={resource.kind in [:document, :media]}
              class="pl"
              href={~p"/projects/#{@project.id}/context/#{resource.id}/download"}
            >
              <.r3_icon name="i-chev-down" />Download
            </a>
            <button
              :if={@can_remove}
              type="button"
              class="pl warn"
              phx-click="delete_context_resource"
              phx-value-id={resource.id}
              data-confirm={"Remove #{resource.name}?"}
              aria-label={"Remove #{resource.name}"}
            >
              Remove
            </button>
          </span>
        </li>
      </ul>

      <p :if={@resources == []} class="gl-sub pn-line pj-ctx-empty">
        No links, notes or files attached yet.
      </p>
    </section>
    """
  end

  attr :project, :any, required: true
  attr :attach_kind, :string, required: true
  attr :context_form, :any, default: nil
  attr :uploads, :any, default: nil
  attr :key_preview, :any, default: nil
  attr :file_error, :any, default: nil

  def context_form(assigns) do
    meta = kind_meta(assigns.attach_kind)
    assigns = assign(assigns, :meta, meta)

    ~H"""
    <div class="pj-context-form-head">
      <span class="kt"><.r3_icon name={@meta.icon} /></span>
      <h3 class="pj-context-form-title">{@meta.heading}</h3>
      <span :if={@key_preview} class="mono pj-ctx-key-preview" aria-live="polite">
        {@key_preview}
      </span>
    </div>

    <.form
      :if={@context_form}
      for={@context_form}
      id="project-context-form"
      phx-submit="save_context_resource"
      phx-change="validate_context_resource"
      phx-mounted={Phoenix.LiveView.JS.focus_first()}
      class="pj-context-form"
    >
      <div class="flds">
        <.input
          field={@context_form[:name]}
          label="Name"
          placeholder={
            if @attach_kind in ["document", "media"],
              do: "Optional — uses the file name",
              else: "e.g. Production URL"
          }
        />
        <.input field={@context_form[:description]} label="Description" type="textarea" rows={2} />
        <.input
          :if={@attach_kind == "link"}
          field={@context_form[:url]}
          label="URL"
          placeholder="https://example.com/app"
        />
        <.input
          :if={@attach_kind == "note"}
          field={@context_form[:body]}
          label="Note"
          type="textarea"
          rows={5}
          wrapper_class="full"
        />
      </div>

      <div
        :if={@attach_kind in ["document", "media"] && @uploads}
        class="pj-drop"
        phx-drop-target={@uploads.context_file.ref}
      >
        <label class="pj-drop-label" hidden={@uploads.context_file.entries != []}>
          <span class="pl"><.r3_icon name="i-plus" />Choose a file</span>
          <span>or drop it here · Up to 10 MB</span>
          <.live_file_input upload={@uploads.context_file} class="sr-only" />
        </label>
        <div :for={entry <- @uploads.context_file.entries} class="pj-upload-row">
          <span class="pn-wrap">{entry.client_name}</span>
          <span :if={entry.client_size} class="mono pj-upload-size">
            {format_size(entry.client_size)}
          </span>
          <span class="mono">{entry.progress}%</span>
          <progress value={entry.progress} max="100" aria-label={"Uploading #{entry.client_name}"}>
          </progress>
          <button
            type="button"
            class="pl warn"
            phx-click="cancel_context_upload"
            phx-value-ref={entry.ref}
            aria-label={"Remove #{entry.client_name}"}
          >
            Remove
          </button>
          <p
            :for={entry_error <- Phoenix.Component.upload_errors(@uploads.context_file, entry)}
            class="pj-file-error"
            role="alert"
          >
            {upload_error_text(entry_error)}
          </p>
        </div>
        <p
          :for={stream_error <- Phoenix.Component.upload_errors(@uploads.context_file)}
          class="pj-file-error"
          role="alert"
        >
          {upload_error_text(stream_error)}
        </p>
      </div>

      <p :if={@file_error} class="pj-file-error" role="alert">{@file_error}</p>

      <div class="pj-context-form-actions">
        <.pill
          type="submit"
          disabled={submit_disabled?(@attach_kind, @uploads, @file_error)}
          phx-disable-with="Saving…"
        >
          Attach
        </.pill>
        <button
          type="button"
          class="pl"
          phx-click="close_context_form"
        >
          Cancel
        </button>
      </div>
    </.form>
    """
  end

  defp submit_disabled?(kind, %{context_file: upload}, file_error)
       when kind in ["document", "media"] do
    not is_nil(file_error) or upload.errors != [] or
      Enum.any?(upload.entries, &(!&1.valid? or !&1.done? or &1.cancelled?))
  end

  defp submit_disabled?(_kind, _uploads, _file_error), do: false

  def upload_error_text(:too_large), do: "That file is too large — the limit is 10 MB."
  def upload_error_text(:too_many_files), do: "Only one file can be attached at a time."
  def upload_error_text(:not_accepted), do: "That file type is not accepted here."
  def upload_error_text(_error), do: "That file could not be uploaded."
end
