defmodule Synapsis.AgentRun.Store do
  @moduledoc """
  Atomic storage of node-local run projections and serialized critical facts.

  The agent layer owns validation and reduction. This module fences expected
  snapshots and commits their projection, event and indexes in one transaction.
  """

  alias Synapsis.AgentRun

  @runs "coord/agent_runs/"
  @events "coord/agent_run_events/"
  @event_ids "coord/agent_run_event_ids/"
  @idempotency "coord/agent_run_idempotency/"
  @task_results "coord/automation_task_results/"
  @timeout 5_000

  def fetch(id) do
    with {:ok, raw} <- read(@runs <> id), do: {:ok, AgentRun.from_store(raw)}
  end

  @doc "Read one run within the caller's absolute monotonic deadline."
  def fetch_until(id, deadline) do
    case read_until(@runs <> id, deadline) do
      {:ok, raw} when is_map(raw) -> {:ok, AgentRun.from_store(raw)}
      {:ok, _} -> {:error, :invalid_projection}
      result -> result
    end
  end

  @doc "Read the last committed successful result for this task and executing Agent."
  def task_result(run, deadline) do
    with {:ok, key} <- task_key(run),
         {:ok, id} <- read_until(key, deadline) do
      task_result_for(key, id, run.id, deadline)
    end
  end

  # A missing pointer is a first run. A pointer whose run cannot be verified
  # is an unavailable observation, even when the projection has disappeared.
  defp task_result_for(key, id, current_id, deadline) do
    with true <- is_binary(id) and id != current_id and Ecto.UUID.cast(id) == {:ok, id},
         {:ok, %{id: ^id} = previous} <- fetch_until(id, deadline),
         {:ok, ^key} <- task_key(previous),
         true <- successful_result?(previous) do
      {:ok, previous}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_task_result}
    end
  end

  defp read_until(key, deadline) do
    with {:ok, timeout} <- read_budget(deadline),
         {:ok, value} <- adapter().get(key, timeout: timeout),
         {:ok, _} <- read_budget(deadline) do
      {:ok, Concord.Compression.decompress(value)}
    else
      {:error, :not_found} -> :not_found
      result -> result
    end
  end

  @doc "Read a source-qualified terminal history page in finished-time/UUID order."
  def history_page(requester, source, id, anchor, limit, deadline),
    do: Synapsis.AgentRun.History.page(adapter(), requester, source, id, anchor, limit, deadline)

  defp read_budget(deadline) do
    case min(deadline - System.monotonic_time(:millisecond), @timeout) do
      remaining when remaining > 0 -> {:ok, remaining}
      _ -> {:error, :timeout}
    end
  end

  def fetch_by_idempotency(key) do
    with {:ok, index} <- read(@idempotency <> key) do
      case Map.get(index, "run_id") || Map.get(index, :run_id) do
        id when is_binary(id) ->
          case fetch(id) do
            :not_found -> {:error, :incomplete_idempotency}
            result -> result
          end

        _ ->
          {:error, :incomplete_idempotency}
      end
    end
  end

  def list do
    with {:ok, pairs} <- scan(@runs) do
      {:ok, Enum.map(pairs, fn {_key, value} -> AgentRun.from_store(value) end)}
    end
  end

  def list_events(run_id) do
    with {:ok, pairs} <- scan(@events <> run_id <> "/") do
      {:ok, pairs |> Enum.map(&elem(&1, 1)) |> Enum.sort_by(& &1["sequence"])}
    end
  end

  def event_index(id), do: read(@event_ids <> id)

  # Legacy indexes have no commit revision. They cannot prove that their
  # independently written projection committed, so require reconciliation.
  def fetch_event(id) do
    with {:ok, index} <- event_index(id) do
      case index do
        %{"run_id" => run_id, "sequence" => seq, "type" => type, "revision" => revision}
        when is_integer(revision) and revision > 0 ->
          with {:ok, body} <- read(event_key(run_id, seq, id)),
               {:ok, run} <- fetch(run_id) do
            if body["event_id"] == id and body["run_id"] == run_id and
                 body["sequence"] == seq and body["type"] == type and
                 run.revision >= revision and run.last_event_sequence >= seq do
              {:ok, body, run}
            else
              {:error, :incomplete_event}
            end
          else
            :not_found -> {:error, :incomplete_event}
            {:error, _} = error -> error
          end

        _ ->
          {:error, :incomplete_event}
      end
    end
  end

  def create(%AgentRun{} = run, body) do
    {compares, puts} = event_operations(run, body)
    {index_compares, index_puts} = idempotency_operations(run)

    spec = %{
      compare: [{:exists, @runs <> run.id, :==, false}] ++ compares ++ index_compares,
      success:
        [{:put, @runs <> run.id, AgentRun.to_store_map(run), %{}}] ++
          puts ++ index_puts ++ Synapsis.AgentRun.History.operations(nil, run),
      failure: []
    }

    case adapter().txn(spec, timeout: @timeout) do
      {:ok, %{succeeded: true}} -> {:ok, run, :committed}
      {:ok, %{succeeded: false}} -> existing_creation(run)
      {:error, _} = error -> reconcile(body, error)
    end
  end

  def commit(%AgentRun{} = expected, %AgentRun{} = proposed, body, monitor \\ nil) do
    case committed(body) do
      :not_found -> commit_new(expected, proposed, body, monitor, 5)
      result -> result
    end
  end

  # Compatibility entry point: a raw snapshot can acknowledge identical durable
  # state, but cannot create or change lifecycle state without a critical fact.
  def persist(%AgentRun{} = run) do
    case fetch(run.id) do
      {:ok, ^run} -> {:ok, run}
      {:error, _} = error -> error
      _ -> {:error, :lifecycle_event_required}
    end
  end

  defp commit_new(expected, proposed, body, monitor, attempts) do
    with {:ok, raw} <- read(@runs <> expected.id),
         true <- AgentRun.from_store(raw) == expected,
         :ok <- check_history(expected),
         :not_found <- read(event_key(body)),
         {:ok, projection, checks, updates} <-
           Synapsis.AutomationMonitor.prepare(adapter(), proposed, monitor) do
      {compares, puts} = event_operations(projection, body)

      spec = %{
        compare: [{:value, @runs <> expected.id, :==, raw} | compares] ++ checks,
        success:
          [{:put, @runs <> expected.id, AgentRun.to_store_map(projection), %{}} | puts] ++
            Synapsis.AgentRun.History.operations(expected, projection) ++
            task_result_operations(expected, projection) ++ updates,
        failure: []
      }

      case adapter().txn(spec, timeout: @timeout) do
        {:ok, %{succeeded: true}} ->
          {:ok, projection, :committed}

        # A different run of this monitor may have advanced its checkpoint.
        # Recheck the run and event fences before recomputing the decision.
        {:ok, %{succeeded: false}} when monitor != nil and attempts > 1 ->
          commit_new(expected, proposed, body, monitor, attempts - 1)

        {:ok, %{succeeded: false}} ->
          reconcile(body, {:error, :stale_run})

        {:error, _} = error ->
          reconcile(body, error)
      end
    else
      false -> reconcile(body, {:error, :stale_run})
      :not_found -> {:error, :not_found}
      {:ok, _existing_event} -> reconcile(body, {:error, :incomplete_event})
      {:error, _} = error -> reconcile(body, error)
    end
  end

  # Only the transition into completed advances the pointer. A later receipt
  # or reconciliation of an older run must not rewind the task.
  defp task_result_operations(previous, %{status: "completed"} = run)
       when previous.status != "completed" do
    with {:ok, key} <- task_key(run), true <- successful_result?(run) do
      [{:put, key, run.id, %{}}]
    else
      _ -> []
    end
  end

  defp task_result_operations(_, _), do: []

  defp successful_result?(%{
         status: "completed",
         finished_at: %DateTime{},
         summary: text,
         metadata: metadata
       })
       when is_binary(text) do
    completion = metadata["automation_completion_status"]

    confirmed? =
      completion == "succeeded" or
        (is_nil(completion) and not match?(%{"mode" => "webhook"}, metadata["delivery"]))

    confirmed? and String.valid?(text) and String.trim_leading(text) != ""
  end

  defp successful_result?(_), do: false

  defp task_key(
         %{
           kind: kind,
           routine_id: id,
           capability_snapshot: %{"agent_id" => agent},
           metadata: %{
             "automation_contract_version" => 1,
             "session_target" => "task",
             "task_memory_id" => memory,
             "automation_ref" => %{"source" => source, "id" => id}
           }
         } = run
       )
       when kind in ["schedule", "heartbeat"] and source in ["routine", "heartbeat"] do
    if Enum.all?([id, agent, memory], &(is_binary(&1) and Ecto.UUID.cast(&1) == {:ok, &1})) do
      scope =
        {source, id, memory, kind, agent, run.assistant_name, run.metadata["automation_origin"],
         run.prompt}

      {:ok,
       @task_results <>
         Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(scope, [:deterministic])))}
    else
      {:error, :invalid_task_context}
    end
  end

  defp task_key(_), do: {:error, :invalid_task_context}

  # Before this boundary became atomic, a crash could leave a future event
  # without advancing the projection. A fresh event ID must not bypass that
  # unresolved fact. New writers are fenced by the snapshot comparison below.
  defp check_history(expected) do
    with {:ok, events} <- list_events(expected.id) do
      if Enum.any?(events, &(&1["sequence"] > expected.last_event_sequence)) do
        case fetch(expected.id) do
          {:ok, ^expected} -> {:error, :incomplete_event}
          {:ok, _newer} -> {:error, :stale_run}
          :not_found -> {:error, :not_found}
          {:error, _} = error -> error
        end
      else
        :ok
      end
    end
  end

  defp committed(body) do
    case fetch_event(body["event_id"]) do
      {:ok, ^body, run} -> {:ok, run, :duplicate}
      {:ok, _other, _run} -> {:error, :event_id_conflict}
      result -> result
    end
  end

  defp reconcile(body, error) do
    case committed(body) do
      :not_found -> error
      result -> result
    end
  end

  defp existing_creation(%AgentRun{idempotency_key: key}) when is_binary(key) and key != "" do
    case fetch_by_idempotency(key) do
      {:ok, run} -> {:ok, run, :duplicate}
      :not_found -> {:error, :already_exists}
      {:error, _} = error -> error
    end
  end

  defp existing_creation(_), do: {:error, :already_exists}

  defp event_operations(run, body) do
    event_key = event_key(body)
    id_key = @event_ids <> body["event_id"]
    index = Map.take(body, ~w(run_id sequence type)) |> Map.put("revision", run.revision)

    {[
       {:exists, event_key, :==, false},
       {:exists, id_key, :==, false}
     ], [{:put, event_key, body, %{}}, {:put, id_key, index, %{}}]}
  end

  defp idempotency_operations(%AgentRun{idempotency_key: key, id: id})
       when is_binary(key) and key != "" do
    key = @idempotency <> key
    {[{:exists, key, :==, false}], [{:put, key, %{"run_id" => id}, %{}}]}
  end

  defp idempotency_operations(_), do: {[], []}

  defp event_key(body), do: event_key(body["run_id"], body["sequence"], body["event_id"])

  defp event_key(run_id, sequence, id) do
    @events <>
      run_id <> "/" <> String.pad_leading(Integer.to_string(sequence), 12, "0") <> "-" <> id
  end

  defp read(key) do
    case adapter().get(key, timeout: @timeout) do
      {:error, :not_found} -> :not_found
      {:ok, value} -> {:ok, Concord.Compression.decompress(value)}
      result -> result
    end
  end

  defp scan(prefix) do
    with {:ok, pairs} <- adapter().prefix_scan(prefix, timeout: @timeout) do
      # WORKAROUND(upstream): gsmlg-dev/concord#23 — prefix_scan skips decompression.
      {:ok, Enum.map(pairs, fn {key, value} -> {key, Concord.Compression.decompress(value)} end)}
    end
  end

  defp adapter, do: Application.get_env(:synapsis_data, :agent_run_store_adapter, Concord.Turso)
end
