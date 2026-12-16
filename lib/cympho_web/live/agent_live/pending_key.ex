defmodule CymphoWeb.AgentLive.PendingKey do
  @moduledoc """
  The server side of the inline "+ New key" on Setup and Hire (spec 03,
  R9-R13). The key typed into `agent[new_api_key][value]` is kept only
  sealed (`EncryptedStorage.encrypt/1`), so a LiveView crash dump of the
  assigns never holds it, and is opened once, on Save, straight into a new
  company secret. Only the params going in carry plaintext; nothing that
  comes back out, and no message here, carries the value.

  `pending` is `nil` or `%{name: String.t(), sealed: binary() | nil,
  error: String.t() | nil}`; components get `view/1`, never the seal.
  """

  alias Cympho.CompanyRBAC
  alias Cympho.Repo
  alias Cympho.Secrets
  alias Cympho.Secrets.EncryptedStorage

  @new_choice "+new"
  @value_target ["agent", "new_api_key", "value"]
  @chip_target ["agent", "h", "api_key_secret"]
  @env_name ~r/^[A-Za-z_][A-Za-z0-9_]*$/
  # Suggested when the harness expects no name (Native before a provider is picked).
  @fallback_name "API_KEY"

  @bad_name "Use letters, digits and _ — e.g. LLMOTIONS_API_KEY_2."
  @no_key "Paste the key, or pick a saved one."
  @not_manager "Only company owners, admins, and board members can change secrets."
  @save_failed "Could not save the key. Nothing was changed."

  @type t :: nil | %{name: String.t(), sealed: binary() | nil, error: String.t() | nil}

  @doc """
  Takes the `new_api_key` params out of one form change. A key is pending
  while the API key chip is `"+new"` or the pending name; its name (posted,
  else kept, else suggested) is written into `h.api_key_secret`. A typed key
  is sealed; a blank one clears the seal only when the key field itself
  changed (`target`), so other changes, which post it blank, keep it. A click
  on a saved key's chip picks that key and drops the pending one, also when
  the pending name is that (taken) name.
  """
  @spec take(map(), [String.t()] | nil, t(), binary() | nil, [String.t()]) :: {map(), t()}
  def take(agent_params, target, pending, company_id, default_names) do
    {key_params, agent_params} = Map.pop(agent_params, "new_api_key")
    taken = if pending?(agent_params["h"], pending), do: company_names(company_id)

    if taken && not saved_pick?(agent_params["h"], target, taken) do
      name = name(posted(key_params, "name"), pending, default_names, taken)
      value = posted(key_params, "value")

      sealed =
        cond do
          value != "" -> seal(value)
          target == @value_target -> nil
          pending -> pending.sealed
          true -> nil
        end

      error = if name in taken, do: taken_message(name)

      {put_in(agent_params, ["h", "api_key_secret"], name),
       %{name: name, sealed: sealed, error: error}}
    else
      {agent_params, nil}
    end
  end

  @doc "What the API key row draws: the name, whether a key is sealed, and the error."
  def view(nil), do: nil

  def view(%{name: name, sealed: sealed, error: error}),
    do: %{name: name, ready?: sealed != nil, error: error}

  @doc "The name readiness may count as present: set only once a key is sealed."
  def ready_name(%{name: name, sealed: sealed}) when is_binary(sealed), do: name
  def ready_name(_pending), do: nil

  @doc """
  Runs `fun` (the agent save), first creating the pending key as a company
  secret in the same transaction. Refusals (R12, not a manager) write
  nothing and return `{:error, {:new_key, message}}`. A 2-tuple
  `{:error, _}` from `fun` rolls the secret back; `{:ok, _}` and
  `{:error, :pending_board_approval, _}` commit it.
  """
  def save(nil, _user_id, _company_id, _description, fun), do: fun.()

  def save(pending, user_id, company_id, description, fun) do
    with :ok <- check(pending),
         :ok <- authorize(user_id, company_id) do
      create_and_save(pending, company_id, description, fun)
    end
  end

  defp create_and_save(%{name: name, sealed: sealed}, company_id, description, fun) do
    result =
      Repo.transaction(fn ->
        with :ok <- free(name, company_id),
             {:ok, value} <- EncryptedStorage.decrypt(sealed),
             {:ok, _secret} <-
               Secrets.create_secret(%{
                 company_id: company_id,
                 scope: "company",
                 key: name,
                 value: value,
                 description: description
               }) do
          case fun.() do
            {:error, _reason} = error -> Repo.rollback(error)
            saved -> saved
          end
        else
          {:error, {:new_key, _message}} = refusal -> Repo.rollback(refusal)
          _failed -> Repo.rollback(refuse(@save_failed))
        end
      end)

    case result do
      {:ok, saved} -> saved
      {:error, {:error, _reason} = error} -> error
      {:error, _rolled_back} -> refuse(@save_failed)
    end
  end

  defp pending?(%{"api_key_secret" => @new_choice}, _pending), do: true
  defp pending?(%{"api_key_secret" => name}, %{name: name}), do: true
  defp pending?(_h, _pending), do: false

  defp saved_pick?(h, target, taken), do: target == @chip_target and h["api_key_secret"] in taken

  defp posted(%{} = params, field) do
    case params[field] do
      value when is_binary(value) -> String.trim(value)
      _value -> ""
    end
  end

  defp posted(_params, _field), do: ""

  defp name("", %{name: name}, _default_names, _taken), do: name

  defp name("", nil, default_names, taken),
    do: suggest(List.first(default_names, @fallback_name), taken)

  defp name(posted, _pending, _default_names, _taken), do: String.upcase(posted)

  # R9: the first expected name if free, else that name plus _2, _3, ...
  defp suggest(base, taken) do
    [base]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{base}_#{&1}"))
    |> Enum.find(&(&1 not in taken))
  end

  defp seal(value) do
    {:ok, sealed} = EncryptedStorage.encrypt(value)
    sealed
  end

  defp check(%{name: name, sealed: sealed, error: error}) do
    cond do
      not Regex.match?(@env_name, name) -> refuse(@bad_name)
      error -> refuse(error)
      sealed == nil -> refuse(@no_key)
      true -> :ok
    end
  end

  defp authorize(user_id, company_id) do
    if CompanyRBAC.manager?(user_id, company_id), do: :ok, else: refuse(@not_manager)
  end

  defp free(name, company_id) do
    if name in company_names(company_id), do: refuse(taken_message(name)), else: :ok
  end

  # A1: any active secret of any scope takes a name; runs that merge scopes
  # (`Secrets.resolve_env_for_agent/1`) would let it shadow the new one.
  defp company_names(company_id) when is_binary(company_id),
    do: company_id |> Secrets.list_secrets() |> Enum.map(& &1.key) |> Enum.uniq()

  defp company_names(_company_id), do: []

  defp taken_message(name), do: "#{name} already exists. Pick it above, or choose another name."

  defp refuse(message), do: {:error, {:new_key, message}}
end
