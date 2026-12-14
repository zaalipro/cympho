defmodule Cympho.Native.NotebooksTest do
  use Cympho.DataCase, async: true

  alias Cympho.{Agents, Companies}
  alias Cympho.Native.{AgentNotebook, Notebooks}

  setup do
    {c, a} = company_and_agent("one")
    {:ok, other} = create_agent(c, "other")
    {c2, a2} = company_and_agent("two")
    %{c: c.id, a: a.id, other: other.id, c2: c2.id, a2: a2.id}
  end

  test "agent notebook: read, save, replace and clear", %{c: c, a: a} do
    assert Notebooks.get_notes(c, a, "agent") == ""

    assert {:ok, _} = Notebooks.put_notes(c, a, "agent", "n1", [])
    assert Notebooks.get_notes(c, a, "agent") == "n1"

    assert {:ok, _} = Notebooks.put_notes(c, a, "agent", "n2", [])
    assert Notebooks.get_notes(c, a, "agent") == "n2"
    assert length(notebooks(c)) == 1

    assert {:ok, _} = Notebooks.put_notes(c, a, "agent", "", [])
    assert Notebooks.get_notes(c, a, "agent") == ""
  end

  test "company notebook is shared by the company's agents", ctx do
    assert {:ok, _} = Notebooks.put_notes(ctx.c, ctx.a, "company", "co", [])
    assert Notebooks.get_notes(ctx.c, ctx.other, "company") == "co"
    assert Notebooks.get_notes(ctx.c2, ctx.a2, "company") == ""
  end

  test "refusals", %{c: c, a: a, c2: c2} do
    assert Notebooks.put_notes(c, a, "agent", String.duplicate("x", 100_001), []) ==
             {:error, "Notebook is limited to 100,000 characters; shorten the notes."}

    assert Notebooks.put_notes(c, a, "agent", 5, []) == {:error, "notes must be a string."}

    assert Notebooks.put_notes(c2, a, "agent", "x", []) ==
             {:error, "Notebook could not be saved."}

    assert notebooks(c2) == []
  end

  test "secrets are redacted before saving", %{c: c, a: a} do
    assert {:ok, _} =
             Notebooks.put_notes(c, a, "agent", "key SENTINEL-SECRET-1", ["SENTINEL-SECRET-1"])

    [%AgentNotebook{body: body}] = notebooks(c)
    refute body =~ "SENTINEL-SECRET-1"
  end

  test "an off notebook reads empty", %{c: c, a: a} do
    assert {:ok, _} = Notebooks.put_notes(c, a, "agent", "n1", [])
    assert Notebooks.get_notes(c, a, "off") == ""
  end

  test "one company notebook per company and a new row's body is empty", ctx do
    assert {:ok, _} = Notebooks.put_notes(ctx.c, ctx.a, "company", "co", [])

    assert {:error, changeset} =
             Repo.insert(AgentNotebook.changeset(%AgentNotebook{}, %{company_id: ctx.c}))

    assert Enum.any?(changeset.errors, fn {_field, {_msg, opts}} ->
             opts[:constraint_name] == "agent_notebooks_one_per_company_index"
           end)

    assert {:ok, notebook} =
             Repo.insert(AgentNotebook.changeset(%AgentNotebook{}, %{company_id: ctx.c2}))

    assert Repo.reload!(notebook).body == ""
  end

  defp notebooks(company_id) do
    Repo.all(from n in AgentNotebook, where: n.company_id == ^company_id)
  end

  defp company_and_agent(suffix) do
    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{
        name: "Native Notebooks #{suffix} #{unique}",
        slug: "native-notebooks-#{suffix}-#{unique}"
      })

    {:ok, agent} = create_agent(company, suffix)
    {company, agent}
  end

  defp create_agent(company, suffix) do
    Agents.create_agent(%{
      company_id: company.id,
      name: "Notebook Agent #{suffix} #{System.unique_integer([:positive])}",
      role: :engineer,
      status: :idle,
      adapter: :openai_chat,
      config: %{"provider" => "openai", "model" => "gpt-5.4-mini"}
    })
  end
end
