defmodule Synapsis.AutomationDelivery do
  @moduledoc """
  Reconcile chat deliveries on a page of terminal runs without changing
  execution history. Completion commits atomically with the source message.
  A queued acknowledgement can therefore become delivered after the run ends.
  """

  alias Synapsis.AutomationMonitor
  alias Synapsis.Session.PendingInputStore

  @prefix "coord/agent_run_deliveries/"

  @doc "Index the initial delivery observation in the same write as its event."
  def observation_entries(%{
        event_type: "automation.delivery",
        work_id: id,
        payload: %{"mode" => mode} = payload
      })
      when is_binary(id) and mode in ["announce", "on_change"] do
    [{@prefix <> id, Map.take(payload, ~w(source_session_id status message_id))}]
  end

  def observation_entries(_), do: []

  @doc "Read the original session's durable acknowledgement of one assistant announcement."
  def announcement(source, id) do
    with {:ok, read} <- announcement_reader(source), do: read.(id)
  end

  @doc "Read many delivery IDs from one snapshot. Recheck missing receipts before attempting delivery."
  def announcement_reader(source) do
    deadline = System.monotonic_time(:millisecond) + 5_000

    with {:ok, receipts} <- receipts(source, %{}, deadline) do
      {:ok,
       fn id ->
         case Map.get(receipts, "#{source}/#{id}/announce") do
           nil -> :not_found
           receipt -> outcome(receipt)
         end
       end}
    end
  end

  def project_page(runs, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    runs
    |> Enum.reduce_while({[], %{}}, fn run, {acc, sources} ->
      case project(run, sources, deadline) do
        {:ok, projected, sources} -> {:cont, {[projected | acc], sources}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:error, _} = error -> error
      {runs, _sources} -> {:ok, Enum.reverse(runs)}
    end
  end

  defp project(
         %{
           id: id,
           status: status,
           metadata: %{
             "automation_delivery" =>
               %{"mode" => mode, "status" => "pending", "source_session_id" => source} =
                 delivery
           }
         } = run,
         sources,
         deadline
       )
       when is_binary(id) and (is_binary(source) or is_nil(source)) and
              ((mode == "announce" and status == "completed") or
                 (mode == "on_change" and
                    status in ["completed", "failed", "timed_out", "interrupted"])) do
    receipt_id = "#{source}/#{AutomationMonitor.announcement_id(run)}/announce"

    with {:ok, receipts} <- receipts(source, sources, deadline),
         {:ok, status} <- delivery_status(receipts, receipt_id, mode, source, id, deadline) do
      updated = Map.merge(delivery, status)

      {:ok, put_in(run.metadata["automation_delivery"], updated),
       Map.put(sources, source, receipts)}
    end
  end

  defp project(run, sources, _deadline), do: {:ok, run, sources}

  defp receipts(source, sources, _) when is_map_key(sources, source),
    do: {:ok, Map.fetch!(sources, source)}

  defp receipts(source, _sources, deadline) do
    with {:ok, ^source} when is_binary(source) <- Ecto.UUID.cast(source),
         {:ok, inputs} <- PendingInputStore.list_result(source, deadline: deadline) do
      receipts =
        for %{kind: "assistant_completion", session_id: ^source} = input <- inputs,
            into: %{},
            do: {input.delivery_id, input}

      {:ok, receipts}
    else
      :error -> {:ok, %{}}
      {:ok, _noncanonical} -> {:ok, %{}}
      {:error, _} = error -> error
    end
  end

  defp delivery_status(receipts, receipt_id, mode, source, id, deadline) do
    case Map.get(receipts, receipt_id) do
      nil -> unconfirmed(source, id, mode, receipt_id, deadline)
      receipt -> outcome(receipt)
    end
  end

  defp outcome(%{status: "consumed", completion_offset: offset, id: message_id})
       when is_integer(offset) and offset >= 0 and is_binary(message_id),
       do: {:ok, %{"status" => "delivered", "message_id" => message_id}}

  defp outcome(%{status: "queued", id: message_id}),
    do: {:ok, %{"status" => "deferred", "message_id" => message_id}}

  # An interrupted owner may have committed, so do not infer failure or retry.
  defp outcome(%{}), do: {:ok, %{"status" => "unknown_outcome"}}

  defp unconfirmed(source, id, mode, receipt_id, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      case Concord.Turso.get(@prefix <> id, timeout: remaining) do
        {:ok, %{"source_session_id" => ^source, "status" => status} = observation}
        when status in ["delivered", "unavailable", "unknown_outcome"] ->
          {:ok, Map.take(observation, ~w(status message_id))}

        {:error, :not_found} when mode == "on_change" ->
          AutomationMonitor.unobserved_status(receipt_id, deadline)

        {:error, :not_found} ->
          {:ok, %{"status" => "unknown_outcome"}}

        {:ok, _} ->
          {:ok, %{"status" => "unknown_outcome"}}

        {:error, _} = error ->
          error
      end
    else
      {:error, :timeout}
    end
  end
end
