defmodule SynapsisSamgita.Execution.Receipts do
  @moduledoc "Read committed Samgita command events without replaying their operations."
  alias SynapsisSamgita.API

  @commands %{
    "session_requested" => {"session", "session.recorded"},
    "claim_requested" => {"claim", "attempt.claimed"},
    "start_requested" => {"start", "attempt.started"},
    "progress_requested" => {"progress", "attempt.progress"},
    "renew_requested" => {"renew", "attempt.renewed"},
    "report_requested" => {"report", "attempt.reported"}
  }

  def observe(conn, entry, api \\ API)

  def observe(conn, %{"phase" => "recovery_required"} = entry, api) do
    with {name, type} <- Map.get(@commands, interrupted_phase(entry)),
         command when is_binary(command) <- command_id(entry, name) do
      result =
        find(
          conn,
          entry["project_id"],
          fn event ->
            event["command_id"] == command and event["type"] == type and
              event["actor"] == "agent:" <> conn.agent_id and
              event["project_id"] == entry["project_id"] and
              matches_resource?(event, name, entry) and matches_outcome?(event, name, entry)
          end,
          api
        )

      case result do
        {:ok, event} ->
          %{
            operation: name,
            status: :observed,
            attempt_id: if(name != "session", do: event["resource_id"])
          }

        {:error, :receipt_not_observed} ->
          %{operation: name, status: :unconfirmed, attempt_id: entry["attempt_id"]}
      end
    else
      _ -> nil
    end
  end

  def observe(_conn, _entry, _api), do: nil

  defp matches_outcome?(event, "report", %{"pilot_source_id" => _} = entry),
    do: event["data"]["state"] == entry["outcome"]

  defp matches_outcome?(_, _, _), do: true

  defp interrupted_phase(%{"recovery_from" => phase}) when is_binary(phase), do: phase

  # Older journals have a report envelope or the session acknowledged just before claim.
  defp interrupted_phase(%{"report" => %{"command_id" => _}}), do: "report_requested"

  defp interrupted_phase(
         %{"session_id" => session, "last_error" => "execution_outcome_unconfirmed"} = entry
       )
       when is_binary(session) do
    if is_nil(entry["attempt_id"]), do: "claim_requested"
  end

  defp interrupted_phase(_entry), do: nil

  defp command_id(entry, "renew"), do: entry["renew_command_id"]
  defp command_id(entry, name), do: get_in(entry, ["commands", name])

  defp matches_resource?(
         %{"resource_type" => "execution_session", "resource_id" => id},
         "session",
         entry
       ),
       do: is_binary(id) and entry["session_id"] in [nil, id]

  defp matches_resource?(
         %{"resource_type" => "attempt", "resource_id" => id, "data" => %{"task_id" => task}},
         name,
         entry
       ),
       do:
         is_binary(id) and task == entry["task_id"] and
           (entry["attempt_id"] == id or
              (name == "claim" and is_nil(entry["attempt_id"])))

  defp matches_resource?(_, _, _), do: false

  def find(conn, project_id, predicate, api \\ API) do
    page(api, conn, project_id, predicate, 0, System.monotonic_time(:millisecond) + 20_000)
  end

  defp page(api, conn, project_id, predicate, after_sequence, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0,
         {:ok, events} when is_list(events) <-
           api.list_events(
             Map.put(conn, :receive_timeout, min(remaining, 10_000)),
             project_id,
             after_sequence
           ) do
      case Enum.find(events, predicate) do
        %{} = event ->
          {:ok, event}

        nil ->
          next_sequence =
            events
            |> Enum.map(& &1["sequence"])
            |> Enum.filter(&is_integer/1)
            |> Enum.max(fn -> after_sequence end)

          if length(events) == 100 and next_sequence > after_sequence,
            do: page(api, conn, project_id, predicate, next_sequence, deadline),
            else: {:error, :receipt_not_observed}
      end
    else
      _ -> {:error, :receipt_not_observed}
    end
  end
end
