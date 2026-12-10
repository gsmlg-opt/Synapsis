defmodule Synapsis.Skills do
  @moduledoc """
  Global skill definitions persist in the file-backed `Config.Store` (`skills.toml`).
  Legacy `skill_ids` on agent configs can be read and updated independently of runtime availability.
  """
  alias Synapsis.{AgentConfig, AgentConfigs, Config.Store, Skill}

  @store_type :skill

  @doc "List skills ordered by name."
  def list do
    @store_type |> Store.list() |> Enum.map(&to_struct/1) |> Enum.sort_by(&{&1.name, &1.id})
  end

  @doc "Get a skill by id."
  def get(id) do
    case Store.get(@store_type, id) do
      {:ok, map} -> to_struct(map)
      _ -> nil
    end
  end

  @doc "Read a stored skill or a component from its captured, enabled installation."
  def get(id, source_id) do
    result =
      Store.Server.get(@store_type, id, fn ->
        with {:ok, %{"kind" => "marketplace_installation"} = receipt} <-
               Store.get(:plugin, source_id),
             true <- Synapsis.PluginInventory.enabled?(receipt),
             %{} = skill <- Enum.find(receipt["skill"] || [], &(&1["id"] == id)) do
          {:ok, skill}
        else
          _ -> {:error, :not_found}
        end
      end)

    case result do
      {:ok, map} -> to_struct(map)
      _ -> nil
    end
  end

  @doc "Create a skill."
  def create(attrs) when is_map(attrs), do: persist(Skill.changeset(%Skill{}, attrs))

  @doc "Update a skill."
  def update(%Skill{id: id}, attrs) when is_binary(id) and is_map(attrs) do
    Store.with_write_lock(fn ->
      case get(id) do
        %Skill{} = current -> persist(Skill.changeset(current, attrs))
        nil -> {:error, :not_found}
      end
    end)
  end

  def update(%Skill{} = skill, attrs) when is_map(attrs),
    do: persist(Skill.changeset(skill, attrs))

  @doc "Persist a source's new and updated skills together, retaining existing fields outside the import."
  def import_many(source_id, updates) when is_binary(source_id) and is_list(updates) do
    Store.with_write_lock(fn ->
      with {:ok, _source} <- Store.get(:backplane, source_id),
           {:ok, skills, changed} <- prepare_import(source_id, updates),
           :ok <- Store.Server.put_skill_records(changed) do
        {:ok, skills}
      end
    end)
  end

  defp prepare_import(source_id, updates) do
    Enum.reduce_while(updates, {:ok, [], []}, fn {id, attrs}, {:ok, skills, changed} ->
      current = if id, do: get(id), else: %Skill{}

      with %Skill{} <- current,
           true <- is_nil(id) or current.config_overrides["backplane_source_id"] == source_id,
           %{valid?: true} = changeset <- Skill.changeset(current, attrs),
           skill = changeset |> Ecto.Changeset.apply_changes() |> ensure_id(),
           true <- skill.config_overrides["backplane_source_id"] == source_id do
        changed =
          if is_nil(id) or skill != current, do: [to_store_map(skill) | changed], else: changed

        {:cont, {:ok, [skill | skills], changed}}
      else
        nil ->
          {:halt, {:error, :not_found}}

        false ->
          {:halt, {:error, :skill_source_mismatch}}

        %Ecto.Changeset{} = error ->
          external_id = get_in(attrs, [:config_overrides, "external_id"])
          {:halt, {:error, {:skill_import_failed, external_id, error}}}
      end
    end)
  end

  @doc "Set a skill's enabled state without modifying its definition or assignments."
  def set_enabled(id, enabled) when is_binary(id) and is_boolean(enabled) do
    with {:ok, record} <- Store.merge_existing(@store_type, id, %{enabled: enabled}) do
      {:ok, to_struct(record)}
    end
  end

  @doc "Set the enabled state of existing skills in one configuration write."
  def set_many_enabled(ids, enabled) when is_list(ids) and is_boolean(enabled) do
    Store.with_write_lock(fn -> Store.Server.set_skills_enabled(ids, enabled) end)
  end

  @doc "Delete a custom skill."
  def delete(%Skill{is_builtin: true}), do: {:error, :protected}

  def delete(%Skill{} = skill) do
    with :ok <- Store.delete(@store_type, skill.id) do
      {:ok, skill}
    end
  end

  @doc "List the globally enabled skills whose sources are available."
  def list_available do
    reduce_available([], &[&1 | &2]) |> Enum.sort_by(&{&1.name, &1.id})
  end

  @doc "Reduce available skills without holding every stored definition in the caller's heap."
  def reduce_available(acc, reducer) do
    reduce = fn record, {acc, sources} ->
      skill = to_struct(record)
      source = runtime_source(skill)

      {available?, sources} =
        Map.get_and_update(sources, source, fn
          nil ->
            available? = source_available?(source)
            {available?, available?}

          cached ->
            {cached, cached}
        end)

      if available?, do: {reducer.(skill, acc), sources}, else: {acc, sources}
    end

    stored = Store.Server.reduce_stored(@store_type, {acc, %{}}, reduce)
    {result, _sources} = Synapsis.PluginInventory.reduce_components(@store_type, stored, reduce)

    result
  end

  @doc "List global skills available to the agent."
  def list_skills_for_agent(%AgentConfig{}), do: list_available()

  @doc "Whether a skill may be included in runtime agent context."
  def runtime_available?(skill), do: source_available?(runtime_source(skill))

  defp runtime_source(%Skill{enabled: true, config_overrides: config}) do
    config = config || %{}

    cond do
      not backplane_managed?(config) ->
        :local

      Map.get(config, "backplane_available", Map.get(config, :backplane_available)) == false ->
        nil

      true ->
        Map.get(config, "backplane_source_id", Map.get(config, :backplane_source_id))
    end
  end

  defp runtime_source(_skill), do: nil

  @doc "List global skills for a saved agent by name."
  def list_skills_for_agent_name(name) when is_binary(name) do
    case AgentConfigs.get_by_name(name) do
      %AgentConfig{} = agent -> list_skills_for_agent(agent)
      _ -> []
    end
  end

  @doc "List skill ids assigned to an agent id."
  def list_skill_ids(agent_id) do
    case AgentConfigs.get(agent_id) do
      %AgentConfig{} = agent -> skill_ids_of(agent)
      _ -> []
    end
  end

  @doc "List agent ids a skill is assigned to."
  def list_agent_ids(skill_id) do
    AgentConfigs.list()
    |> Enum.filter(&(skill_id in skill_ids_of(&1)))
    |> Enum.map(& &1.id)
  end

  @doc "Replace the set of skills assigned to an agent."
  def assign_skills(%AgentConfig{} = agent, skill_ids) when is_list(skill_ids) do
    put_skill_ids(agent, Enum.uniq(skill_ids))
  end

  @doc "Replace the set of agents a skill is assigned to."
  def assign_agents(%Skill{id: skill_id}, agent_ids) when is_list(agent_ids) do
    targets = MapSet.new(agent_ids)

    Enum.each(AgentConfigs.list(), fn agent ->
      ids = skill_ids_of(agent)

      desired =
        if MapSet.member?(targets, agent.id),
          do: Enum.uniq([skill_id | ids]),
          else: Enum.reject(ids, &(&1 == skill_id))

      if desired != ids, do: put_skill_ids(agent, desired)
    end)

    :ok
  end

  # ── internals ──────────────────────────────────────────────────────────────

  defp skill_ids_of(%AgentConfig{config: config}) when is_map(config),
    do: Map.get(config, "skill_ids", [])

  defp skill_ids_of(_), do: []

  defp put_skill_ids(%AgentConfig{} = agent, ids) do
    config = Map.put(agent.config || %{}, "skill_ids", ids)
    AgentConfigs.update(agent, %{config: config})
  end

  defp backplane_managed?(config) do
    Map.get(config, "managed_by", Map.get(config, :managed_by)) == "backplane" or
      not is_nil(Map.get(config, "backplane_source_id", Map.get(config, :backplane_source_id)))
  end

  defp source_available?(:local), do: true

  defp source_available?(id) when is_binary(id) and id != "" do
    case Store.get(:backplane, id) do
      {:ok, connection} when is_map(connection) ->
        source_connection_available?(connection, "skills")

      _ ->
        false
    end
  end

  defp source_available?(_), do: false

  defp provider_available?(nil), do: true

  defp provider_available?(id) do
    with {:ok, %{"enabled" => true} = provider} <- Store.get(:provider, id) do
      is_nil(provider["credential_id"]) or
        match?({:ok, _}, Synapsis.Credentials.resolve(provider["credential_id"]))
    else
      _ -> false
    end
  end

  defp source_connection_available?(connection, surface) do
    with true <-
           provider_available?(
             Map.get(connection, "provider_id", Map.get(connection, :provider_id))
           ),
         true <- Map.get(connection, "enabled", Map.get(connection, :enabled)) == true,
         {:ok, options} <- connection_map(connection, "connection_options"),
         true <- surface_enabled?(options["enabled_surfaces"], surface),
         {:ok, metadata} <- connection_map(connection, "metadata"),
         blocked when is_list(blocked) <- Map.get(metadata, "runtime_blocked_surfaces", []),
         true <- Enum.all?(blocked, &is_binary/1) do
      surface not in blocked
    else
      _missing_or_malformed -> false
    end
  end

  defp surface_enabled?(nil, _surface), do: true
  defp surface_enabled?(configured, surface) when is_list(configured), do: surface in configured
  defp surface_enabled?(_, _), do: false

  # Config.Store exposes string-keyed records. Legacy rows may contain embedded
  # maps, while current connections serialize these fields as JSON.
  defp connection_map(connection, field) do
    case Map.get(connection, field) do
      embedded when is_map(embedded) ->
        {:ok, embedded}

      nil ->
        case Map.get(connection, field <> "_json") do
          nil ->
            {:ok, %{}}

          encoded when is_binary(encoded) ->
            case Formata.JSON.decode(encoded) do
              {:ok, map} when is_map(map) -> {:ok, map}
              _ -> {:error, :invalid_source}
            end

          _ ->
            {:error, :invalid_source}
        end

      _ ->
        {:error, :invalid_source}
    end
  end

  defp persist(%Ecto.Changeset{valid?: true} = changeset) do
    record = changeset |> Ecto.Changeset.apply_changes() |> ensure_id()

    result =
      if changeset.data.id,
        do: Store.replace_existing(@store_type, record.id, to_store_map(record)),
        else: Store.put(@store_type, to_store_map(record))

    case result do
      :ok -> {:ok, record}
      {:ok, _} -> {:ok, record}
      error -> error
    end
  end

  defp persist(%Ecto.Changeset{} = changeset), do: {:error, changeset}

  defp ensure_id(%Skill{id: nil} = r), do: %{r | id: Ecto.UUID.generate()}
  defp ensure_id(r), do: r

  defp to_struct(map) do
    %Skill{} |> Skill.changeset(map) |> Ecto.Changeset.apply_changes() |> put_id(map)
  end

  defp put_id(record, map), do: %{record | id: map["id"] || record.id}

  defp to_store_map(%Skill{} = r) do
    %{
      "id" => r.id,
      "scope" => r.scope,
      "name" => r.name,
      "description" => r.description,
      "system_prompt_fragment" => r.system_prompt_fragment,
      "tool_allowlist" => r.tool_allowlist || [],
      "config_overrides" => r.config_overrides || %{},
      "enabled" => r.enabled,
      "is_builtin" => r.is_builtin
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end
end
