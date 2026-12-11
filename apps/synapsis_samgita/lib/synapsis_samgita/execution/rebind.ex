defmodule SynapsisSamgita.Execution.Rebind do
  @moduledoc false
  alias Synapsis.Samgita.Executions
  alias SynapsisSamgita.API
  alias SynapsisSamgita.Execution.Receipts

  def eligible?(entry, %{
        state: :connected,
        device_id: id,
        agent_id: agent,
        connection_id: target,
        generation: generation
      })
      when is_map(entry) do
    entry["phase"] == "recovery_required" and entry["worker_released"] == true and
      entry["has_owner_proof"] == true and entry["device_id"] == id and
      is_binary(agent) and entry["agent_id"] in [nil, agent] and
      is_binary(target) and is_binary(entry["connection_id"]) and entry["connection_id"] != target and
      is_integer(generation) and generation > 0 and
      (is_nil(entry["connection_generation"]) or generation > entry["connection_generation"]) and
      is_binary(entry["session_id"]) and is_binary(entry["attempt_id"]) and
      is_integer(entry["attempt_version"]) and entry["attempt_version"] > 0 and
      entry["server_state"] in [nil, "leased", "running"] and
      (is_nil(entry["rebind"]) or
         match?(%{"status" => "confirmed", "proof_refreshed" => true}, entry["rebind"]))
  end

  def eligible?(_, _), do: false

  def run(entry, conn) do
    with true <- eligible?(Executions.public(entry), Map.put(conn, :state, :connected)),
         {:ok, proof} <- Executions.read_proof(entry),
         operation = %{
           "command_id" => Ecto.UUID.generate(),
           "status" => "requested",
           "expected_version" => entry["attempt_version"],
           "from_connection_id" => entry["connection_id"],
           "connection_id" => conn.connection_id,
           "generation" => conn.generation,
           "agent_id" => conn.agent_id
         },
         {:ok, reserved} <- Executions.update_recovery(entry, %{"rebind" => operation}) do
      result =
        API.rebind(
          conn,
          entry["project_id"],
          entry["attempt_id"],
          entry["attempt_version"],
          proof,
          command_id: operation["command_id"]
        )

      case result do
        {:ok, attempt} when is_map(attempt) ->
          if matches_attempt?(reserved, conn, attempt) do
            confirm(reserved, conn, attempt["version"], attempt["state"], attempt["fence"])
          else
            record_error(reserved, :rebind_uncertain)
          end

        {:error, %{status: status, code: code}}
        when status in 400..499 and
               code in ~w(invalid stale_version ownership_lost forbidden unauthorized not_found conflict invalid_transition execution_closed) ->
          record_error(reserved, :rebind_rejected)

        _ ->
          record_error(reserved, :rebind_uncertain)
      end
    else
      _ -> {:error, :rebind_unavailable}
    end
  end

  defp matches_attempt?(entry, conn, attempt) do
    attempt["id"] == entry["attempt_id"] and attempt["task_id"] == entry["task_id"] and
      attempt["project_id"] == entry["project_id"] and
      attempt["session_id"] == entry["session_id"] and
      attempt["agent_id"] == conn.agent_id and attempt["connection_id"] == conn.connection_id and
      attempt["connection_generation"] == conn.generation and
      attempt["state"] in ["leased", "running"] and
      attempt["version"] == entry["rebind"]["expected_version"] + 1 and
      is_integer(attempt["fence"]) and attempt["fence"] > 0
  end

  defp record_error(entry, reason) do
    status = if reason == :rebind_rejected, do: "rejected", else: "uncertain"

    case Executions.update_rebind(entry, %{"rebind" => Map.put(entry["rebind"], "status", status)}) do
      {:ok, _} -> {:error, reason}
      _ -> {:error, :rebind_uncertain}
    end
  end

  # Reading the exact old command event identifies its effect; the event has no
  # connection fields. Only the current-owner proof read establishes the target binding.
  def observe(entry, conn) do
    op = entry["rebind"]

    if op["connection_id"] == conn.connection_id and op["generation"] == conn.generation and
         op["agent_id"] == conn.agent_id do
      case op do
        %{"status" => status} when status in ["requested", "uncertain"] ->
          with {:ok, event} <-
                 Receipts.find(conn, entry["project_id"], &matches_event?(&1, entry, conn)),
               {:ok, encrypted} <- refreshed_proof(entry, conn),
               {:ok, saved} <-
                 store_confirmation(
                   entry,
                   event["after_state"]["version"],
                   event["after_state"]["state"],
                   event["data"]["fence"],
                   encrypted
                 ) do
            saved
          else
            _ -> entry
          end

        %{"status" => "confirmed", "proof_refreshed" => false} ->
          refresh(entry, conn)

        _ ->
          entry
      end
    else
      entry
    end
  end

  defp matches_event?(event, entry, conn) do
    op = entry["rebind"]

    event["command_id"] == op["command_id"] and event["project_id"] == entry["project_id"] and
      event["actor"] == "agent:" <> conn.agent_id and event["type"] == "attempt.rebound" and
      event["resource_type"] == "attempt" and event["resource_id"] == entry["attempt_id"] and
      get_in(event, ["data", "task_id"]) == entry["task_id"] and
      get_in(event, ["after_state", "state"]) in ["leased", "running"] and
      get_in(event, ["after_state", "version"]) == op["expected_version"] + 1 and
      is_integer(get_in(event, ["data", "fence"])) and event["data"]["fence"] > 0
  end

  defp confirm(entry, conn, version, state, fence) do
    case store_confirmation(entry, version, state, fence, nil) do
      {:ok, saved} -> {:ok, saved |> refresh(conn) |> Executions.public()}
      _ -> {:error, :rebind_uncertain}
    end
  end

  defp store_confirmation(entry, version, state, fence, encrypted) do
    op =
      Map.merge(entry["rebind"], %{
        "status" => "confirmed",
        "proof_refreshed" => is_binary(encrypted)
      })

    fields = %{
      "rebind" => op,
      "connection_id" => op["connection_id"],
      "connection_generation" => op["generation"],
      "agent_id" => op["agent_id"],
      "attempt_version" => version,
      "server_state" => state,
      "proof_current" => is_binary(encrypted),
      "fence" => fence
    }

    fields = if encrypted, do: Map.put(fields, "proof_encrypted", encrypted), else: fields
    Executions.update_rebind(entry, fields)
  end

  defp refresh(entry, conn) do
    with {:ok, encrypted} <- refreshed_proof(entry, conn),
         {:ok, saved} <-
           Executions.update_rebind(entry, %{
             "proof_encrypted" => encrypted,
             "proof_current" => true,
             "rebind" => Map.put(entry["rebind"], "proof_refreshed", true)
           }) do
      saved
    else
      _ -> entry
    end
  end

  defp refreshed_proof(entry, conn) do
    id = entry["attempt_id"]

    with {:ok, %{"attempt_id" => ^id, "proof" => proof}} when is_binary(proof) and proof != "" <-
           API.owner_proof(conn, entry["project_id"], id) do
      Executions.encrypted_proof(proof)
    else
      _ -> {:error, :proof_unavailable}
    end
  end
end
