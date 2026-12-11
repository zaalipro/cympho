defmodule Cympho.Users do
  @moduledoc """
  The Users context for managing users and their notification preferences.
  """
  import Ecto.Query, warn: false
  alias Cympho.Repo
  alias Cympho.Users.User

  @doc """
  Returns the list of users.
  """
  def list_users do
    Repo.all(User)
  end

  @doc """
  Gets a user by id.
  """
  def get_user!(id), do: Repo.get!(User, id)

  @doc """
  Gets a user by id, returns {:ok, user} or {:error, :not_found}.
  """
  def get_user(id) do
    case Ecto.UUID.cast(id) do
      :error ->
        {:error, :not_found}

      {:ok, _uuid} ->
        case Repo.get(User, id) do
          nil -> {:error, :not_found}
          user -> {:ok, user}
        end
    end
  end

  @doc """
  Gets a user by email.
  """
  def get_user_by_email(email) when is_binary(email) do
    case Repo.get_by(User, email: User.normalize_email(email)) do
      nil -> {:error, :not_found}
      user -> {:ok, user}
    end
  end

  @doc """
  Gets a user by telegram_chat_id.
  """
  def get_user_by_telegram_chat_id(telegram_chat_id) when is_binary(telegram_chat_id) do
    case Repo.get_by(User, telegram_chat_id: telegram_chat_id) do
      nil -> {:error, :not_found}
      user -> {:ok, user}
    end
  end

  @doc """
  Returns a `%{id => name}` map for the given user ids.

  Invalid and unknown ids are omitted. Used by issue threads so user
  comments render a name instead of a raw UUID.
  """
  def names_by_ids(ids) when is_list(ids) do
    ids =
      ids
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.filter(fn id -> match?({:ok, _}, Ecto.UUID.cast(id)) end)

    case ids do
      [] ->
        %{}

      ids ->
        from(u in User, where: u.id in ^ids, select: {u.id, u.name})
        |> Repo.all()
        |> Map.new()
    end
  end

  def names_by_ids(_ids), do: %{}

  @doc """
  Creates a user.
  """
  def create_user(attrs \\ %{}) do
    %User{}
    |> User.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Updates a user.
  """
  def update_user(%User{} = user, attrs) do
    user
    |> User.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Updates notification preferences for a user.
  Only allows updating notification-related fields.
  """
  def update_notification_prefs(%User{} = user, attrs) do
    user
    |> User.notification_prefs_changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Updates the user's UI theme (validated against `Cympho.Themes`).
  """
  def update_theme(%User{} = user, theme) do
    user
    |> User.theme_changeset(%{theme: theme})
    |> Repo.update()
  end

  @doc """
  Invalidates every browser session and user JWT issued before this call.

  The increment is atomic, so concurrent revocations cannot lose an update.
  """
  def revoke_sessions(%User{id: user_id}) do
    case Repo.update_all(
           from(u in User, where: u.id == ^user_id),
           inc: [session_version: 1]
         ) do
      {1, _} -> get_user(user_id)
      {0, _} -> {:error, :not_found}
    end
  end

  # Credentials issued before session_version existed have no value. Treat
  # them as version zero so an upgrade preserves them until the user's first
  # explicit revocation.
  def session_version_valid?(nil, %User{session_version: version}), do: version in [nil, 0]

  def session_version_valid?(version, %User{session_version: current}),
    do: version == (current || 0)

  @doc """
  Deletes a user.
  """
  def delete_user(%User{} = user) do
    case Repo.delete(user) do
      {:ok, _user} -> :ok
      {:error, changeset} -> {:error, changeset}
    end
  end

  @doc """
  Returns a changeset for creating or updating a user.
  """
  def change_user(%User{} = user, attrs \\ %{}) do
    User.changeset(user, attrs)
  end

  alias Cympho.Notifications.NotificationPreference
  alias Cympho.Notifications.Dispatcher

  def list_notification_prefs(user_id) do
    Repo.all(
      from p in NotificationPreference,
        where: p.user_id == ^user_id
    )
  end

  def get_notification_pref!(id) do
    Repo.get!(NotificationPreference, id)
  end

  def upsert_notification_pref(user_id, channel_type, attrs \\ %{}) do
    existing =
      Repo.one(
        from p in NotificationPreference,
          where: p.user_id == ^user_id and p.channel_type == ^channel_type
      )

    result =
      case existing do
        nil ->
          %NotificationPreference{user_id: user_id, channel_type: channel_type}
          |> NotificationPreference.changeset(attrs)
          |> Repo.insert()

        pref ->
          pref
          |> NotificationPreference.changeset(attrs)
          |> Repo.update()
      end

    # Invalidate ETS cache so Dispatcher picks up the change
    Dispatcher.invalidate_cache(user_id)

    result
  end

  def ensure_default_prefs(user_id) do
    for channel_type <- ["email", "telegram", "webhook"] do
      existing =
        Repo.one(
          from p in NotificationPreference,
            where: p.user_id == ^user_id and p.channel_type == ^channel_type
        )

      if is_nil(existing) do
        %NotificationPreference{
          user_id: user_id,
          channel_type: channel_type,
          enabled: channel_type == "email",
          config: default_event_config()
        }
        |> NotificationPreference.changeset(%{})
        |> Repo.insert()
        |> case do
          {:ok, _pref} -> :ok
          {:error, _changeset} -> :ok
        end
      end
    end

    # Invalidate ETS cache so Dispatcher picks up newly created defaults
    Dispatcher.invalidate_cache(user_id)

    list_notification_prefs(user_id)
  end

  # The six alert events of Settings' "Tell me when…". The approval event and
  # the hands-off run event (`goal_run_ended`: a run ends or nears a limit) are
  # on by default; the four B6 events are opt-in, so existing users get no
  # surprise email (`Notifications.Dispatcher.event_allowed?/2`).
  def default_event_config do
    %{
      "human_approval_required" => true,
      "agent_question" => false,
      "review_ready" => false,
      "work_stopped" => false,
      "spend_threshold" => false,
      "goal_run_ended" => true
    }
  end

  def update_pref_events(pref_id, events) do
    pref = Repo.get!(NotificationPreference, pref_id)
    new_config = Map.merge(pref.config, %{"events" => events})

    result =
      pref
      |> NotificationPreference.changeset(%{config: new_config})
      |> Repo.update()

    Dispatcher.invalidate_cache(pref.user_id)

    result
  end
end
