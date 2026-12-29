defmodule SynapsisSamgita.Coordinator.Settings do
  @moduledoc "Explicit project membership and reporting choices for a responsible manager."

  alias Synapsis.{AgentConfigs, Sessions}
  alias Synapsis.Samgita.Devices
  alias SynapsisSamgita.{API, Inbound}

  def authorized(context, agent_id) do
    member = Enum.find(context["memberships"] || [], &(&1["agent_id"] == agent_id))
    routing = context["event_routing"] || %{}

    if member && member["enabled"] == true && "manager" in (member["roles"] || []) &&
         routing["agent_id"] == agent_id && routing["purpose"] == "responsible" &&
         routing["enabled"] == true && "task.create" in (context["allowed_operations"] || []),
       do: :ok,
       else: {:error, :responsible_manager_required}
  end

  def options(device_id, project_id) do
    with {:ok, device} <- Devices.get(device_id),
         {:ok, name} <- manager_name(device),
         {:ok, conn} <- Inbound.api_conn(device_id),
         {:ok, context} <- API.project_context(conn, project_id),
         :ok <- authorized(context, conn.agent_id),
         {:ok, chats} <- Sessions.notification_chats(name) do
      {local, remote} = workers(device, context)
      settings = Devices.coordination(device_id, project_id)

      {:ok,
       %{
         device_id: device_id,
         project_id: project_id,
         name: name,
         local: local,
         remote: remote,
         selected: Enum.filter(settings["remote_worker_ids"] || [], &(&1 in remote)),
         dispatch_mode: settings["dispatch_mode"] || "parallel",
         chat_id: settings["chat_id"],
         chats: chat_choices(chats, name, settings["chat_id"]),
         subscriptions: context["event_routing"]["types"] || []
       }}
    end
  end

  # notification_chats/1 only returns the 50 most recent eligible conversations.
  defp chat_choices(chats, name, saved) do
    choices = Enum.map(chats, &{&1.id, &1.title || "Untitled"})

    if not List.keymember?(choices, saved, 0) and Sessions.notification_chat?(name, saved),
      do: [{saved, "Saved chat"} | choices],
      else: choices
  end

  def save(device_id, project_id, ids, chat_id, mode \\ "parallel")

  def save(device_id, project_id, ids, chat_id, mode)
      when is_list(ids) and mode in ["parallel", "sequential"] do
    with {:ok, options} <- options(device_id, project_id),
         true <- Enum.all?(ids, &(&1 in options.remote)),
         true <- is_nil(chat_id) or Sessions.notification_chat?(options.name, chat_id),
         {:ok, _} <- Devices.put_coordination(device_id, project_id, ids, chat_id, mode) do
      GenServer.cast(SynapsisSamgita.Coordinator, {:settings_changed, device_id, project_id})
      {:ok, %{options | selected: Enum.uniq(ids), chat_id: chat_id, dispatch_mode: mode}}
    else
      false -> {:error, :invalid_coordination_settings}
      error -> error
    end
  end

  def save(_, _, _, _, _), do: {:error, :invalid_coordination_settings}

  def manager_name(%{"source_kind" => "agent", "source_id" => id, "enabled" => true}) do
    case AgentConfigs.get(id) do
      %{name: name, enabled: true} -> {:ok, name}
      _ -> {:error, :manager_unavailable}
    end
  end

  def manager_name(_), do: {:error, :manager_unavailable}

  def candidates(device, project_id, context) do
    {local, remote} = workers(device, context)
    selected = Devices.coordination(device["id"], project_id)["remote_worker_ids"] || []
    local ++ Enum.filter(remote, &(&1 in selected))
  end

  # A locally disabled or forgotten device cannot become a remote candidate.
  defp workers(device, context) do
    known =
      Devices.list()
      |> Enum.filter(&(&1["base_url"] == device["base_url"] and is_binary(&1["agent_id"])))
      |> Map.new(&{&1["agent_id"], &1["enabled"] == true and !&1["forgotten"]})

    (context["memberships"] || [])
    |> Enum.filter(&(&1["enabled"] == true and "worker" in (&1["roles"] || [])))
    |> Enum.map(& &1["agent_id"])
    |> Enum.filter(&(is_binary(&1) and Map.get(known, &1) != false))
    |> Enum.uniq()
    |> Enum.split_with(&Map.has_key?(known, &1))
  end
end
