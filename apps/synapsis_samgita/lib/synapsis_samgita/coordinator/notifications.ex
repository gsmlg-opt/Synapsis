defmodule SynapsisSamgita.Coordinator.Notifications do
  @moduledoc """
  Persist the latest project milestone alongside its tree. The chat owner
  deduplicates the stable delivery ID even if we lost its acknowledgement.
  """
  alias Synapsis.Samgita.{Coordination, Devices}
  alias Synapsis.{AutomationDelivery, Sessions}
  alias SynapsisSamgita.Coordinator.{Settings, Steps}
  alias SynapsisSamgita.{API, Inbound}

  def stage(entry, counts) do
    case Devices.coordination(entry["device_id"], entry["project_id"])["chat_id"] do
      nil ->
        Map.delete(entry, "notification")

      id ->
        Map.put(entry, "notification", %{
          "id" => Ecto.UUID.generate(),
          "chat_id" => id,
          "status" => "pending",
          "text" => text(entry, counts)
        })
    end
  end

  def schedule(%{"notification" => %{"status" => status}} = entry)
      when status in ["pending", "deferred"],
      do: GenServer.cast(SynapsisSamgita.Coordinator, {:notify, entry["id"]})

  def schedule(_), do: :ok

  # A busy chat acknowledges durable admission before the assistant message
  # commits. Resolve every tree for that chat from the same receipt snapshot.
  def with_receipts(entries) do
    {projected, _} =
      Enum.map_reduce(entries, %{}, fn
        %{"notification" => %{"status" => "deferred", "chat_id" => chat} = notice} = entry,
        readers ->
          reader =
            Map.get_lazy(readers, chat, fn -> AutomationDelivery.announcement_reader(chat) end)

          status =
            with {:ok, read} <- reader,
                 {:ok, %{"status" => status}} <- read.(notice["id"]) do
              status
            else
              _ -> "unknown_outcome"
            end

          {put_in(entry, ["notification", "status"], status), Map.put(readers, chat, reader)}

        entry, readers ->
          {entry, readers}
      end)

    projected
  end

  def deliver(%{"notification" => %{"status" => "deferred"} = notice} = entry) do
    # The session owns this input already. Wake its queue after a restart,
    # without resubmitting the announcement or starting a model turn.
    case AutomationDelivery.announcement(notice["chat_id"], notice["id"]) do
      {:ok, %{"status" => "delivered", "message_id" => message_id}} ->
        record(entry, "delivered", message_id)

      {:ok, %{"status" => "deferred"}} ->
        with :ok <- destination(entry),
             :ok <- Sessions.ensure_running(notice["chat_id"]) do
          :ok
        else
          :skipped -> :ok
          _ -> :retry
        end

      {:error, _} ->
        :retry

      _ ->
        :ok
    end
  end

  def deliver(%{"notification" => notice} = entry) do
    with :ok <- destination(entry),
         {:ok, %{status: status, message_id: message_id}} <-
           Sessions.append_automation_result(notice["chat_id"], notice["text"],
             run_id: notice["id"],
             timeout: 5_000
           ) do
      record(entry, Atom.to_string(status), message_id)
    else
      :skipped -> record(entry, "skipped", nil)
      _ -> :retry
    end
  end

  defp destination(%{"notification" => notice} = entry) do
    device_id = entry["device_id"]
    project = entry["project_id"]
    chat = notice["chat_id"]

    with {:ok, conn} <- Inbound.api_conn(device_id),
         {:ok, context} <- API.project_context(conn, project),
         :ok <- Settings.authorized(context, conn.agent_id),
         {:ok, device} <- Devices.get(device_id),
         {:ok, name} <- Settings.manager_name(device),
         true <- Devices.coordination(device_id, project)["chat_id"] == chat,
         true <- Sessions.notification_chat?(name, chat),
         {:ok, current} <- Coordination.get(entry["id"]),
         true <- current["notification"] == notice do
      :ok
    else
      false ->
        :skipped

      {:error, reason} when reason in [:responsible_manager_required, :manager_unavailable] ->
        :skipped

      {:error, _} ->
        :retry
    end
  end

  defp record(entry, status, message_id) do
    notice = entry["notification"]

    result =
      Coordination.update(entry["id"], fn current ->
        if current["notification"] == notice do
          receipt =
            notice
            |> Map.delete("text")
            |> Map.merge(%{"status" => status, "message_id" => message_id})

          {:ok, Map.put(current, "notification", receipt)}
        else
          {:ok, current}
        end
      end)

    case result do
      {:ok, _} -> :ok
      _ -> :retry
    end
  end

  defp text(entry, counts) do
    title = get_in(entry, ["plan", "title"]) || entry["project_id"]

    heading =
      case entry["phase"] do
        "awaiting_results" -> "Waiting for results"
        "awaiting_human_review" -> "Ready for human review"
        "children_accepted" -> "All subtasks accepted"
        "needs_attention" when is_map_key(entry, "step_blocker") -> "Project needs attention"
        "needs_attention" -> "Subtasks need attention"
        "recovery_required" -> "Dispatch needs reconciliation"
        "blocked" -> "Planning blocked"
      end

    lines =
      for {_, child} <- Steps.ordered_children(entry) do
        summary = get_in(child, ["result", "summary"])
        detail = if is_binary(summary), do: " · Report: " <> quote_text(summary), else: ""
        "- #{quote_text(child["title"])} · #{status_label(child)}#{detail}"
      end

    progress =
      if is_integer(entry["step"]) do
        next = Steps.next(entry)
        upcoming = if next, do: " · Next · #{quote_text(next["title"])}", else: ""
        [Steps.label(entry) <> upcoming, Steps.hint(entry)]
      else
        []
      end

    header = [
      "Samgita · #{quote_text(title)} · #{heading}",
      "#{counts.total} subtasks · #{counts.review} awaiting review · #{counts.accepted} accepted · #{counts.attention} need attention"
    ]

    (header ++ progress ++ lines)
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp status_label(%{"execution_hold" => true}), do: "execution on hold"
  defp status_label(%{"stalled" => true}), do: "no recent progress"
  defp status_label(%{"reopened" => true}), do: "reopened"
  defp status_label(child), do: String.replace(child["task_state"] || "unconfirmed", "_", " ")

  # A remote worker's summary and planner-provided titles are plain data in chat.
  defp quote_text(text) do
    value =
      text |> String.replace(~r/[\s`\p{Cc}]+/u, " ") |> String.trim() |> String.slice(0, 280)

    "`#{value}`"
  end
end
