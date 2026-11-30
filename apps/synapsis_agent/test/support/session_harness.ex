defmodule Synapsis.Agent.TestSupport.SessionHarness do
  @moduledoc """
  Shared helpers for interactive session characterization tests.
  """

  alias Synapsis.Agent.TestSupport.DeterministicProvider
  alias Synapsis.Config.Store, as: ConfigStore
  alias Synapsis.Session.DynamicSupervisor

  @doc "Build an agent + session wired to a deterministic provider (and optional tool)."
  def setup_session!(opts) do
    tmp_dir = Keyword.fetch!(opts, :tmp_dir)
    suffix = System.unique_integer([:positive, :monotonic])
    agent_name = Keyword.get(opts, :agent_name, "char_agent_#{suffix}")
    permission_mode = Keyword.get(opts, :permission_mode, "yolo")
    scenario = Keyword.get(opts, :scenario, :success)
    text = Keyword.get(opts, :text, "characterization complete")

    {:ok, counter} =
      Agent.start_link(fn -> %{provider_requests: [], tool_executions: 0} end)

    tool_name = Keyword.get(opts, :tool_name)

    provider_opts =
      [
        scenario: scenario,
        install?: Keyword.get(opts, :install_provider?, true),
        counter: counter,
        text: text
      ]
      |> maybe_put(:tool_name, tool_name)
      |> maybe_put(:tool_call_id, Keyword.get(opts, :tool_call_id))
      |> maybe_put(:tool_args, Keyword.get(opts, :tool_args, %{"value" => "verified"}))
      |> maybe_put(:stream_chunks, Keyword.get(opts, :stream_chunks))
      |> maybe_put(:hang_ms, Keyword.get(opts, :hang_ms))
      |> maybe_put(:fixture_options, Keyword.get(opts, :provider_fixture_options))

    provider = DeterministicProvider.start!(provider_opts)

    tools = if is_binary(tool_name), do: [tool_name], else: []

    {:ok, agent_config} =
      Synapsis.AgentConfigs.create(%{
        name: agent_name,
        label: "Characterization",
        provider: provider.name,
        model: "characterization-model",
        tools: tools,
        tool_contract_version: 1,
        permission_mode: permission_mode,
        config: %{"workspace_path" => tmp_dir}
      })

    {:ok, session} =
      Synapsis.Sessions.create(agent_name, %{
        agent: agent_name,
        provider: provider.name,
        model: "characterization-model",
        config: Keyword.get(opts, :session_config, %{"subagents" => false})
      })

    %{
      session: session,
      agent_config: agent_config,
      agent_name: agent_name,
      provider: provider,
      tool_name: tool_name,
      counter: counter,
      tmp_dir: tmp_dir
    }
  end

  def cleanup!(harness) do
    _ = DynamicSupervisor.stop_session(harness.session.id)
    _ = Synapsis.Sessions.delete(harness.session.id)
    _ = Synapsis.AgentConfigs.delete(harness.agent_config)
    _ = DeterministicProvider.stop(harness.provider)

    if Process.alive?(harness.counter) do
      Agent.stop(harness.counter)
    end

    :ok
  end

  @doc "Install the host search configuration for a synchronous fixture and restore it on exit."
  def set_host_search!(sections) do
    previous = ConfigStore.get(:built_in_tools, "default")

    ExUnit.Callbacks.on_exit(fn ->
      case previous do
        {:ok, record} -> ConfigStore.put(:built_in_tools, record)
        {:error, :not_found} -> ConfigStore.delete(:built_in_tools, "default")
      end
    end)

    settings =
      Synapsis.BuiltInTools.get()
      |> Map.drop(~w(web_search tavily_search firecrawl_search))
      |> Map.merge(sections)
      |> Map.put("id", "default")

    {:ok, _} = ConfigStore.put(:built_in_tools, settings)
    :ok
  end

  def subscribe!(session_id) do
    :ok = Phoenix.PubSub.subscribe(Synapsis.PubSub, "session:#{session_id}")
  end

  def ensure_running!(session_id) do
    :ok = Synapsis.Sessions.ensure_running(session_id)
    await_waiting!(session_id)
  end

  @doc """
  Waits for the Worker to settle at its internal `:idle` state. After boot and after each run the
  Worker reads its durable pending-input queue asynchronously, so it is briefly
  busy before it accepts control calls again.
  """
  def await_waiting!(session_id, timeout \\ 5_000) do
    await_waiting(session_id, System.monotonic_time(:millisecond) + timeout)
  end

  # Waits for the internal :idle state, which is stricter than the public
  # :waiting status (that one also covers a Worker that is still settling).
  defp await_waiting(session_id, deadline) do
    [{pid, _}] = Registry.lookup(Synapsis.Session.Registry, session_id)

    case :sys.get_state(pid) do
      {:idle, _data} ->
        :ok

      {status, _data} ->
        if System.monotonic_time(:millisecond) >= deadline do
          raise ExUnit.AssertionError, "session #{session_id} stayed #{inspect(status)}"
        else
          Process.sleep(10)
          await_waiting(session_id, deadline)
        end
    end
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
