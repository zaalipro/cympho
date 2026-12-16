defmodule CymphoWeb.AgentLive.PendingKeyTest do
  use Cympho.DataCase, async: false

  alias Cympho.Companies
  alias Cympho.Secrets
  alias Cympho.Secrets.EncryptedStorage
  alias CymphoWeb.AgentLive.PendingKey

  @value "sk-test-round2-VALUE"
  @value_target ["agent", "new_api_key", "value"]
  @chip_target ["agent", "h", "api_key_secret"]
  @defaults ["LLMOTIONS_API_KEY", "OPENAI_API_KEY"]

  setup do
    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{name: "Pending key #{unique}", slug: "pending-key-#{unique}"})

    owner = user("pk-owner-#{unique}")
    member = user("pk-member-#{unique}")

    {:ok, _} =
      Companies.create_membership(%{company_id: company.id, user_id: owner.id, role: "owner"})

    {:ok, _} =
      Companies.create_membership(%{company_id: company.id, user_id: member.id, role: "member"})

    %{company: company, owner: owner, member: member}
  end

  describe "take/5" do
    test "+new gets the first expected name, then _2 and _3 when taken", %{company: company} do
      params = %{"name" => "x", "h" => %{"model" => "m", "api_key_secret" => "+new"}}

      assert {%{"name" => "x", "h" => %{"model" => "m", "api_key_secret" => "LLMOTIONS_API_KEY"}},
              %{name: "LLMOTIONS_API_KEY", sealed: nil, error: nil}} =
               PendingKey.take(
                 params,
                 ["agent", "h", "api_key_secret"],
                 nil,
                 company.id,
                 @defaults
               )

      secret!(company, "LLMOTIONS_API_KEY")
      assert {_, %{name: "LLMOTIONS_API_KEY_2"}} = take(params, company)

      secret!(company, "LLMOTIONS_API_KEY_2")
      assert {_, %{name: "LLMOTIONS_API_KEY_3", error: nil}} = take(params, company)
    end

    test "a secret of any scope takes a name (A1)", %{company: company} do
      scoped_secret!(company, "instance", "LLMOTIONS_API_KEY")
      assert {_, %{name: "LLMOTIONS_API_KEY_2"}} = take(new_choice(), company)

      scoped_secret!(company, "agent", "LLMOTIONS_API_KEY_2")
      assert {_, %{name: "LLMOTIONS_API_KEY_3"}} = take(new_choice(), company)
    end

    test "typing seals the trimmed value and pops new_api_key", %{company: company} do
      params = new_choice(%{"name" => "", "value" => "  #{@value} \n"})

      {params, pending} = take(params, company, nil, @value_target)

      refute Map.has_key?(params, "new_api_key")
      assert params["h"]["api_key_secret"] == "LLMOTIONS_API_KEY"
      assert is_binary(pending.sealed)
      refute pending.sealed =~ @value
      assert EncryptedStorage.decrypt(pending.sealed) == {:ok, @value}
      refute inspect(pending) =~ @value
      refute inspect(params) =~ @value
    end

    test "a posted name is trimmed and upcased, and kept while its chip is checked",
         %{company: company} do
      {params, pending} = take(new_choice(%{"name" => " my_key_9 ", "value" => ""}), company)
      assert params["h"]["api_key_secret"] == "MY_KEY_9"
      assert pending.name == "MY_KEY_9"

      # The pending chip now posts the pending name; a blank name field keeps it.
      {_, pending} =
        take(choice("MY_KEY_9", %{"name" => "", "value" => @value}), company, pending)

      assert pending.name == "MY_KEY_9"
      assert pending.sealed

      {params, pending} =
        take(choice("MY_KEY_9", %{"name" => "renamed", "value" => ""}), company, pending)

      assert params["h"]["api_key_secret"] == "RENAMED"
      assert %{name: "RENAMED", sealed: sealed} = pending
      assert EncryptedStorage.decrypt(sealed) == {:ok, @value}
    end

    test "a blank post keeps the seal unless the key field is the target", %{company: company} do
      {_, pending} = take(new_choice(%{"value" => @value}), company, nil, @value_target)
      name = pending.name

      {_, kept} =
        take(choice(name, %{"name" => name, "value" => ""}), company, pending, [
          "agent",
          "h",
          "model"
        ])

      assert kept.sealed == pending.sealed

      {_, kept} = take(choice(name), company, pending, nil)
      assert kept.sealed == pending.sealed

      {_, cleared} =
        take(choice(name, %{"name" => name, "value" => "  "}), company, pending, @value_target)

      assert cleared.name == name
      assert cleared.sealed == nil
    end

    test "another choice drops the pending key", %{company: company} do
      {_, pending} = take(new_choice(%{"value" => @value}), company, nil, @value_target)

      for other <- ["", "OPENAI_API_KEY"] do
        assert {%{"h" => %{"api_key_secret" => ^other}} = params, nil} =
                 take(
                   choice(other, %{"name" => pending.name, "value" => @value}),
                   company,
                   pending
                 )

        refute Map.has_key?(params, "new_api_key")
      end

      assert {%{}, nil} = take(%{"harness" => "native"}, company, pending)
    end

    test "a taken name carries R12's message", %{company: company} do
      secret!(company, "TAKEN_KEY")

      assert {_, %{name: "TAKEN_KEY", error: error}} =
               take(new_choice(%{"name" => "taken_key"}), company)

      assert error == "TAKEN_KEY already exists. Pick it above, or choose another name."
    end

    test "a click on a saved key's chip drops the pending key, also one of that name",
         %{company: company} do
      secret!(company, "TAKEN_KEY")
      {_, pending} = take(new_choice(%{"name" => "taken_key", "value" => @value}), company)
      assert %{name: "TAKEN_KEY", error: "TAKEN_KEY already exists." <> _} = pending

      # Typing, or any other change, keeps it.
      name_target = ["agent", "new_api_key", "name"]
      assert {_, %{name: "TAKEN_KEY"}} = take(new_choice(), company, pending, name_target)

      assert {_, %{name: "TAKEN_KEY"}} =
               take(choice("TAKEN_KEY"), company, pending, ["agent", "h", "model"])

      assert {%{"h" => %{"api_key_secret" => "TAKEN_KEY"}} = params, nil} =
               take(
                 choice("TAKEN_KEY", %{"name" => "TAKEN_KEY", "value" => ""}),
                 company,
                 pending,
                 @chip_target
               )

      refute Map.has_key?(params, "new_api_key")
    end

    test "with no expected name the suggestion is API_KEY", %{company: company} do
      assert {_, %{name: "API_KEY"}} =
               PendingKey.take(new_choice(), nil, nil, company.id, [])
    end
  end

  test "view/1 and ready_name/1 never expose the seal" do
    assert PendingKey.view(nil) == nil
    assert PendingKey.ready_name(nil) == nil

    waiting = %{name: "K", sealed: nil, error: nil}
    assert PendingKey.view(waiting) == %{name: "K", ready?: false, error: nil}
    assert PendingKey.ready_name(waiting) == nil

    ready = %{name: "K", sealed: "sealed", error: "taken"}
    assert PendingKey.view(ready) == %{name: "K", ready?: true, error: "taken"}
    assert PendingKey.ready_name(ready) == "K"
  end

  describe "save/5" do
    test "nil runs the function alone", %{company: company, owner: owner} do
      assert PendingKey.save(nil, owner.id, company.id, "d", fn -> {:ok, :saved} end) ==
               {:ok, :saved}

      assert company_keys(company) == []
    end

    test "success creates one company secret with the trimmed value", %{
      company: company,
      owner: owner
    } do
      pending = ready!(company, "  #{@value}\n")

      assert {:ok, :saved} =
               PendingKey.save(
                 pending,
                 owner.id,
                 company.id,
                 "API key for Ada, added from Setup",
                 fn ->
                   send(self(), :ran)
                   {:ok, :saved}
                 end
               )

      assert_received :ran
      assert [secret] = Secrets.list_secrets(company.id, scope: "company")
      assert secret.key == "LLMOTIONS_API_KEY"
      assert secret.description == "API key for Ada, added from Setup"
      assert Secrets.get_secret_value(secret.id) == {:ok, @value}
    end

    test "a pending board approval commits the secret", %{company: company, owner: owner} do
      pending = ready!(company)

      assert {:error, :pending_board_approval, "approval-id"} =
               PendingKey.save(pending, owner.id, company.id, "d", fn ->
                 {:error, :pending_board_approval, "approval-id"}
               end)

      assert company_keys(company) == ["LLMOTIONS_API_KEY"]
    end

    test "a failing function rolls back the secret", %{company: company, owner: owner} do
      pending = ready!(company)

      assert {:error, :boom} =
               PendingKey.save(pending, owner.id, company.id, "d", fn -> {:error, :boom} end)

      assert company_keys(company) == []
    end

    test "a non-manager writes nothing", %{company: company, member: member} do
      pending = ready!(company)

      assert {:error,
              {:new_key, "Only company owners, admins, and board members can change secrets."}} =
               PendingKey.save(pending, member.id, company.id, "d", &ran/0)

      refute_received :ran
      assert company_keys(company) == []
    end

    test "a taken name is refused, also when taken after the change", %{
      company: company,
      owner: owner
    } do
      pending = ready!(company)
      secret!(company, "LLMOTIONS_API_KEY")
      message = "LLMOTIONS_API_KEY already exists. Pick it above, or choose another name."

      assert {:error, {:new_key, ^message}} =
               PendingKey.save(pending, owner.id, company.id, "d", &ran/0)

      assert {:error, {:new_key, ^message}} =
               PendingKey.save(%{pending | error: message}, owner.id, company.id, "d", &ran/0)

      refute_received :ran
      assert company_keys(company) == ["LLMOTIONS_API_KEY"]
    end

    test "a name taken by an instance or agent secret is refused (A1)", %{
      company: company,
      owner: owner
    } do
      pending = ready!(company)

      for scope <- ["instance", "agent"] do
        name = "TAKEN_#{String.upcase(scope)}"
        scoped_secret!(company, scope, name)
        message = "#{name} already exists. Pick it above, or choose another name."

        assert {:error, {:new_key, ^message}} =
                 PendingKey.save(%{pending | name: name}, owner.id, company.id, "d", &ran/0)
      end

      refute_received :ran
      assert company_keys(company) == []
    end

    test "R12 refusals: no key typed, a bad name", %{company: company, owner: owner} do
      {_, waiting} = take(new_choice(), company)

      assert {:error, {:new_key, "Paste the key, or pick a saved one."}} =
               PendingKey.save(waiting, owner.id, company.id, "d", &ran/0)

      pending = ready!(company)

      assert {:error, {:new_key, "Use letters, digits and _ — e.g. LLMOTIONS_API_KEY_2."}} =
               PendingKey.save(%{pending | name: "BAD NAME"}, owner.id, company.id, "d", &ran/0)

      refute_received :ran
      assert company_keys(company) == []
    end

    test "a seal that does not open saves nothing", %{company: company, owner: owner} do
      pending = %{ready!(company) | sealed: "not-a-seal-at-all-not-a-seal-at-all"}

      assert {:error, {:new_key, "Could not save the key. Nothing was changed."}} =
               PendingKey.save(pending, owner.id, company.id, "d", &ran/0)

      refute_received :ran
      assert company_keys(company) == []
    end
  end

  defp take(params, company, pending \\ nil, target \\ nil),
    do: PendingKey.take(params, target, pending, company.id, @defaults)

  defp new_choice(key_params \\ nil), do: choice("+new", key_params)

  defp choice(value, key_params \\ nil) do
    params = %{"h" => %{"model" => "m", "api_key_secret" => value}}
    if key_params, do: Map.put(params, "new_api_key", key_params), else: params
  end

  defp ready!(company, value \\ @value) do
    {_, pending} = take(new_choice(%{"value" => value}), company, nil, @value_target)
    assert pending.sealed
    pending
  end

  defp ran do
    send(self(), :ran)
    {:ok, :saved}
  end

  defp secret!(company, key) do
    {:ok, _} =
      Secrets.create_secret(%{company_id: company.id, scope: "company", key: key, value: "v"})
  end

  defp scoped_secret!(company, "instance", key) do
    {:ok, _} =
      Secrets.create_secret(%{company_id: company.id, scope: "instance", key: key, value: "v"})
  end

  defp scoped_secret!(company, "agent", key) do
    {:ok, agent} =
      Cympho.Agents.create_agent(%{
        company_id: company.id,
        name: "Agent #{System.unique_integer([:positive])}",
        role: :engineer,
        status: :idle,
        adapter: :process,
        config: %{"command" => "echo"}
      })

    {:ok, _} =
      Secrets.create_secret(%{
        company_id: company.id,
        scope: "agent",
        scope_id: agent.id,
        key: key,
        value: "v"
      })
  end

  defp company_keys(company),
    do: company.id |> Secrets.list_secrets(scope: "company") |> Enum.map(& &1.key)

  defp user(prefix) do
    {:ok, user} =
      Cympho.Users.create_user(%{
        name: prefix,
        email: "#{prefix}@example.com",
        password: "password1234"
      })

    user
  end
end
