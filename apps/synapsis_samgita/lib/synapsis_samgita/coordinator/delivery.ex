defmodule SynapsisSamgita.Coordinator.Delivery do
  @moduledoc """
  Acknowledge Issue dispatch separately from the task's execution and review.
  A report's original operation, fence, version and decision survive reconnect.
  """
  alias Synapsis.Samgita.{Coordination, Inbox}

  @note "Issue assigned. Execution and human review are pending."

  def complete(entry, conn, api) do
    with {:ok, receipt} <- reserve(entry, conn, api),
         :ok <- confirm(entry, receipt, conn, api),
         {:ok, _} <-
           Inbox.mark_processed(
             entry["event_id"],
             @note,
             receipt["decision_id"],
             entry["device_id"]
           ),
         {:ok, _} <-
           Coordination.owned(entry["id"], entry["owner_token"], fn current ->
             {:ok, put_in(current, ["delivery", "status"], "confirmed")}
           end) do
      :ok
    end
  end

  defp reserve(%{"delivery" => %{} = receipt}, _, _), do: {:ok, receipt}

  defp reserve(entry, conn, api) do
    with {:ok, delivery} <- api.find_delivery(conn, entry["project_id"], entry["event_id"]),
         true <-
           delivery["event_id"] == entry["event_id"] and delivery["agent_id"] == conn.agent_id,
         true <- delivery["state"] in ["accepted", "reconciling"] do
      receipt = %{
        "command_id" => Ecto.UUID.generate(),
        "decision_id" => Ecto.UUID.generate(),
        "status" => "requested",
        "request" => Map.take(delivery, ~w(id operation_id fence version))
      }

      with {:ok, current} <-
             Coordination.owned(entry["id"], entry["owner_token"], fn current ->
               {:ok, Map.put_new(current, "delivery", receipt)}
             end),
           do: {:ok, current["delivery"]}
    else
      false -> {:error, :delivery_not_ready}
      error -> error
    end
  end

  defp confirm(_, %{"status" => "confirmed"}, _, _), do: :ok

  defp confirm(entry, receipt, conn, api) do
    original = receipt["request"]
    project = entry["project_id"]

    with {:ok, delivery} <- api.get_delivery(conn, project, original["id"]),
         true <-
           delivery["event_id"] == entry["event_id"] and
             delivery["agent_id"] == conn.agent_id and
             delivery["operation_id"] == original["operation_id"] do
      cond do
        Enum.any?(delivery["acknowledgements"] || [], fn ack ->
          ack["decision_id"] == receipt["decision_id"] and ack["processing_status"] == "completed"
        end) ->
          :ok

        delivery["state"] in ["accepted", "reconciling"] and
            original == Map.take(delivery, Map.keys(original)) ->
          with {:ok, %{"state" => "completed"}} <-
                 api.report_delivery(
                   conn,
                   project,
                   original,
                   receipt["decision_id"],
                   "completed",
                   %{"summary" => @note},
                   command_id: receipt["command_id"]
                 ) do
            :ok
          else
            _ -> {:error, :delivery_report_unconfirmed}
          end

        true ->
          {:error, :delivery_receipt_changed}
      end
    else
      false -> {:error, :delivery_receipt_changed}
      error -> error
    end
  end
end
