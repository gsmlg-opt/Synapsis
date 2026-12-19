defmodule Synapsis.Agent.LocalTaskRecovery do
  @moduledoc """
  Reconcile indexed turns and undelivered answers at boot and on agent readiness.
  One scan runs at a time. Readiness during a scan schedules another pass for
  those agents, including entries already visited while they were offline.
  """
  use GenServer
  require Logger

  alias Synapsis.Agent.LocalTasks
  alias Synapsis.Session.LocalTaskStore
  alias SynapsisLocalAgents.Event

  @supervisor Synapsis.Tool.TaskSupervisor
  @retry_ms 1_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    :ok = SynapsisLocalAgents.subscribe_all()
    {:ok, run(%{task: nil, pending: :all, retry: nil, delay: @retry_ms})}
  end

  @impl true
  def handle_info(
        {:local_agent_event, %Event{type: :status, agent_id: id, data: %{state: :running}}},
        state
      ) do
    {:noreply, enqueue(state, MapSet.new([id]))}
  end

  def handle_info({ref, retry}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> Map.put(:task, nil) |> schedule(retry) |> run()}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: %{ref: ref}} = state) do
    Logger.warning("local_task_recovery_scan_stopped")
    {:noreply, state |> Map.put(:task, nil) |> schedule(:all) |> run()}
  end

  def handle_info(:retry, state), do: {:noreply, enqueue(%{state | retry: nil}, state.retry)}
  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, %{task: %Task{} = task}), do: Task.shutdown(task, :brutal_kill)
  def terminate(_, _), do: :ok

  defp enqueue(state, agents), do: run(%{state | pending: union(state.pending, agents)})

  defp union(:all, _), do: :all
  defp union(_, :all), do: :all
  defp union(left, right), do: MapSet.union(left, right)

  defp run(%{task: nil, pending: agents} = state) do
    if agents == :all or MapSet.size(agents) > 0 do
      task = Task.Supervisor.async_nolink(@supervisor, fn -> scan(agents, nil, MapSet.new()) end)
      %{state | task: task, pending: MapSet.new()}
    else
      state
    end
  end

  defp run(state), do: state

  defp schedule(state, agents) do
    cond do
      state.retry != nil ->
        %{state | retry: union(state.retry, agents)}

      agents != :all and MapSet.size(agents) == 0 ->
        %{state | delay: @retry_ms}

      true ->
        Process.send_after(self(), :retry, state.delay)
        %{state | retry: agents, delay: min(state.delay * 2, 30_000)}
    end
  end

  defp scan(agents, cursor, retry) do
    case LocalTaskStore.pending_page(cursor) do
      {:ok, refs, next} ->
        selected =
          for {_, _, agent} = ref <- refs,
              agents == :all or MapSet.member?(agents, agent),
              do: ref

        retry =
          @supervisor
          |> Task.Supervisor.async_stream_nolink(selected, &check/1,
            max_concurrency: 3,
            timeout: 50_000,
            on_timeout: :kill_task
          )
          |> Enum.reduce(retry, fn
            {:ok, :ok}, acc -> acc
            {:ok, {:retry, agent}}, acc -> union(acc, MapSet.new([agent]))
            {:exit, _}, acc -> union(acc, agents)
          end)

        if next, do: scan(agents, next, retry), else: retry

      {:error, _} ->
        Logger.warning("local_task_recovery_index_unavailable")
        union(retry, agents)
    end
  end

  defp check({session, task, agent}) do
    case LocalTasks.recover_pending(session, task) do
      {:error, reason} when reason in [:checking, :busy, :timeout, :not_ready, :unavailable] ->
        {:retry, agent}

      _ ->
        :ok
    end
  end
end
