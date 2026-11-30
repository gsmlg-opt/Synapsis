defmodule SynapsisWeb.SkillLive.AssignmentsTest do
  use SynapsisWeb.ConnCase

  alias Synapsis.{AgentConfigs, Skills}
  alias Synapsis.Backplane.Connection

  test "remote skill contents open read-only from their source row", %{conn: conn} do
    {:ok, source} =
      Connection.create(%{
        name: "standalone-catalog",
        endpoint: "https://backplane.example.test",
        sync_on_start: false
      })

    on_exit(fn -> Connection.delete(source) end)

    {:ok, skill} =
      Skills.create(%{
        name: "remote-review",
        system_prompt_fragment:
          "---\nname: remote-review\ndisable-model-invocation: true\n---\n# Review\n",
        config_overrides: %{"source" => "backplane", "backplane_source_id" => source.id}
      })

    on_exit(fn -> Skills.delete(skill) end)

    {:ok, index, _} = live(conn, ~p"/settings/skills")
    render_async(index)
    assert grid_has_element?(index, "skills-table", "[data-label='Source']", source.name)
    {:ok, view, _} = live(conn, ~p"/settings/skills/#{skill.id}")
    render_async(view)

    assert has_element?(view, "#skill-frontmatter", "disable-model-invocation: true")
    assert has_element?(view, "#skill-markdown h1", "Review")
    refute has_element?(view, "[data-form-id='edit-skill-form']")
    refute has_element?(view, "#skill-assignments-form")
  end

  test "the Settings toggle applies to every agent without assignments", %{conn: conn} do
    {:ok, skill} = Skills.create(%{name: "shared-review"})
    {:ok, first} = AgentConfigs.create(%{name: "shared-review-first"})
    {:ok, second} = AgentConfigs.create(%{name: "shared-review-second"})

    on_exit(fn ->
      Enum.each([first, second], &Synapsis.Config.Store.delete(:agent, &1.id))
      Skills.delete(skill)
    end)

    {:ok, view, _} = live(conn, ~p"/settings/skills")
    render_async(view)
    button = "button[phx-click='set_skill_enabled'][phx-value-id='#{skill.id}']"

    for agent <- [first, second] do
      assert Enum.any?(Skills.list_skills_for_agent(agent), &(&1.id == skill.id))
    end

    grid_click(view, "skills-table", button)
    render_async(view)
    assert %{enabled: false} = Skills.get(skill.id)
    assert grid_has_element?(view, "skills-table", "#{button}[aria-label='Enable shared-review']")

    for agent <- [first, second] do
      refute Enum.any?(Skills.list_skills_for_agent(agent), &(&1.id == skill.id))
    end

    grid_click(view, "skills-table", button)
    assert %{enabled: true} = Skills.get(skill.id)

    for agent <- [first, second] do
      assert Enum.any?(Skills.list_skills_for_agent(agent), &(&1.id == skill.id))
    end
  end
end
