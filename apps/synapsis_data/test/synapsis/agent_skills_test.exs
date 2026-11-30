defmodule Synapsis.AgentSkillsTest do
  use Synapsis.DataCase

  alias Synapsis.Config.Store
  alias Synapsis.{AgentConfig, AgentConfigs, AgentSkills, Skill, Skills}

  setup do
    Enum.each([:skill, :backplane], &clear_config_store/1)
    on_exit(fn -> Enum.each([:skill, :backplane], &clear_config_store/1) end)
    :ok
  end

  describe "assign_skills/2" do
    test "stores the exact skills assigned to an agent" do
      {:ok, agent} = AgentConfigs.create(%{name: "writer"})
      {:ok, first} = Skills.create(%{name: "brief", scope: "global"})
      {:ok, second} = Skills.create(%{name: "review", scope: "global"})

      assert {:ok, %AgentConfig{}} = AgentSkills.assign_skills(agent, [first.id, second.id])
      assert AgentSkills.list_skill_ids(agent.id) == [first.id, second.id]

      assert {:ok, %AgentConfig{}} = AgentSkills.assign_skills(agent, [second.id])
      assert AgentSkills.list_skill_ids(agent.id) == [second.id]
    end

    test "stores the exact agents assigned to a skill" do
      {:ok, first_agent} = AgentConfigs.create(%{name: "first-agent"})
      {:ok, second_agent} = AgentConfigs.create(%{name: "second-agent"})
      {:ok, skill} = Skills.create(%{name: "planning", scope: "global"})

      assert :ok = AgentSkills.assign_agents(skill, [first_agent.id, second_agent.id])

      assert Enum.sort(AgentSkills.list_agent_ids(skill.id)) ==
               Enum.sort([first_agent.id, second_agent.id])

      assert :ok = AgentSkills.assign_agents(skill, [second_agent.id])
      assert AgentSkills.list_agent_ids(skill.id) == [second_agent.id]
    end
  end

  describe "skills context" do
    test "all agents share available skills regardless of legacy assignments" do
      suffix = System.unique_integer([:positive])
      {:ok, agent} = AgentConfigs.create(%{name: "availability-agent-#{suffix}"})

      assert {:ok, _connection} =
               Store.put(:backplane, %{
                 "id" => "source-1",
                 "name" => "source-1",
                 "enabled" => true
               })

      {:ok, local} =
        Skills.create(%{
          name: "local-skill-#{suffix}",
          scope: "global",
          config_overrides: %{"backplane_available" => false}
        })

      {:ok, local_disabled} =
        Skills.create(%{
          name: "disabled-skill-#{suffix}",
          scope: "global",
          enabled: false
        })

      {:ok, managed} =
        Skills.create(%{
          name: "managed-skill-#{suffix}",
          scope: "global",
          config_overrides: %{
            "managed_by" => "backplane",
            "backplane_source_id" => "source-1",
            "backplane_available" => true
          }
        })

      {:ok, unavailable} =
        Skills.create(%{
          name: "unavailable-skill-#{suffix}",
          scope: "global",
          config_overrides: %{
            "managed_by" => "backplane",
            "backplane_source_id" => "source-1",
            "backplane_available" => false
          }
        })

      {:ok, second} = AgentConfigs.create(%{name: "another-agent-#{suffix}"})
      assigned = [local_disabled.id, unavailable.id]
      assert {:ok, assigned_agent} = AgentSkills.assign_skills(agent, assigned)

      assert Enum.map(AgentSkills.list_skills_for_agent(assigned_agent), & &1.id) ==
               [local.id, managed.id]

      assert Skills.list_skills_for_agent(second) == [local, managed]
      assert AgentSkills.list_skill_ids(second.id) == []
      assert AgentSkills.list_skill_ids(assigned_agent.id) == assigned
      assert Enum.all?(assigned, &Skills.get(&1))
    end

    test "managed skills require a present, enabled, well-formed source connection" do
      suffix = System.unique_integer([:positive])
      source_id = Ecto.UUID.generate()
      {:ok, agent} = AgentConfigs.create(%{name: "source-guard-agent-#{suffix}"})
      assert {:ok, _} = Store.put(:backplane, %{"id" => source_id, "enabled" => true})

      {:ok, skill} =
        Skills.create(%{
          name: "source-guard-skill-#{suffix}",
          scope: "global",
          config_overrides: %{
            "managed_by" => "backplane",
            "backplane_source_id" => source_id,
            "backplane_available" => true
          }
        })

      assert {:ok, assigned_agent} = AgentSkills.assign_skills(agent, [skill.id])
      assert :ok = Store.delete(:backplane, source_id)
      assert Skills.list_skills_for_agent(assigned_agent) == []

      assert {:ok, _connection} =
               Store.put(:backplane, %{"id" => source_id, "enabled" => false})

      assert Skills.list_skills_for_agent(assigned_agent) == []

      assert {:ok, _connection} =
               Store.put(:backplane, %{"id" => source_id, "enabled" => "true"})

      assert Skills.list_skills_for_agent(assigned_agent) == []

      assert {:ok, _connection} =
               Store.put(:backplane, %{"id" => source_id, "enabled" => true})

      assert Enum.map(Skills.list_skills_for_agent(assigned_agent), & &1.id) == [skill.id]

      assert {:ok, _connection} =
               Store.put(:backplane, %{
                 "id" => source_id,
                 "enabled" => true,
                 "metadata_json" =>
                   Formata.JSON.encode!(%{"runtime_blocked_surfaces" => ["skills"]})
               })

      assert Skills.list_skills_for_agent(assigned_agent) == []

      assert {:ok, _connection} =
               Store.put(:backplane, %{
                 "id" => source_id,
                 "enabled" => true,
                 "metadata_json" =>
                   Formata.JSON.encode!(%{"runtime_blocked_surfaces" => ["tools"]})
               })

      assert Enum.map(Skills.list_skills_for_agent(assigned_agent), & &1.id) == [skill.id]

      assert {:ok, _connection} =
               Store.put(:backplane, %{
                 "id" => source_id,
                 "enabled" => true,
                 "metadata_json" => "invalid"
               })

      assert Skills.list_skills_for_agent(assigned_agent) == []

      for {options, available?} <- [
            {%{"enabled_surfaces" => ["skills"]}, true},
            {%{"enabled_surfaces" => ["models", "tools"]}, false},
            {%{"enabled_surfaces" => []}, false},
            {%{"enabled_surfaces" => "skills"}, false}
          ] do
        assert {:ok, _connection} =
                 Store.put(:backplane, %{
                   "id" => source_id,
                   "enabled" => true,
                   "connection_options_json" => Formata.JSON.encode!(options)
                 })

        assert Skills.runtime_available?(skill) == available?
      end

      assert :ok = Store.delete(:backplane, source_id)
      assert Skills.list_skills_for_agent(assigned_agent) == []
    end

    test "managed skills fail closed when source metadata JSON is not an object" do
      suffix = System.unique_integer([:positive])
      source_id = Ecto.UUID.generate()
      {:ok, agent} = AgentConfigs.create(%{name: "metadata-shape-agent-#{suffix}"})
      assert {:ok, _} = Store.put(:backplane, %{"id" => source_id, "enabled" => true})

      {:ok, skill} =
        Skills.create(%{
          name: "metadata-shape-skill-#{suffix}",
          scope: "global",
          config_overrides: %{
            "managed_by" => "backplane",
            "backplane_source_id" => source_id,
            "backplane_available" => true
          }
        })

      assert {:ok, assigned_agent} = AgentSkills.assign_skills(agent, [skill.id])

      for metadata_json <- ["null", "[]"] do
        assert {:ok, _connection} =
                 Store.put(:backplane, %{
                   "id" => source_id,
                   "enabled" => true,
                   "metadata_json" => metadata_json
                 })

        assert Skills.list_skills_for_agent(assigned_agent) == []
      end
    end

    test "protects built-in skills from deletion" do
      {:ok, skill} =
        Skills.create(%{
          name: "builtin-skill",
          scope: "global",
          is_builtin: true
        })

      assert {:error, :protected} = Skills.delete(skill)
      assert %Skill{} = Skills.get(skill.id)
    end
  end
end
