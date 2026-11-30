defmodule SynapsisWeb.AgentLive.AgentsDeferredToolsFunctionalTest do
  use SynapsisWeb.ConnCase
  @moduletag :functional

  import SynapsisWeb.ReactFormHelpers

  alias Synapsis.{AgentConfigs, Toolsets}
  alias Synapsis.Config.Store

  test "saving Toolsets preserves the existing MCP and deferred tool policy on disk", %{
    conn: conn
  } do
    assert String.contains?(Store.config_dir(), "config_store_test")
    assert System.get_env("MIX_TEST_PARTITION") not in [nil, ""]

    source = Ecto.UUID.generate()
    raw_name = "private::read"
    tool_name = "mcp::#{source}::#{raw_name}"

    {:ok, first} =
      Toolsets.create(%{
        name: "existing-tools",
        tool_names: [tool_name],
        tool_contract_version: 1
      })

    {:ok, second} =
      Toolsets.create(%{
        name: "extra-tools",
        tool_names: ["synapsis::read"],
        tool_contract_version: 1
      })

    config = %{
      "mcp_selection" => %{
        "default" => "selected",
        "sources" => %{source => %{"mode" => "selected", "tools" => [raw_name]}}
      },
      "deferred_tool_names" => [tool_name, "unavailable-tool"],
      "unrelated" => %{"keep" => true}
    }

    {:ok, agent} =
      AgentConfigs.create(%{
        name: "saved-tool-policy",
        tool_contract_version: 1,
        toolset_ids: [first.id],
        toolset_id: first.id,
        config: config
      })

    path = ~p"/agent/agents/#{agent.id}/config/tools"
    {:ok, view, html} = live(conn, path)

    assert has_element?(view, "[data-toolset-id='#{first.id}']", first.name)
    refute html =~ raw_name
    refute has_element?(view, "[name^='mcp_selection']")
    refute has_element?(view, "#agent-deferred-tools")

    react_form_submit(view, "agent-config-form", %{
      "agent" => %{
        "toolset_ids" => [first.id, second.id],
        "permission_mode" => "restrict",
        "deferred_tool_names" => []
      },
      "mcp_selection" => %{"default" => "all"}
    })

    assert :ok = Store.reload(:agent)

    assert %{toolset_ids: ids, config: ^config, permission_mode: "restrict"} =
             AgentConfigs.get(agent.id)

    assert ids == [first.id, second.id]

    {:ok, reopened, _} = live(conn, path)
    assert has_element?(reopened, "#agent-permission-mode-restrict[aria-pressed='true']")
    assert has_element?(reopened, "[data-toolset-id='#{second.id}'] input[checked]")
  end
end
