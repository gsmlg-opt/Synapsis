defmodule SynapsisWeb.AgentLive.BrowserSettingsFunctionalTest do
  use SynapsisWeb.ConnCase
  @moduletag :functional

  import SynapsisWeb.ReactFormHelpers

  alias Synapsis.AgentConfigs

  test "the new Agent wizard links to host tools and creates no browser profile", %{conn: conn} do
    name = unique_name()
    on_exit(fn -> if agent = AgentConfigs.get_by_name(name), do: AgentConfigs.delete(agent) end)
    {:ok, view, _} = live(conn, ~p"/agent/agents/new/type/standard")
    render_click(view, "switch_config_tab", %{"tab" => "tools"})
    assert has_element?(view, "a[href='/settings/tools/built-in']")
    refute has_element?(view, "#agent-browser-settings")
    refute has_element?(view, "#agent-web-allowed-hosts")

    react_form_submit(view, "agent-config-form", %{"agent" => %{"name" => name}})
    assert_redirect(view, ~p"/agent/agents")
    assert :error = Map.fetch(AgentConfigs.get_by_name(name).config, "browser")
  end

  test "saving Agent assignments does not rewrite legacy browser configuration", %{conn: conn} do
    legacy = %{"default_profile" => "previous", "future_option" => %{"keep" => true}}

    {:ok, agent} =
      AgentConfigs.create(%{
        name: unique_name(),
        tool_contract_version: 1,
        tools: [],
        config: %{"browser" => legacy, "other" => [1, 2]}
      })

    on_exit(fn -> AgentConfigs.delete(agent) end)
    {:ok, view, _} = live(conn, ~p"/agent/agents/#{agent.id}/config/tools")
    refute has_element?(view, "input[name^='browser_settings']")
    assert has_element?(view, "a[href='/settings/tools/built-in']")
    react_form_submit(view, "agent-config-form", %{})

    saved = AgentConfigs.get(agent.id)
    assert saved.config["browser"] == legacy
    assert saved.config["other"] == [1, 2]
    assert saved.tools == []
  end

  defp unique_name, do: "browser-settings-#{System.unique_integer([:positive, :monotonic])}"
end
