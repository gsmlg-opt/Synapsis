defmodule SynapsisLocalAgents do
  @moduledoc """
  Facade for managing local agents (Codex and Sigma): process lifecycle,
  threads and turns. `agent_id` is the `Synapsis.LocalAgentConfig` id.
  """

  alias Synapsis.LocalAgentConfigs
  alias SynapsisLocalAgents.Runner

  def list, do: Enum.map(LocalAgentConfigs.list(), &%{config: &1, status: status(&1.id)})

  def status(agent_id) do
    case Runner.whereis(agent_id) do
      nil -> %{state: :stopped, last_error: nil}
      pid -> safe(fn -> Runner.status(pid) end, %{state: :busy, last_error: nil})
    end
  end

  def start(agent_id) do
    case LocalAgentConfigs.get(agent_id) do
      nil -> {:error, :not_found}
      _config -> with {:ok, pid} <- ensure_runner(agent_id), do: Runner.start(pid)
    end
  end

  def stop(agent_id) do
    case Runner.whereis(agent_id) do
      nil -> :ok
      pid -> Runner.stop(pid)
    end
  end

  def subscribe(agent_id),
    do: Phoenix.PubSub.subscribe(Synapsis.PubSub, "local_agent:#{agent_id}")

  def subscribe_all, do: Phoenix.PubSub.subscribe(Synapsis.PubSub, "local_agents")

  @doc """
  Pin requests to one running adapter. A runner can outlive its adapter, so a
  multi-step delegation must never continue against a replacement process.
  """
  def pin(agent_id) when is_binary(agent_id) do
    with {:ok, target, _identity} <- task_target(agent_id), do: {:ok, target}
  end

  @doc "Pin the adapter and its launch configuration in the same runner call."
  def task_target(agent_id) when is_binary(agent_id) do
    case safe(fn -> Runner.task_target(agent_id) end, :busy) do
      {pid, identity} when is_pid(pid) -> {:ok, {agent_id, pid}, identity}
      :busy -> {:error, :busy}
      _ -> {:error, :not_running}
    end
  end

  def list_threads(agent_id), do: request(agent_id, :list_threads, [])
  def start_thread(agent_id), do: request(agent_id, :start_thread, [])
  def read_thread(agent_id, thread_id), do: request(agent_id, :read_thread, [thread_id])
  def resume_thread(agent_id, thread_id), do: request(agent_id, :resume_thread, [thread_id])

  def recover_turn(target, thread_id, turn_id),
    do: request(target, :recover_turn, [thread_id, turn_id])

  def start_turn(agent_id, thread_id, text), do: request(agent_id, :start_turn, [thread_id, text])

  def steer_turn(agent_id, thread_id, turn_id, text),
    do: request(agent_id, :steer_turn, [thread_id, turn_id, text])

  def interrupt_turn(agent_id, thread_id, turn_id),
    do: request(agent_id, :interrupt_turn, [thread_id, turn_id])

  # Adapters bound every call with their own timeout; an adapter (or a busy
  # Runner) must never take the caller — e.g. a LiveView — down with it.
  defp request({agent_id, adapter}, fun, args) when is_pid(adapter),
    do: request(agent_id, fun, args, adapter)

  defp request(agent_id, fun, args), do: request(agent_id, fun, args, nil)

  defp request(agent_id, fun, args, expected) do
    with pid when is_pid(pid) <- Runner.whereis(agent_id),
         {module, adapter} <- safe(fn -> Runner.adapter_ref(pid) end, :busy),
         true <- is_nil(expected) or expected == adapter do
      safe(fn -> apply(module, fun, [adapter | args]) end, &{:error, {:adapter_exit, &1}})
    else
      :busy -> {:error, :busy}
      _ -> {:error, :not_running}
    end
  end

  defp safe(fun, fallback) do
    fun.()
  catch
    :exit, reason -> if is_function(fallback, 1), do: fallback.(reason), else: fallback
  end

  defp ensure_runner(agent_id) do
    case DynamicSupervisor.start_child(SynapsisLocalAgents.RunnerSupervisor, {Runner, agent_id}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {:error, {:runner_start_failed, reason}}
      :ignore -> {:error, {:runner_start_failed, :ignore}}
    end
  end
end
