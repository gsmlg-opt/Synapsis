defmodule Synapsis.MCP do
  @moduledoc "Public API for managing MCP servers."
  require Logger

  alias Synapsis.MCP.Server
  alias Synapsis.{MCPConfig, MCPConfigs}

  @doc "Read an already discovered native catalog by persisted source UUID."
  def runtime_snapshot(id) when is_binary(id) do
    with [{pid, _}] <- Registry.lookup(Synapsis.MCP.Registry, {:config_id, id}),
         {:ok, %{source_id: ^id} = snapshot} <- Server.runtime_snapshot(pid) do
      {:ok, snapshot}
    else
      _ -> {:error, :mcp_unavailable}
    end
  rescue
    ArgumentError -> {:error, :mcp_unavailable}
  end

  def runtime_snapshot(_), do: {:error, :mcp_unavailable}

  @doc "List one resource page from an explicit, unchanged native source snapshot."
  defdelegate runtime_list_resources(snapshot, params, timeout), to: Server

  @doc "List one resource-template page from an explicit native source snapshot."
  defdelegate runtime_list_resource_templates(snapshot, params, timeout), to: Server

  @doc "Read an exact resource URI from an explicit native source snapshot."
  defdelegate runtime_read_resource(snapshot, params, timeout), to: Server

  @doc "Start a tracked, caller-owned resource request from an exact native source snapshot."
  defdelegate runtime_start_resource_request(snapshot, kind, params, reserved_options), to: Server

  @doc "Read discovered display metadata without granting execution capability."
  def source_catalog do
    MCPConfigs.list()
    |> Enum.flat_map(fn config ->
      with [{pid, _}] <- Registry.lookup(Synapsis.MCP.Registry, {:config_id, config.id}),
           {:ok, tools} <- Server.catalog(pid) do
        tools
      else
        _ -> []
      end
    end)
  rescue
    ArgumentError -> []
  end

  def start(%MCPConfig{} = config) do
    with {:ok, current} <- current_config(config) do
      start_resolved(current)
    end
  end

  defp start_available(config, availability \\ :runtime) do
    start_function =
      if availability == :reconciliation, do: :start_reconciliation_link, else: :start_link

    spec = %{
      id: {:mcp, config.name},
      start: {Server, start_function, [config]},
      restart: :transient
    }

    DynamicSupervisor.start_child(Synapsis.MCP.DynamicSupervisor, spec)
  end

  def stop(name) do
    case Registry.lookup(Synapsis.MCP.Registry, name) do
      [{pid, _}] ->
        stop_pid(pid)

      [] ->
        {:error, :not_found}
    end
  end

  @doc false
  def stop_pid(pid) do
    name = Enum.find(Registry.keys(Synapsis.MCP.Registry, pid), &is_binary/1)

    with :ok <- DynamicSupervisor.terminate_child(Synapsis.MCP.DynamicSupervisor, pid) do
      Phoenix.PubSub.broadcast(
        Synapsis.PubSub,
        "tool_registry",
        {:mcp_source_catalog_changed, %{source_name: name, status: :stopped}}
      )
    end
  end

  @doc false
  def cleanup_provider(%{mcps: configs}) do
    if Process.whereis(Synapsis.MCP.Registry) do
      Enum.reduce_while(configs, :ok, fn config, :ok ->
        case cleanup_runtime(config["id"], [config["name"]]) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    else
      :ok
    end
  end

  @doc false
  def credentials_changed(ids) do
    if Process.whereis(Synapsis.MCP.Registry) do
      provider_ids =
        Synapsis.Config.Store.list(:provider)
        |> Enum.filter(&(&1["credential_id"] in ids))
        |> MapSet.new(& &1["id"])

      configs =
        Enum.filter(MCPConfigs.list(), fn config ->
          (MapSet.member?(provider_ids, config.provider_id) or
             get_in(config.config || %{}, ["plugin_credential_id"]) in ids) and
            (Registry.lookup(Synapsis.MCP.Registry, {:config_id, config.id}) != [] or
               Registry.lookup(Synapsis.MCP.Registry, config.name) != [])
        end)

      ready =
        Enum.filter(configs, fn config ->
          case cleanup_runtime(config.id, [config.name]) do
            :ok ->
              true

            {:error, _} ->
              Logger.warning("mcp_credential_invalidation_failed", mcp_config_id: config.id)
              false
          end
        end)

      Enum.each(ready, fn config ->
        if MCPConfigs.runtime_available?(config) do
          Task.Supervisor.start_child(Synapsis.MCP.TaskSupervisor, fn -> refresh(config.id) end)
        end
      end)
    end

    :ok
  end

  def restart(%MCPConfig{} = config) do
    restart(config, :runtime)
  end

  @doc false
  def restart_for_reconciliation(%MCPConfig{} = config) do
    restart(config, :reconciliation)
  end

  defp restart(%MCPConfig{} = config, availability) do
    case current_config(config) do
      {:ok, current} ->
        case cleanup_runtime(config.id, [current.name, config.name]) do
          :ok ->
            case start_after_cleanup(current, availability) do
              {:ok, pid} -> await_restart(pid, current)
              {:error, {:already_started, pid}} -> refresh_existing(pid, current)
              {:error, _} = error -> error
            end

          {:error, reason} ->
            {:error, {:restart_cleanup_failed, reason}}
        end

      {:error, current_reason} ->
        case cleanup_runtime(config.id, [config.name]) do
          :ok ->
            {:error, current_reason}

          {:error, cleanup_reason} ->
            {:error, {:restart_cleanup_failed, current_reason, cleanup_reason}}
        end
    end
  end

  def list do
    Synapsis.MCP.DynamicSupervisor
    |> DynamicSupervisor.which_children()
    |> Enum.flat_map(fn {_, pid, _, _} ->
      Synapsis.MCP.Registry
      |> Registry.keys(pid)
      |> Enum.filter(&is_binary/1)
    end)
  end

  @doc "Refresh all enabled sources and report each source's outcome by stable config ID."
  def refresh_all do
    configs = Enum.filter(MCPConfigs.list(), & &1.enabled)

    jobs =
      Enum.map(configs, fn config ->
        task =
          try do
            Task.Supervisor.async_nolink(Synapsis.MCP.TaskSupervisor, fn -> refresh(config.id) end)
          catch
            :exit, _reason -> {:error, :mcp_refresh_unavailable}
          end

        {config.id, task}
      end)

    results =
      jobs
      |> Enum.flat_map(fn
        {_id, %Task{} = task} -> [task]
        _ -> []
      end)
      |> Task.yield_many(55_000)
      |> Map.new(fn {task, result} ->
        outcome =
          case result do
            {:ok, outcome} ->
              outcome

            {:exit, reason} ->
              {:error, reason}

            nil ->
              Task.shutdown(task, :brutal_kill)
              {:error, :mcp_refresh_timeout}
          end

        {task.ref, outcome}
      end)

    Map.new(jobs, fn
      {id, %Task{ref: ref}} -> {id, Map.fetch!(results, ref)}
      {id, error} -> {id, error}
    end)
  end

  @doc "Refresh one configured source, starting or reconnecting it when necessary."
  def refresh(id) do
    case MCPConfigs.get(id) do
      nil ->
        {:error, :mcp_unavailable}

      config ->
        if MCPConfigs.runtime_available?(config) do
          case Registry.lookup(Synapsis.MCP.Registry, {:config_id, id}) do
            [{pid, _}] ->
              refresh_registered(pid, config)

            [] ->
              case start(config) do
                {:ok, pid} -> Server.await_ready(pid)
                {:error, {:already_started, pid}} -> refresh_existing(pid, config)
                {:error, reason} -> {:error, reason}
              end
          end
        else
          _ = cleanup_runtime(id, [config.name])
          {:error, :mcp_unavailable}
        end
    end
  end

  defp refresh_registered(pid, config) do
    case Registry.lookup(Synapsis.MCP.Registry, config.name) do
      [{^pid, _}] ->
        case Server.refresh(pid) do
          {:error, :connection_changed} -> restart(config)
          # One fresh client per refresh; a still-unreachable source just fails again.
          {:error, {:negotiation_failed, _error}} -> restart(config)
          result -> result
        end

      _ ->
        restart(config)
    end
  end

  def start_enabled do
    for cfg <- MCPConfigs.enabled() do
      case start(cfg) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning("mcp_autostart_failed", server: cfg.name, reason: inspect(reason))
      end
    end

    :ok
  end

  defp wait_gone(name, tries \\ 50) do
    cond do
      Registry.lookup(Synapsis.MCP.Registry, name) == [] ->
        :ok

      tries <= 0 ->
        {:error, {:runtime_stop_timeout, name}}

      true ->
        Process.sleep(20)
        wait_gone(name, tries - 1)
    end
  end

  defp current_config(%MCPConfig{id: nil} = config), do: {:ok, config}

  defp current_config(%MCPConfig{id: id}) do
    case MCPConfigs.get(id) do
      nil -> {:error, :mcp_unavailable}
      config -> {:ok, config}
    end
  end

  defp stop_and_wait(name) do
    _ = stop(name)
    wait_gone(name)
  end

  defp cleanup_runtime(config_id, names) do
    selectors =
      case config_id do
        nil -> names
        id -> [{:config_id, id} | names]
      end

    errors =
      selectors
      |> Enum.uniq()
      |> Enum.reduce([], fn selector, errors ->
        case stop_selector(selector) do
          :ok -> errors
          {:error, reason} -> [reason | errors]
        end
      end)
      |> Enum.reverse()

    case errors do
      [] -> :ok
      [reason] -> {:error, reason}
      reasons -> {:error, {:multiple_runtime_cleanup_failures, reasons}}
    end
  end

  defp stop_selector({:config_id, id}), do: stop_by_config_id(id)
  defp stop_selector(name), do: stop_and_wait(name)

  defp stop_by_config_id(nil), do: :ok

  defp stop_by_config_id(id) do
    key = {:config_id, id}

    Synapsis.MCP.Registry
    |> Registry.lookup(key)
    |> Enum.each(fn {pid, _value} ->
      _ = DynamicSupervisor.terminate_child(Synapsis.MCP.DynamicSupervisor, pid)
    end)

    wait_gone(key)
  end

  defp await_restart(pid, config) do
    case Server.await_ready(pid) do
      :ok ->
        :ok

      {:error, reason} = error ->
        _ = DynamicSupervisor.terminate_child(Synapsis.MCP.DynamicSupervisor, pid)

        case cleanup_runtime(config.id, [config.name]) do
          :ok ->
            error

          {:error, cleanup_reason} ->
            {:error, {:restart_cleanup_failed, reason, cleanup_reason}}
        end
    end
  end

  defp refresh_existing(pid, config) do
    key = if config.id, do: {:config_id, config.id}, else: config.name

    case Registry.lookup(Synapsis.MCP.Registry, key) do
      [{^pid, _}] -> Server.refresh(pid)
      _ -> {:error, :mcp_unavailable}
    end
  end

  defp start_resolved(config) do
    if MCPConfigs.runtime_available?(config) do
      start_available(config)
    else
      {:error, :mcp_unavailable}
    end
  end

  defp start_after_cleanup(config, :runtime), do: start(config)

  defp start_after_cleanup(config, :reconciliation) do
    with {:ok, current} <- current_config(config) do
      if MCPConfigs.reconciliation_available?(current) do
        start_available(current, :reconciliation)
      else
        {:error, :mcp_unavailable}
      end
    end
  end
end
