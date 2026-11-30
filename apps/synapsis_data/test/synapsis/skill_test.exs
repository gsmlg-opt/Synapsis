defmodule Synapsis.SkillTest do
  use Synapsis.DataCase

  alias Synapsis.{Config.Store, Skill, Skills}

  describe "changeset/2" do
    test "valid with required fields" do
      cs = %Skill{} |> Skill.changeset(%{name: "test-skill", scope: "global"})
      assert cs.valid?
    end

    test "invalid without name" do
      cs = %Skill{} |> Skill.changeset(%{scope: "global"})
      refute cs.valid?
      assert %{name: ["can't be blank"]} = errors_on(cs)
    end

    test "uses default scope when omitted" do
      cs = %Skill{} |> Skill.changeset(%{name: "test"})
      assert cs.valid?
      assert get_field(cs, :scope) == "global"
    end

    test "validates scope inclusion" do
      cs = %Skill{} |> Skill.changeset(%{name: "test", scope: "invalid"})
      refute cs.valid?
      assert %{scope: [_]} = errors_on(cs)
    end

    test "allows valid scopes" do
      for scope <- ~w(global) do
        cs = %Skill{} |> Skill.changeset(%{name: "test", scope: scope})
        assert cs.valid?, "Expected scope #{scope} to be valid"
      end
    end

    test "sets defaults" do
      cs = %Skill{} |> Skill.changeset(%{name: "test", scope: "global"})
      assert get_field(cs, :tool_allowlist) == []
      assert get_field(cs, :config_overrides) == %{}
      assert get_field(cs, :is_builtin) == false
    end
  end

  describe "Skills context persistence" do
    test "source imports publish one validated batch and keep existing local settings" do
      source_id = skill_source()
      config = %{"backplane_source_id" => source_id, "external_id" => "shared"}

      {:ok, skill} =
        Skills.create(%{
          name: "shared",
          enabled: false,
          tool_allowlist: ["read"],
          config_overrides: config
        })

      path = Store.file_path(:skill)
      original = File.read!(path)
      new = %{name: "new", config_overrides: %{config | "external_id" => "new"}}
      update = {skill.id, %{description: "from source"}}

      assert {:error, {:skill_import_failed, "new", %Ecto.Changeset{}}} =
               Skills.import_many(source_id, [update, {nil, %{new | name: ""}}])

      assert Skills.get(skill.id) == skill
      assert File.read!(path) == original

      assert {:ok, imported} = Skills.import_many(source_id, [update, {nil, new}])
      added = Enum.find(imported, &(&1.name == "new"))
      assert added.id != skill.id
      assert Skills.get(skill.id) == %{skill | description: "from source"}
      assert Skills.get(added.id) == added

      # A refresh of identical metadata must leave the published file in place.
      inode = File.stat!(path).inode
      assert {:ok, _} = Skills.import_many(source_id, [update, {added.id, new}])
      assert File.stat!(path).inode == inode

      assert :ok = Store.reload(:skill)
      assert Skills.get(skill.id) == %{skill | description: "from source"}
      assert Skills.get(added.id) == added
    end

    test "a failed batch write leaves every persisted skill and live entry intact" do
      source_id = skill_source()
      config = %{"backplane_source_id" => source_id}
      {:ok, skill} = Skills.create(%{name: "before", config_overrides: config})
      path = Store.file_path(:skill)
      original = File.read!(path)
      mode = File.stat!(path).mode
      File.chmod!(path, 0o400)

      try do
        assert {:error, {:persist_failed, _}} =
                 Skills.import_many(source_id, [
                   {skill.id, %{name: "after"}},
                   {nil, %{name: "unexpected", config_overrides: config}}
                 ])

        assert Skills.get(skill.id) == skill
        refute Enum.any?(Skills.list(), &(&1.name == "unexpected"))
        assert File.read!(path) == original
      after
        File.chmod!(path, mode)
      end
    end

    test "a missing skill rejects the entire status update" do
      {:ok, skill} = Skills.create(%{name: "bulk-status"})

      assert {:error, :not_found} =
               Skills.set_many_enabled([skill.id, Ecto.UUID.generate()], false)

      assert Skills.get(skill.id).enabled
    end

    test "creates and retrieves skill" do
      {:ok, skill} =
        Skills.create(%{
          name: "persist-skill",
          scope: "global",
          description: "A test skill"
        })

      found = Skills.get(skill.id)
      assert found.name == "persist-skill"
      assert found.description == "A test skill"
    end
  end

  defp skill_source do
    id = Ecto.UUID.generate()
    {:ok, _} = Store.put(:backplane, %{"id" => id})

    on_exit(fn ->
      for skill <- Skills.list(), skill.config_overrides["backplane_source_id"] == id do
        Skills.delete(skill)
      end

      Store.delete(:backplane, id)
    end)

    id
  end
end
