defmodule CymphoWeb.IssueLive.Show.SwarmPanelTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Cympho.Issues.Issue
  alias CymphoWeb.IssueLive.Show.SwarmPanel

  test "renders a swarm parent that has no CTO-review child" do
    parent = %Issue{
      id: Ecto.UUID.generate(),
      identifier: "CYM-1",
      title: "Swarm parent",
      status: :in_progress,
      origin_type: nil,
      monitor_state: %{"swarm" => %{"enabled" => true, "agent_count" => 2}}
    }

    worker = %Issue{
      id: Ecto.UUID.generate(),
      parent_id: parent.id,
      identifier: "CYM-2",
      title: "Worker 1",
      status: :done,
      origin_type: "swarm_worker",
      monitor_state: %{"swarm" => %{"role" => "worker", "worker_index" => 1}}
    }

    html =
      render_component(&SwarmPanel.swarm_panel/1,
        issue: parent,
        child_tree: [%{issue: worker}]
      )

    assert html =~ ~s(id="issue-swarm-panel")
    assert html =~ "Back to CEO"
    assert html =~ "Waiting for the CTO review."
  end
end
