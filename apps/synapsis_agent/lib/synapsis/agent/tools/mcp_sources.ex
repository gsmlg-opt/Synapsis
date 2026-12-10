defmodule Synapsis.Agent.Tools.MCPSources do
  @moduledoc """
  Resolves saved MCP selections against source-owned native snapshots.

  Source UUIDs survive renames in the saved selection. The captured runtime names
  use the source's display name, and the id only locates the saved server.
  Explicit selections require a valid source catalog. Plugins included only by the
  default all policy contribute their currently published tools when available.
  Tool and resource selections are independent; omitted resource UUIDs select none.
  `capture/1` reads local discovery state into separate snapshot maps. `refresh/1`
  refreshes required sources once. Plugin lifecycle discovery owns implicit catalogs.
  Neither executes tools, lists or reads resources, nor edits saved config.
  """

  alias Backplane.AgentRuntime.{Error, InputSchema}
  alias Synapsis.{MCP, MCPConfigs, PluginInventory}
  require Logger

  @doc "Refresh only selected sources from a supervised turn-preparation task."
  def refresh(agent), do: resolve(agent, :refresh)

  def capture(agent), do: resolve(agent, :capture)

  defp refresh_sources(:capture, _rules, _resource_ids), do: :ok

  defp refresh_sources(:refresh, rules, resource_ids) do
    ids =
      rules
      |> Enum.reject(fn
        {_id, %{:implicit_plugin => true, "tools" => []}} -> true
        {_id, %{"mode" => "none"}} -> true
        {_id, %{"mode" => "selected", "tools" => []}} -> true
        _ -> false
      end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.concat(resource_ids)
      |> Enum.uniq()
      |> Enum.sort()

    if ids == [] do
      :ok
    else
      Task.Supervisor.async_stream_nolink(Synapsis.MCP.TaskSupervisor, ids, &MCP.refresh/1,
        max_concurrency: 128,
        ordered: true,
        timeout: 55_000,
        on_timeout: :kill_task
      )
      |> Stream.zip(ids)
      |> Enum.reduce_while(:ok, fn
        {{:ok, :ok}, _id}, :ok -> {:cont, :ok}
        {_, id}, :ok -> {:halt, unavailable(id, "Selected MCP source refresh failed")}
      end)
    end
  catch
    :exit, _ -> {:error, Error.new(:unsupported_capability, "MCP discovery is unavailable")}
  end

  defp resolve(%{tool_selection_error: {:toolsets_unavailable, ids}}, _action),
    do: unavailable_toolsets(ids)

  defp resolve(%{tool_selection_error: _}, _action), do: invalid()

  defp resolve(%{tools: names} = agent, action) when is_list(names) do
    with true <- Enum.all?(names, &name?/1) and Enum.uniq(names) == names,
         configs = MCPConfigs.list(),
         true <- length(configs) <= 128,
         {:ok, rules} <- rules(agent, configs),
         {:ok, resource_ids} <- resource_source_ids(agent),
         :ok <- refresh_sources(action, rules, resource_ids),
         {:ok, selected, snapshots} <- collect(rules),
         {:ok, resource_snapshots} <- collect_resource_sources(resource_ids),
         {:ok, tools} <- flow_tools(names, selected),
         {:ok, agent} <- flow_deferred(agent) do
      {:ok,
       agent
       |> remember_configured_mcp_tools(names)
       |> Map.put(:tools, tools)
       |> Map.put(:mcp_sources, snapshots)
       |> Map.put(:mcp_resource_source_ids, resource_ids)
       |> Map.put(:mcp_resource_sources, resource_snapshots)}
    else
      false -> invalid()
      error -> error
    end
  end

  defp resolve(_, _), do: invalid()

  # Turn preparation can resolve an already captured agent again. Projected
  # tools from an implicit plugin must never become an explicit requirement.
  defp remember_configured_mcp_tools(%{mcp_selection: %{"default" => "all"}} = agent, names) do
    Map.put_new(agent, :configured_mcp_tools, Enum.filter(names, &mcp_name?/1))
  end

  defp remember_configured_mcp_tools(agent, _names), do: agent

  @doc "Read only the independent explicit resource UUID selection; omission selects none."
  def resource_source_ids(agent) when is_map(agent) do
    ids = Map.get(agent, :mcp_resource_source_ids, [])

    if is_list(ids) and length(ids) <= 128 and Enum.all?(ids, &uuid?/1) and
         Enum.uniq(ids) == ids do
      {:ok, ids}
    else
      invalid_resource_sources()
    end
  end

  def resource_source_ids(_), do: invalid_resource_sources()

  defp invalid_resource_sources,
    do: {:error, Error.new(:validation, "Invalid MCP resource source selection")}

  defp collect_resource_sources(ids) do
    Enum.reduce_while(ids, {:ok, %{}}, fn id, {:ok, snapshots} ->
      case MCP.runtime_snapshot(id) do
        {:ok, %{source_id: ^id} = snapshot} ->
          {:cont, {:ok, Map.put(snapshots, id, snapshot)}}

        _ ->
          {:halt, unavailable(id, "Selected MCP resource source is unavailable")}
      end
    end)
  end

  def revisions(agent, names) when is_map(agent) and is_list(names) do
    Enum.reduce_while(names, {:ok, %{}}, fn name, {:ok, revisions} ->
      case revision(agent[:mcp_sources] || %{}, name) do
        {:ok, revision} -> {:cont, {:ok, Map.put(revisions, name, revision)}}
        error -> {:halt, error}
      end
    end)
  end

  def revisions(_, _), do: invalid()

  def mcp_name?("mcp:" <> _), do: true
  def mcp_name?(_), do: false

  defp rules(%{mcp_selection: policy} = agent, configs) do
    with :ok <- policy_valid(policy) do
      defaults =
        Map.new(
          Enum.filter(configs, & &1.enabled),
          &{&1.id, %{"mode" => policy["default"], "tools" => []}}
        )

      rules = Map.merge(defaults, policy["sources"])

      if policy["default"] == "all" do
        plugins = PluginInventory.mcp_sources()

        rules =
          Map.new(rules, fn {id, rule} ->
            if Map.has_key?(plugins, id) and not Map.has_key?(policy["sources"], id),
              do: {id, Map.put(rule, :implicit_plugin, true)},
              else: {id, rule}
          end)

        names = Map.get(agent, :configured_mcp_tools, agent.tools)
        require_configured_tools(names, rules, configs, "all")
      else
        {:ok, rules}
      end
    end
  end

  defp rules(%{tools: names}, configs),
    do: require_configured_tools(names, %{}, configs, "selected")

  # An explicit none/selected policy still overrides saved tool names for its
  # source. Under all, named tools must exist even for a dynamic plugin source.
  defp require_configured_tools(names, rules, configs, default) do
    names
    |> Enum.filter(&mcp_name?/1)
    |> Enum.reduce_while({:ok, rules}, fn name, {:ok, acc} ->
      case source_tool(name, configs) do
        {:ok, id, raw} ->
          rule = Map.get(acc, id, %{"mode" => default})

          if rule["mode"] == "all" or default == "selected" do
            required = Map.update(rule, "tools", [raw], &Enum.uniq(&1 ++ [raw]))
            {:cont, {:ok, Map.put(acc, id, required)}}
          else
            {:cont, {:ok, acc}}
          end

        error ->
          {:halt, error}
      end
    end)
  end

  defp policy_valid(%{"default" => default, "sources" => sources} = policy)
       when default in ["all", "selected", "none"] and is_map(sources) do
    if Enum.sort(Map.keys(policy)) == ["default", "sources"] and map_size(sources) <= 128 and
         Enum.all?(sources, fn {id, rule} -> uuid?(id) and rule_valid?(rule) end),
       do: :ok,
       else: invalid()
  end

  defp policy_valid(_), do: invalid()

  defp rule_valid?(%{"mode" => mode} = rule) when mode in ["all", "none"],
    do: Map.keys(rule) == ["mode"]

  defp rule_valid?(%{"mode" => "selected", "tools" => tools} = rule) when is_list(tools),
    do:
      Enum.sort(Map.keys(rule)) == ["mode", "tools"] and length(tools) <= 1024 and
        Enum.all?(tools, &name?/1) and Enum.uniq(tools) == tools

  defp rule_valid?(_), do: false

  defp source_tool("mcp::" <> qualified, configs) do
    with [segment, raw] <- String.split(qualified, "::", parts: 2),
         true <- name?(raw) do
      if uuid?(segment) do
        {:ok, segment, raw}
      else
        case Enum.filter(configs, &match?({:ok, ^segment}, MCPConfigs.flow_segment(&1))) do
          [config] -> {:ok, config.id, raw}
          [] -> unavailable(nil, "Selected MCP source no longer exists")
          _ -> invalid()
        end
      end
    else
      _ -> invalid()
    end
  end

  defp source_tool("mcp:" <> qualified, configs) do
    matches = Enum.filter(configs, &String.starts_with?(qualified, &1.name <> ":"))

    case matches do
      [config] ->
        raw = String.replace_prefix(qualified, config.name <> ":", "")
        if name?(raw), do: {:ok, config.id, raw}, else: invalid()

      [] ->
        unavailable(nil, "Selected MCP source no longer exists")

      _ ->
        invalid()
    end
  end

  defp collect(rules) do
    rules
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, [], %{}}, fn {id, rule}, {:ok, names, snapshots} ->
      case source_names(id, rule) do
        {:ok, [], nil} ->
          {:cont, {:ok, names, snapshots}}

        {:ok, selected, snapshot} ->
          {:cont, {:ok, names ++ selected, Map.put(snapshots, id, snapshot)}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp source_names(_id, %{"mode" => "none"}), do: {:ok, [], nil}
  defp source_names(_id, %{"mode" => "selected", "tools" => []}), do: {:ok, [], nil}

  defp source_names(id, rule) do
    implicit_only? = match?(%{:implicit_plugin => true, "tools" => []}, rule)

    with {:ok, snapshot} <- MCP.runtime_snapshot(id),
         raw_names = Enum.map(snapshot.tools, & &1.raw_name),
         [] <- (rule["tools"] || []) -- raw_names,
         {:ok, selected} <- selected_raw_names(snapshot, rule, raw_names),
         {:ok, names} <- flow_names(id, selected) do
      {:ok, names, snapshot}
    else
      missing when is_list(missing) ->
        unavailable(id, "Selected MCP tools are unavailable", missing)

      {:error, :invalid_mcp_name} ->
        invalid()

      {:error, %Error{}} = error ->
        error

      {:error, :mcp_unavailable} when implicit_only? ->
        Logger.debug("implicit_plugin_mcp_unavailable", source_id: id)
        {:ok, [], nil}

      _ ->
        unavailable(id, "Selected MCP source is unavailable")
    end
  end

  # Match ToolCatalog quarantine's schema capability check before deriving the
  # turn's grants. The complete source snapshot must survive for dispatch to
  # verify its identity. Final catalog and permission admission remain strict.
  defp selected_raw_names(snapshot, %{:implicit_plugin => true, "tools" => required}, _names) do
    snapshot.tools
    |> Enum.reduce_while({:ok, [], []}, fn tool, {:ok, accepted, rejected} ->
      case InputSchema.validate_schema(tool.parameters) do
        :ok ->
          {:cont, {:ok, [tool.raw_name | accepted], rejected}}

        {:error, %Error{class: :unsupported_capability}} = error ->
          if tool.raw_name in required,
            do: {:halt, error},
            else: {:cont, {:ok, accepted, [tool.raw_name | rejected]}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, accepted, rejected} ->
        if rejected != [] do
          Logger.debug("implicit_plugin_mcp_unsupported_tool_schemas",
            source_id: snapshot.source_id,
            tools: Enum.reverse(rejected)
          )
        end

        {:ok, Enum.reverse(accepted)}

      error ->
        error
    end
  end

  defp selected_raw_names(_snapshot, %{"mode" => "all"}, raw_names), do: {:ok, raw_names}
  defp selected_raw_names(_snapshot, %{"tools" => selected}, _raw_names), do: {:ok, selected}

  defp flow_names(id, raw_names) do
    raw_names
    |> Enum.reduce_while({:ok, []}, fn raw, {:ok, names} ->
      case MCPConfigs.flow_tool_name(id, raw) do
        {:ok, name} -> {:cont, {:ok, [name | names]}}
        {:error, :invalid_mcp_name} -> {:halt, {:error, :invalid_mcp_name}}
        _ -> {:halt, :unavailable}
      end
    end)
    |> case do
      {:ok, names} -> {:ok, Enum.reverse(names)}
      other -> other
    end
  end

  defp flow_tools(names, selected) do
    tools = names |> Enum.reject(&mcp_name?/1) |> Enum.concat(selected) |> Enum.sort()
    if tools == Enum.uniq(tools), do: {:ok, tools}, else: invalid()
  end

  # Saved deferred names may still address a server by id. The live plan uses
  # the same flow names as the captured tool list.
  defp flow_deferred(%{deferred_tool_names: deferred} = agent) when is_list(deferred) do
    translated =
      Enum.map(deferred, fn name ->
        case stored_flow_name(name) do
          {:ok, flow} -> flow
          :keep -> name
        end
      end)

    if translated == Enum.uniq(translated),
      do: {:ok, Map.put(agent, :deferred_tool_names, translated)},
      else: invalid()
  end

  defp flow_deferred(agent) when is_map(agent), do: {:ok, agent}

  defp stored_flow_name("mcp::" <> qualified) do
    case String.split(qualified, "::", parts: 2) do
      [id, raw] ->
        if uuid?(id) do
          case MCPConfigs.flow_tool_name(id, raw) do
            {:ok, name} -> {:ok, name}
            _ -> :keep
          end
        else
          :keep
        end

      _ ->
        :keep
    end
  end

  defp stored_flow_name(_name), do: :keep

  defp revision(sources, "mcp::" <> qualified) do
    with [segment, raw] <- String.split(qualified, "::", parts: 2),
         {:ok, %{generation: generation, tools: tools}} <- snapshot_for(sources, segment),
         true <- is_integer(generation) and generation > 0,
         true <- Enum.any?(tools, &(&1.raw_name === raw)) do
      {:ok, generation}
    else
      _ -> invalid()
    end
  end

  defp revision(_sources, "synapsis::automations"),
    do: {:ok, Synapsis.Agent.Tools.Automations.revision()}

  defp revision(_sources, "synapsis::automations_create"),
    do: {:ok, Synapsis.Agent.Tools.AutomationConfiguration.revision()}

  defp revision(_sources, name)
       when name in ["synapsis::automations_update", "synapsis::automations_remove"],
       do: {:ok, Synapsis.Agent.Tools.AutomationMutation.revision(name)}

  defp revision(_sources, "synapsis::sessions_list"),
    do: {:ok, Synapsis.Agent.Tools.SessionDirectory.revision()}

  defp revision(_sources, "synapsis::sessions_history"),
    do: {:ok, Synapsis.Agent.Tools.SessionHistory.revision()}

  defp revision(_sources, name)
       when name in ["synapsis::skills_search", "synapsis::skills_read", "synapsis::skill"],
       do: {:ok, 2}

  defp revision(_sources, "web::fetch"), do: {:ok, Synapsis.Agent.Tools.Web.Fetch.revision()}

  defp revision(_sources, "synapsis::browser"), do: {:ok, Synapsis.Agent.Tools.Browser.revision()}

  defp revision(_sources, name)
       when name in ["synapsis::workspace_memory_search", "synapsis::memory_source_search"],
       do: {:ok, 2}

  defp revision(_sources, name)
       when name in ~w(memory::search memory::get memory::recent memory::remember memory::forget),
       do: {:ok, Synapsis.Agent.Tools.HostMemory.revision()}

  defp revision(_sources, "mcp:" <> _), do: invalid()
  defp revision(_sources, name), do: if(name?(name), do: {:ok, 1}, else: invalid())

  defp snapshot_for(sources, segment) do
    case sources[segment] do
      %{source_id: ^segment} = snapshot ->
        {:ok, snapshot}

      _ ->
        case MCPConfigs.locate(segment) do
          {:ok, %{id: id}} ->
            case sources[id] do
              %{source_id: ^id} = snapshot -> {:ok, snapshot}
              _ -> :error
            end

          _ ->
            :error
        end
    end
  end

  defp uuid?(id), do: is_binary(id) and Ecto.UUID.cast(id) == {:ok, id}

  defp name?(name),
    do:
      is_binary(name) and byte_size(name) in 1..4096 and
        String.valid?(name) and String.trim(name) != "" and not String.contains?(name, "\0")

  defp unavailable_toolsets(ids) when is_list(ids) do
    if ids != [] and Enum.all?(ids, &uuid?/1) do
      {:error,
       Error.new(:unsupported_capability, "Selected toolsets are unavailable",
         details: %{toolset_ids: ids}
       )}
    else
      invalid()
    end
  end

  defp unavailable_toolsets(_), do: invalid()

  defp invalid, do: {:error, Error.new(:validation, "Invalid MCP tool selection")}

  defp unavailable(id, message, tools \\ []),
    do:
      {:error,
       Error.new(:unsupported_capability, message, details: %{source_id: id, tools: tools})}
end
