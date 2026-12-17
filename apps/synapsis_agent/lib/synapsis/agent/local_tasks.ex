defmodule Synapsis.Agent.LocalTasks do
  @moduledoc """
  Direct development tasks in a new thread on an already running local agent.

  A supervised observer outlives the initiating tool call and owns one receipt.
  It never restarts the external work. Only an exact terminal event confirms an
  outcome. The original session serializes announcements with its normal turns.
  """

  require Logger

  alias Synapsis.{AutomationDelivery, LocalAgentConfigs, Sessions}
  alias Synapsis.Session.LocalTaskStore, as: Store
  alias SynapsisLocalAgents, as: Local
  alias SynapsisLocalAgents.Event

  @registry Synapsis.Agent.RunRegistry
  @active ~w(starting running recovery_required)
  @terminal ~w(completed interrupted failed)
  @start_wait_ms 2_000
  @observation_ms :timer.hours(1)
  @summary_bytes 4_096

  def agents do
    agents =
      LocalAgentConfigs.list()
      |> Stream.filter(&match?({:ok, _}, Local.pin(&1.id)))
      |> Enum.take(51)

    {:ok,
     %{
       "agents" =>
         for(
           a <- Enum.take(agents, 50),
           do: %{"agent_id" => a.id, "name" => a.name, "kind" => a.kind}
         ),
       "truncated" => length(agents) > 50
     }}
  end

  def start(session, agent_id, prompt, invocation) do
    id = task_id(session, invocation)

    case existing_task(session, id, agent_id) do
      {:error, :not_found} -> submit(session, id, agent_id, prompt)
      result -> result
    end
  end

  def status(session, id) do
    with {:ok, task} <- Store.fetch(session, id), do: {:ok, detail(session, task)}
  end

  def recent(session) do
    with {:ok, tasks, more} <- Store.recent(session, 10) do
      entries = Enum.map(tasks, fn task -> observed(session, task) |> Map.delete("summary") end)
      {:ok, %{"tasks" => entries, "truncated" => more}}
    end
  end

  def interrupt(session, id) do
    with {:ok, task} <- status(session, id) do
      case task do
        %{"status" => state, "thread_id" => thread, "turn_id" => turn}
        when state in ["running", "recovery_required"] ->
          with [{_, target}] <- owner(session, id),
               :ok <- Local.interrupt_turn(target, thread, turn) do
            {:ok, Map.put(task, "interrupt_requested", true)}
          else
            _ -> {:error, :unknown_outcome}
          end

        _ ->
          {:ok, Map.put(task, "interrupt_requested", false)}
      end
    end
  end

  defp existing_task(session, id, agent_id) do
    case Store.fetch(session, id) do
      {:ok, %{"agent_id" => ^agent_id} = task} -> {:ok, detail(session, task)}
      {:ok, _} -> {:error, :conflict}
      error -> error
    end
  end

  defp submit(session, id, agent_id, prompt) do
    with %{name: name, kind: kind} <- LocalAgentConfigs.get(agent_id),
         {:ok, target} <- Local.pin(agent_id) do
      task = %{
        "task_id" => id,
        "agent_id" => agent_id,
        "agent_name" => name,
        "kind" => kind,
        "status" => "starting",
        "created_at" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      case Store.reserve(session, task) do
        :ok -> launch(session, task, target, prompt)
        {:error, :conflict} -> existing_task(session, id, agent_id)
        error -> error
      end
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp launch(session, task, target, prompt) do
    # A late reply must not land in the caller's mailbox after it got a receipt.
    reply_to = Process.alias()

    case Task.Supervisor.start_child(Synapsis.Tool.TaskSupervisor, fn ->
           run(session, task, target, prompt, reply_to)
         end) do
      {:ok, pid} ->
        monitor = Process.monitor(pid)

        result =
          receive do
            {^reply_to, result} -> result
            {:DOWN, ^monitor, :process, ^pid, _} -> :check_receipt
          after
            @start_wait_ms -> :check_receipt
          end

        Process.unalias(reply_to)
        Process.demonitor(monitor, [:flush])
        if result == :check_receipt, do: status(session, task["task_id"]), else: result

      {:error, _} ->
        Process.unalias(reply_to)
        finish(session, task, "failed", "observer_unavailable")
    end
  end

  defp run(session, task, {agent_id, adapter} = target, prompt, reply_to) do
    {:ok, _} = Registry.register(@registry, {__MODULE__, session, task["task_id"]}, target)
    monitor = Process.monitor(adapter)
    :ok = Local.subscribe(agent_id)

    with {:ok, %{id: thread}} when is_binary(thread) and thread != "" <-
           Local.start_thread(target),
         {:ok, prepared} <- save(session, task, %{"thread_id" => thread}) do
      case Local.start_turn(target, thread, prompt) do
        {:ok, %{turn_id: turn}} when is_binary(turn) and turn != "" ->
          case save(session, prepared, %{"status" => "running", "turn_id" => turn}) do
            {:ok, active} ->
              send(reply_to, {reply_to, {:ok, active}})
              Process.send_after(self(), :observation_expired, @observation_ms)
              observe(session, active, monitor, nil)

            {:error, _} ->
              send(reply_to, {reply_to, {:error, :unknown_outcome}})
          end

        _ ->
          send(
            reply_to,
            {reply_to, finish(session, prepared, "unknown_outcome", "turn_unconfirmed")}
          )
      end
    else
      _ -> send(reply_to, {reply_to, finish(session, task, "failed", "thread_unavailable")})
    end
  end

  defp observe(session, task, monitor, output) do
    %{"agent_id" => agent, "thread_id" => thread, "turn_id" => turn} = task

    receive do
      {:local_agent_event, %Event{agent_id: ^agent, thread_id: ^thread, turn_id: ^turn} = event} ->
        case event do
          %Event{type: :item_completed, data: %{item: %{type: "agentMessage", text: text} = item}}
          when is_binary(text) and text != "" and
                 (not is_map_key(item, :phase) or item.phase in [nil, "final_answer"]) ->
            observe(session, task, monitor, bounded(text))

          %Event{type: :turn_completed, data: %{status: status}} when status in @terminal ->
            finish(session, task, status, nil, output)

          %Event{type: :turn_recovery_required} ->
            with {:ok, pending} <- save(session, task, %{"status" => "recovery_required"}) do
              observe(session, pending, monitor, nil)
            end

          _ ->
            observe(session, task, monitor, output)
        end

      {:DOWN, ^monitor, :process, _, _} ->
        finish(session, task, "unknown_outcome", "adapter_stopped")

      :observation_expired ->
        finish(session, task, "unknown_outcome", "observation_timeout")

      {:local_agent_event, _} ->
        observe(session, task, monitor, output)
    end
  end

  defp finish(session, task, status, reason, output \\ nil) do
    result = %{"status" => status}
    result = if reason, do: Map.put(result, "reason", reason), else: result
    result = if output && status == "completed", do: Map.merge(result, output), else: result

    with {:ok, final} <- save(session, task, result) do
      heading = "#{final["agent_name"]} · local task #{final["task_id"]} · #{status}"
      summary = if final["truncated"], do: final["summary"] <> "…", else: final["summary"]
      text = Enum.join(Enum.reject([heading, summary || reason], &is_nil/1), "\n\n")

      case Sessions.append_automation_result(session, text,
             run_id: final["task_id"],
             timeout: 5_000
           ) do
        {:ok, _} ->
          :ok

        {:error, _} ->
          Logger.warning("local_task_announcement_unconfirmed",
            session_id: session,
            task_id: final["task_id"]
          )
      end

      {:ok, final}
    end
  end

  defp save(session, task, attrs) do
    next = Map.merge(task, attrs)

    case Store.update(session, task, next) do
      :ok ->
        {:ok, next}

      {:error, :unknown_outcome} = error ->
        Logger.warning("local_task_receipt_unconfirmed",
          session_id: session,
          task_id: task["task_id"]
        )

        error

      {:error, :conflict} = error ->
        error
    end
  end

  defp detail(session, %{"status" => status} = task) when status in @active,
    do: observed(session, task)

  defp detail(session, task) do
    delivery =
      case AutomationDelivery.announcement(session, task["task_id"]) do
        {:ok, receipt} -> receipt
        _ -> %{"status" => "unknown_outcome"}
      end

    Map.put(task, "delivery", delivery)
  end

  defp observed(session, %{"status" => status} = task) when status in @active do
    case owner(session, task["task_id"]) do
      [{pid, _}] when is_pid(pid) -> task
      [] -> Map.merge(task, %{"status" => "unknown_outcome", "reason" => "observer_lost"})
    end
  end

  defp observed(_session, task), do: task

  defp owner(session, id), do: Registry.lookup(@registry, {__MODULE__, session, id})

  defp bounded(text) when byte_size(text) <= @summary_bytes,
    do: %{"summary" => text, "truncated" => false}

  defp bounded(text) do
    prefix = binary_part(text, 0, @summary_bytes)

    valid =
      case :unicode.characters_to_binary(prefix) do
        value when is_binary(value) -> value
        {_, value, _} -> value
      end

    %{"summary" => valid, "truncated" => true}
  end

  defp task_id(session, invocation) do
    <<prefix::48, _::4, middle::12, _::2, rest::62, _::binary>> =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({__MODULE__, session, invocation}, [:deterministic])
      )

    Ecto.UUID.load!(<<prefix::48, 8::4, middle::12, 2::2, rest::62>>)
  end
end
