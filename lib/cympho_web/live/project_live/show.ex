defmodule CymphoWeb.ProjectLive.Show do
  use CymphoWeb, :live_view
  import Ecto.Query
  alias Cympho.{CompanyRBAC, Goals, ProjectResources, Projects, Repo, Secrets, Workspaces}
  alias Cympho.Issues.Issue
  alias Cympho.Projects.Resource
  alias CymphoWeb.ProjectLive.Context
  alias CymphoWeb.Toast

  @attach_kinds ~w(link note document media)

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    if connected?(socket) && socket.assigns[:current_company] do
      Projects.subscribe(socket.assigns.current_company.id)
    end

    case scoped_get_project(id, socket) do
      {:ok, project} ->
        {:ok, assign_project(socket, project)}

      {:error, :not_found} ->
        {:ok, push_navigate(socket, to: ~p"/projects")}
    end
  end

  @impl true
  def handle_params(params, url, socket) do
    %{"id" => id} = params
    # The router gives /edit no live_action (router.ex), so the path tells them apart.
    editing? = url |> URI.parse() |> Map.get(:path, "") |> String.ends_with?("/edit")

    {:noreply,
     socket
     |> assign(:editing?, editing?)
     |> assign(:live_params, params)
     |> apply_action(socket.assigns.live_action, id, params)}
  end

  defp apply_action(socket, nil, id, params), do: apply_action(socket, :show, id, params)

  defp apply_action(socket, :show, id, params) do
    case scoped_get_project(id, socket) do
      {:ok, project} ->
        socket
        |> reset_context_if_project_changed(id)
        |> assign_project(project)
        |> sync_context_from_params(params)

      {:error, :not_found} ->
        put_flash(socket, :error, "Project not found") |> push_navigate(to: ~p"/projects")
    end
  end

  defp scoped_get_project(id, socket) do
    case socket.assigns[:current_company] do
      %{id: company_id} -> Projects.get_company_project(company_id, id)
      _ -> {:error, :not_found}
    end
  end

  defp save_context_resource(socket, kind, params, attrs) do
    with {:ok, project} <- refresh_project(socket),
         :ok <- require_writer(socket),
         :ok <- require_active(project) do
      case kind do
        kd when kd in ["document", "media"] ->
          save_context_file(socket, project, kind, params, attrs)

        _ ->
          result = ProjectResources.create(project.company_id, project.id, attrs)
          context_create_result(socket, project, kind, params, result)
      end
    else
      {:error, :forbidden} ->
        {:noreply, assign(socket, context_file_error: context_denied_text())}

      {:error, :archived} ->
        archived_save_error(socket)

      {:error, :not_found} ->
        {:noreply, push_navigate(socket, to: ~p"/projects")}
    end
  end

  defp save_context_file(socket, project, kind, params, attrs) do
    case context_upload_ready(
           socket.assigns[:uploads][:context_file],
           socket.private[:consumed_context_upload]
         ) do
      :ok ->
        {socket, result} = consume_context_file(socket, project, attrs)
        context_create_result(socket, project, kind, params, result)

      {:error, message} ->
        {:noreply, assign(socket, :context_file_error, message)}
    end
  end

  defp context_upload_ready(%{errors: [_ | _] = errors}, _consumed),
    do: {:error, upload_error_text(errors)}

  defp context_upload_ready(
         %{entries: [%{valid?: true, done?: true, cancelled?: false, uuid: uuid}]},
         consumed
       )
       when uuid != consumed, do: :ok

  defp context_upload_ready(%{entries: [_ | _]}, _consumed),
    do: {:error, "That file is still uploading — try again in a moment."}

  defp context_upload_ready(_, _consumed), do: {:error, file_error_text(:file_required)}

  defp consume_context_file(socket, project, attrs) do
    case consume_uploaded_entries(
           socket,
           :context_file,
           &create_context_file(&1, &2, project, attrs)
         ) do
      [{:consumed, uuid, result}] -> {put_private(socket, :consumed_context_upload, uuid), result}
      [error] -> {socket, error}
      [] -> {socket, {:error, :file_required}}
    end
  end

  # Create while the temporary file exists. Only correctable field errors
  # postpone consumption so the user can resubmit the original upload.
  defp create_context_file(%{path: path}, entry, project, attrs) do
    plug = %Plug.Upload{path: path, filename: entry.client_name, content_type: entry.client_type}

    case ProjectResources.create(project.company_id, project.id, attrs, plug) do
      {:error, %Ecto.Changeset{}} = error -> {:postpone, error}
      result -> {:ok, {:consumed, entry.uuid, result}}
    end
  end

  defp context_create_result(socket, project, _kind, _params, {:ok, _resource}) do
    # LiveView unregisters a consumed upload asynchronously. Clear only the
    # form here; cancelling the just-consumed channel can race its shutdown.
    socket =
      socket
      |> assign_project(project)
      |> clear_context_form()
      |> Toast.success("Attached.")

    {:noreply, push_patch(socket, to: ~p"/projects/#{project.id}")}
  end

  defp context_create_result(socket, _project, kind, params, {:error, %Ecto.Changeset{} = cs}) do
    form =
      context_to_form(clean_context_params(params, kind), kind, action: :validate, changeset: cs)

    {:noreply, assign(socket, context_form: form)}
  end

  defp context_create_result(socket, _project, _kind, _params, {:error, :archived}) do
    archived_save_error(socket)
  end

  defp context_create_result(socket, _project, _kind, _params, {:error, :not_found}) do
    {:noreply, push_navigate(socket, to: ~p"/projects")}
  end

  defp context_create_result(socket, _project, _kind, _params, {:error, reason})
       when reason in [
              :unsupported_media_type,
              :invalid_filename,
              :file_required,
              :empty_file,
              :file_too_large,
              :file_unreadable,
              :unexpected_file
            ] do
    {:noreply, assign(socket, context_file_error: file_error_text(reason))}
  end

  defp context_create_result(socket, _project, _kind, _params, _error) do
    {:noreply, assign(socket, context_file_error: "That reference could not be saved.")}
  end

  defp archived_save_error(socket) do
    case refresh_project(socket) do
      {:ok, project} ->
        {:noreply,
         socket
         |> assign_project(project)
         |> clear_context_form()
         |> Toast.error("This project is archived — nothing was attached.")}

      _ ->
        {:noreply, socket}
    end
  end

  defp context_denied_text,
    do: "Your company role does not allow that action."

  defp upload_error_text(errors) do
    errors
    |> Enum.map(fn {_ref, reason} -> reason end)
    |> Enum.uniq()
    |> Enum.map_join(" ", &Context.upload_error_text/1)
  end

  ## Project context shelf events (server rechecks role/project/archive)

  @impl true
  def handle_event("validate_context_resource", %{"resource" => params}, socket) do
    kind = socket.assigns[:attach_kind]
    attrs = clean_context_params(params, kind)

    {:noreply,
     socket
     |> assign(:context_form, context_to_form(attrs, kind, action: :validate))
     |> assign(:context_key_preview, Context.key_preview(attrs[:name] || attrs["name"]))}
  end

  def handle_event("validate_context_resource", _params, socket), do: {:noreply, socket}

  def handle_event("save_context_resource", %{"resource" => params}, socket) do
    kind = socket.assigns[:attach_kind]
    attrs = params |> clean_context_params(kind) |> Map.put(:kind, kind)

    cond do
      # Forged event (no open form / viewers never got one): fail closed with
      # the single shelf denial, beside the form, and persist nothing.
      socket.assigns.project.status == :archived and socket.assigns.company_writable ->
        {:noreply,
         assign(socket, context_file_error: "This project is archived — nothing was attached.")}

      kind not in @attach_kinds ->
        {:noreply, assign(socket, context_file_error: context_denied_text())}

      true ->
        save_context_resource(socket, kind, params, attrs)
    end
  end

  def handle_event("save_context_resource", _params, socket), do: {:noreply, socket}

  def handle_event("close_context_form", _params, socket) do
    project = socket.assigns.project
    {:noreply, push_patch(reset_context_form(socket), to: ~p"/projects/#{project.id}")}
  end

  def handle_event("cancel_context_upload", %{"ref" => ref}, socket) do
    {:noreply, cancel_context_uploads(socket, ref)}
  end

  def handle_event("cancel_context_upload", _params, socket), do: {:noreply, socket}

  def handle_event("delete_context_resource", %{"id" => id}, socket) do
    socket =
      if socket.assigns.attach_kind, do: socket, else: assign(socket, :context_file_error, nil)

    with {:ok, project} <- refresh_project(socket),
         :ok <- require_manager(socket),
         {:ok, _deleted} <- ProjectResources.delete(project.company_id, project.id, id) do
      {:noreply,
       socket
       |> assign_project(project)
       |> Toast.success("Removed.")}
    else
      {:error, :forbidden} ->
        {:noreply, Toast.error(socket, "Only a manager can remove attached references.")}

      {:error, :not_found} ->
        {:noreply, Toast.error(socket, "That reference was not found.")}
    end
  end

  def handle_event("delete_context_resource", _params, socket), do: {:noreply, socket}

  def handle_event("save", %{"project" => project_params}, socket) do
    case Projects.update_project(socket.assigns.project, project_params) do
      {:ok, project} ->
        {:noreply, socket |> assign_project(project) |> put_flash(:info, "Project updated")}

      {:error, changeset} ->
        {:noreply, assign(socket, form: to_form(changeset))}
    end
  end

  def handle_event("add_env", %{"env" => %{"key" => key, "value" => value}}, socket) do
    project = socket.assigns.project
    key = key |> to_string() |> String.trim() |> String.upcase()

    cond do
      key == "" or value in [nil, ""] ->
        {:noreply, put_flash(socket, :error, "Key and value are required")}

      not String.match?(key, ~r/^[A-Z][A-Z0-9_]*$/) ->
        {:noreply,
         put_flash(socket, :error, "Key must be uppercase letters, digits, underscores")}

      project.company_id == nil ->
        {:noreply, put_flash(socket, :error, "Project missing company - cannot store secrets")}

      true ->
        attrs = %{
          company_id: project.company_id,
          scope: "project",
          scope_id: project.id,
          key: key,
          value: value,
          description: "Project env var"
        }

        case Secrets.create_secret(attrs) do
          {:ok, _secret} ->
            {:noreply,
             socket
             |> assign_project(project)
             |> assign(:env_form, to_form(%{"key" => "", "value" => ""}, as: :env))
             |> put_flash(:info, "Added #{key}")}

          {:error, _changeset} ->
            {:noreply, put_flash(socket, :error, "Could not save env var")}
        end
    end
  end

  def handle_event("delete_env", %{"id" => id}, socket) do
    case Secrets.get_secret(id) do
      {:ok, secret} ->
        if secret_belongs_to_project?(secret, socket.assigns.project) do
          {:ok, _} = Secrets.delete_secret(secret)

          {:noreply,
           socket
           |> assign_project(socket.assigns.project)
           |> put_flash(:info, "Removed #{secret.key}")}
        else
          {:noreply, put_flash(socket, :error, "Environment variable not found")}
        end

      _ ->
        {:noreply, put_flash(socket, :error, "Environment variable not found")}
    end
  end

  @impl true
  def handle_info({:project_updated, updated_project}, socket) do
    if socket.assigns.project.id == updated_project.id do
      {:noreply, assign_project(socket, updated_project)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:project_deleted, _deleted_id}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/projects")}
  end

  defp list_project_issues(%{id: project_id}) do
    Issue
    |> where(project_id: ^project_id)
    |> order_by(desc: :inserted_at)
    |> limit(10)
    |> Repo.all()
  end

  defp list_project_secrets(%{id: id, company_id: company_id}) when is_binary(company_id) do
    Secrets.list_secrets(company_id, scope: "project", scope_id: id)
  end

  defp list_project_secrets(_), do: []

  defp secret_belongs_to_project?(secret, project) do
    secret.company_id == project.company_id and secret.scope == "project" and
      secret.scope_id == project.id
  end

  defp assign_project(socket, project) do
    socket =
      socket
      |> assign_new(:attach_kind, fn -> nil end)
      |> assign_new(:context_form, fn -> nil end)
      |> assign_new(:context_key_preview, fn -> nil end)
      |> assign_new(:context_file_error, fn -> nil end)
      |> assign_new(:upload_kind, fn -> nil end)

    issues = list_project_issues(project)
    health = project_health(project)
    goal_progress = Goals.list_goals_with_progress(project.id)
    project_workspaces = Workspaces.list_project_workspaces(project.id)
    secrets = list_project_secrets(project)
    resources = ProjectResources.list(project.company_id, project.id)
    can_attach = can_attach?(socket, project)
    can_remove = can_remove?(socket, project)

    socket
    |> assign(:page_title, (socket.assigns[:editing?] && "Edit #{project.name}") || project.name)
    |> assign(:project, project)
    |> assign(:form, to_form(Projects.change_project(project)))
    |> assign(:env_form, to_form(%{"key" => "", "value" => ""}, as: :env))
    |> assign(:issues, issues)
    |> assign(:goal_progress, goal_progress)
    |> assign(:project_workspaces, project_workspaces)
    |> assign(:secrets, secrets)
    |> assign(:project_health, health)
    |> assign(:context_resources, resources)
    |> assign(:can_attach_context, can_attach)
    |> assign(:can_remove_context, can_remove)
    |> assign(
      :project_command,
      project_command(project, health, goal_progress, project_workspaces)
    )
    |> reset_archived_context(project)
  end

  defp reset_archived_context(socket, %{status: :archived}), do: reset_context_form(socket)
  defp reset_archived_context(socket, _project), do: socket

  # Attach visibility/sync uses @company_writable (refreshed by the RBAC hook
  # on every param/event); the write event itself rechecks above via that
  # hook-driven assign too, so no extra role query is spent here.
  defp can_attach?(socket, project) do
    project.status != :archived and socket.assigns[:company_writable] == true
  end

  defp can_remove?(socket, _project) do
    case {socket.assigns[:current_user], socket.assigns[:current_company]} do
      {%{id: user_id}, %{id: company_id}} -> CompanyRBAC.manager?(user_id, company_id)
      _ -> false
    end
  end

  defp refresh_project(socket) do
    case socket.assigns[:current_company] do
      %{id: company_id} -> Projects.get_company_project(company_id, socket.assigns.project.id)
      _ -> {:error, :not_found}
    end
  end

  defp require_writer(socket) do
    # @company_writable was refreshed by the CompanyRBAC hook for this event.
    if socket.assigns[:company_writable] == true, do: :ok, else: {:error, :forbidden}
  end

  defp require_manager(socket) do
    case {socket.assigns[:current_user], socket.assigns[:current_company]} do
      {%{id: user_id}, %{id: company_id}} ->
        if CompanyRBAC.manager?(user_id, company_id), do: :ok, else: {:error, :forbidden}

      _ ->
        {:error, :forbidden}
    end
  end

  defp require_active(%{status: :archived}), do: {:error, :archived}
  defp require_active(_project), do: :ok

  # A patch to a different project must drop any draft/upload from the old
  # one before the new project's shelf renders (drafts never cross projects).
  defp reset_context_if_project_changed(socket, id) do
    case socket.assigns[:project] do
      %{id: ^id} -> socket
      %{id: _other} -> reset_context_form(socket)
      _ -> socket
    end
  end

  defp sync_context_from_params(socket, params) do
    kind = params["attach"]

    cond do
      socket.assigns[:editing?] ->
        # /edit owns focus; the context form never opens there.
        if socket.assigns[:attach_kind], do: reset_context_form(socket), else: socket

      kind not in @attach_kinds ->
        if socket.assigns[:attach_kind], do: reset_context_form(socket), else: socket

      not can_attach?(socket, socket.assigns.project) ->
        reset_context_form(socket)

      socket.assigns[:attach_kind] == kind and socket.assigns[:context_form] ->
        # Same kind patch: keep the draft.
        ensure_context_upload(socket, kind)

      true ->
        socket
        |> assign(:attach_kind, kind)
        |> assign(:context_form, context_to_form(%{}, kind))
        |> assign(:context_key_preview, nil)
        |> assign(:context_file_error, nil)
        |> ensure_context_upload(kind)
    end
  end

  defp ensure_context_upload(%{assigns: %{upload_kind: kind}} = socket, kind), do: socket

  defp ensure_context_upload(socket, kind) do
    socket = cancel_context_uploads(socket)

    if kind in ["document", "media"] do
      extensions =
        if kind == "document",
          do: ProjectResources.document_extensions(),
          else: ProjectResources.media_extensions()

      # Keep the same ref until LiveView unregisters old channels. MIME does
      # not know every allowed extension (e.g. .m4a), so apply the exact
      # extension set for preflight as well as the HTML picker.
      socket =
        if get_in(socket.assigns, [:uploads, :context_file]) do
          socket
        else
          allow_upload(socket, :context_file,
            accept: :any,
            max_entries: 1,
            max_file_size: ProjectResources.max_file_size(),
            auto_upload: true,
            progress: &context_upload_progress/3
          )
        end

      socket
      |> Phoenix.Component.update(:uploads, fn uploads ->
        conf = %{
          uploads.context_file
          | accept: Enum.join(extensions, ","),
            acceptable_exts: MapSet.new(extensions)
        }

        %{uploads | context_file: conf}
      end)
      |> assign(:upload_kind, kind)
    else
      assign(socket, :upload_kind, nil)
    end
  end

  defp context_upload_progress(:context_file, _entry, socket) do
    {:noreply, assign(socket, :context_file_error, nil)}
  end

  defp cancel_context_uploads(socket, ref \\ :all) do
    conf = socket.assigns[:uploads][:context_file]

    Enum.reduce(if(conf, do: conf.entries, else: []), socket, fn entry, acc ->
      # cancel_upload drops invalid/unregistered entries immediately. LiveView
      # owns the asynchronous unregister of consumed and cancelled channels.
      if (ref == :all or entry.ref == ref) and not entry.cancelled? and
           (is_nil(entry.uuid) or entry.uuid != socket.private[:consumed_context_upload]) do
        acc |> cancel_upload(:context_file, entry.ref) |> assign(:context_file_error, nil)
      else
        acc
      end
    end)
  end

  defp reset_context_form(socket) do
    socket |> cancel_context_uploads() |> clear_context_form()
  end

  defp clear_context_form(socket) do
    socket
    |> assign(:attach_kind, nil)
    |> assign(:context_form, nil)
    |> assign(:context_key_preview, nil)
    |> assign(:context_file_error, nil)
    |> assign(:upload_kind, nil)
  end

  # Only client fields survive; forged project/company/kind/key/bytes are dropped.
  defp clean_context_params(params, _kind) when not is_map(params), do: %{}

  defp clean_context_params(params, _kind) do
    for field <- [:name, :description, :url, :body],
        value = params[to_string(field)] || params[field],
        is_binary(value),
        into: %{} do
      {field, value}
    end
  end

  defp context_to_form(attrs, kind, opts \\ []) do
    draft = Resource.changeset(%Resource{}, Map.put(attrs, :kind, kind))

    errors =
      case Keyword.get(opts, :changeset) do
        nil when kind in ["document", "media"] ->
          # A blank title is derived from the validated filename on save.
          Enum.reject(draft.errors, fn {field, {_, meta}} ->
            field == :name and meta[:validation] == :required
          end)

        nil ->
          draft.errors

        changeset ->
          changeset.errors
      end

    to_form(%{draft | errors: errors, valid?: errors == [], action: opts[:action]},
      as: "resource",
      id: "context-#{kind}"
    )
  end

  defp file_error_text(:unsupported_media_type),
    do: "That file type is not accepted here."

  defp file_error_text(:invalid_filename), do: "That file name is not accepted here."
  defp file_error_text(:file_required), do: "Choose a file to attach."

  defp file_error_text(:empty_file), do: "That file is empty."
  defp file_error_text(:file_too_large), do: "That file is too large — the limit is 10 MB."
  defp file_error_text(:file_unreadable), do: "That file could not be read."
  defp file_error_text(:unexpected_file), do: "Links and notes do not take a file."

  defp project_health(%{company_id: company_id, id: project_id}) when is_binary(company_id) do
    company_id
    |> Projects.project_work_health()
    |> Map.get(project_id, Projects.empty_project_work_health())
  end

  defp project_health(_project), do: Projects.empty_project_work_health()

  defp project_command(project, health, goal_progress, project_workspaces) do
    state = project_state(project, health)

    %{
      heading: project_command_heading(state),
      detail: project_command_detail(project, state, health, goal_progress, project_workspaces),
      action_label: project_command_action_label(state),
      action_path: project_command_action_path(project, state)
    }
  end

  defp project_state(%{status: :archived}, _health), do: :archived
  defp project_state(_project, %{blocked: blocked}) when blocked > 0, do: :blocked
  defp project_state(_project, %{in_review: in_review}) when in_review > 0, do: :review
  defp project_state(_project, %{open: open}) when open > 0, do: :active
  defp project_state(_project, %{active_goals: active_goals}) when active_goals > 0, do: :planned
  defp project_state(_project, _health), do: :idle

  defp project_command_heading(:blocked), do: "Clear blocked work before adding more scope"
  defp project_command_heading(:review), do: "Review waiting work so agents can continue"
  defp project_command_heading(:active), do: "Project work is moving through execution"
  defp project_command_heading(:planned), do: "Goals exist; turn them into tasks"
  defp project_command_heading(:archived), do: "Project is archived"
  defp project_command_heading(:idle), do: "Project is ready for a sharper operating loop"

  # Owner-facing copy should read like a sentence, not a form field:
  # "1 issue is waiting", not "1 issue(s) are waiting".
  defp plural(1, word), do: word
  defp plural(_n, word), do: word <> "s"

  defp verb(1, singular, _plural), do: singular
  defp verb(_n, _singular, plural), do: plural

  defp project_command_detail(project, :archived, _health, _goal_progress, _project_workspaces) do
    "#{project.name} is archived. Re-activate it before assigning new agent work."
  end

  defp project_command_detail(_project, :blocked, health, _goal_progress, _project_workspaces) do
    "#{health.blocked} blocked #{plural(health.blocked, "task")} #{verb(health.blocked, "is", "are")} stopping flow. Open the queue, resolve blockers, or hand the decision to a lead."
  end

  defp project_command_detail(_project, :review, health, _goal_progress, _project_workspaces) do
    "#{health.in_review} #{plural(health.in_review, "task")} #{verb(health.in_review, "is", "are")} waiting for review. Approve, request changes, or reassign review ownership."
  end

  defp project_command_detail(_project, :active, health, goal_progress, project_workspaces) do
    "#{health.open} open #{plural(health.open, "task")}, #{length(goal_progress)} root #{plural(length(goal_progress), "goal")}, and #{length(project_workspaces)} #{plural(length(project_workspaces), "work folder")} connected."
  end

  defp project_command_detail(_project, :planned, _health, goal_progress, _project_workspaces) do
    "#{length(goal_progress)} root #{plural(length(goal_progress), "goal")} #{verb(length(goal_progress), "is", "are")} active, but this project needs tasks to move."
  end

  defp project_command_detail(_project, :idle, _health, _goal_progress, _project_workspaces) do
    "Connect a goal, work folder, repo, and first task so agents have enough context to work on their own."
  end

  defp project_command_action_label(:blocked), do: "Open project tasks"
  defp project_command_action_label(:review), do: "Open reviews"
  defp project_command_action_label(:active), do: "Open project tasks"
  defp project_command_action_label(:planned), do: "Create task"
  defp project_command_action_label(:archived), do: "Edit settings"
  defp project_command_action_label(:idle), do: "Create task"

  defp project_command_action_path(_project, :review), do: "/reviews"

  defp project_command_action_path(project, state) when state in [:planned, :idle],
    do: "/issues/new?project_id=#{project.id}"

  defp project_command_action_path(project, :archived), do: "/projects/#{project.id}/edit"
  defp project_command_action_path(project, _state), do: "/issues?project_id=#{project.id}"

  defp workspace_location(%{cwd: cwd}) when is_binary(cwd) and cwd != "", do: cwd

  defp workspace_location(%{repo_url: repo_url}) when is_binary(repo_url) and repo_url != "",
    do: repo_url

  defp workspace_location(_workspace), do: "No path or repository configured"

  defp goal_type_label(type) do
    type
    |> to_string()
    |> String.capitalize()
  end
end
