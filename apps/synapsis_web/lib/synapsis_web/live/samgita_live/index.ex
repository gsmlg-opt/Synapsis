defmodule SynapsisWeb.SamgitaLive.Index do
  @moduledoc """
  Samgita connection page: connection settings and generated secrets, events
  received at `/app-server`, and the operator-driven Task attempt flow.
  Network calls to Samgita run in `start_async`, never in the LiveView process.
  """
  use SynapsisWeb, :live_view
  use SynapsisWeb.ReactFormEvents

  alias Synapsis.SamgitaConfig
  alias Synapsis.Samgita.{Devices, Inbox, SecretHub}
  alias SynapsisSamgita.{Coordinator, Events, Execution, Inbound}
  alias SynapsisSamgita.Coordinator.{Notifications, Progress, Settings, Steps}

  @event_limit 100
  @secret_labels %{
    "app_server_token" => "App-server token (Samgita → Synapsis)",
    "agent_credential" => "Agent credential (Synapsis → Samgita)"
  }

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Events.subscribe()
      SynapsisSamgita.subscribe()
      SynapsisSamgita.subscribe_attempts()
      Events.subscribe_devices()
    end

    {:ok,
     assign(socket,
       page_title: "Samgita",
       revealed: nil,
       marking: nil,
       stepping: nil,
       projects: [],
       device_id: nil,
       devices: [],
       device_statuses: %{},
       identity_options: [],
       executions: [],
       execution_request: nil,
       execution_observation: nil,
       execution_error: false,
       coordinations: [],
       manager: nil,
       coordination_error: false,
       busy: false
     )}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    {:noreply, socket |> load_config() |> load_devices() |> load_events() |> load_connection()}
  end

  @impl true
  def handle_event("save_base_url", %{"base_url" => url}, socket) do
    case SamgitaConfig.put_base_url(url) do
      :ok ->
        {:noreply, socket |> load_config() |> put_flash(:info, "Samgita URL saved")}

      {:error, :managed_by_secrethub} ->
        {:noreply, put_flash(socket, :error, "URL pinned by service configuration")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Enter an http(s) URL with a host")}
    end
  end

  def handle_event("rotate_secret", %{"kind" => kind}, socket)
      when is_map_key(@secret_labels, kind) do
    case SamgitaConfig.rotate_secret(String.to_existing_atom(kind)) do
      {:ok, secret} ->
        {:noreply, socket |> assign(revealed: %{kind: kind, secret: secret}) |> load_config()}

      {:error, :managed_by_secrethub} ->
        {:noreply, put_flash(socket, :error, "Rotate this credential in SecretHub")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not save the new credential")}
    end
  end

  def handle_event("dismiss_secret", _params, socket),
    do: {:noreply, assign(socket, revealed: nil)}

  def handle_event("connect", _params, socket) do
    {:noreply,
     socket
     |> assign(
       device_id: nil,
       projects: [],
       manager: nil,
       stepping: nil,
       execution_observation: nil
     )
     |> load_connection()
     |> run(:connect, fn -> SynapsisSamgita.connect() end)}
  end

  def handle_event("refresh_tasks", _params, socket) do
    id = socket.assigns.device_id
    {:noreply, run(socket, :tasks, fn -> load_tasks(id) end)}
  end

  def handle_event("refresh_executions", _params, socket),
    do: {:noreply, load_connection(socket)}

  def handle_event("manage_project", %{"project" => project_id}, socket) do
    %{device_id: device_id, projects: projects, busy: busy} = socket.assigns

    if !busy and is_binary(device_id) and Enum.any?(projects, &(&1.id == project_id)) do
      {:noreply,
       socket
       |> assign(manager: nil)
       |> run({:manager, device_id, :load}, fn ->
         Settings.options(device_id, project_id)
       end)}
    else
      {:noreply, put_flash(socket, :error, "Select a connected manager and project.")}
    end
  end

  def handle_event("save_coordination", params, socket) do
    %{device_id: device_id, manager: manager, busy: busy} = socket.assigns
    project = params["project_id"]

    if !busy and match?(%{device_id: ^device_id, project_id: ^project}, manager) and
         params["device_id"] == device_id do
      ids = params["workers"] |> List.wrap() |> Enum.reject(&(&1 == ""))
      chat = blank_device(params["chat_id"])

      {:noreply,
       run(socket, {:manager, device_id, :save}, fn ->
         Settings.save(
           device_id,
           project,
           ids,
           chat,
           params["dispatch_mode"] || manager.dispatch_mode
         )
       end)}
    else
      {:noreply, put_flash(socket, :error, "Reopen the project settings for this manager.")}
    end
  end

  def handle_event("refresh_coordination", %{"id" => id}, socket) do
    %{device_id: device_id, coordinations: entries, busy: busy} = socket.assigns

    if !busy and is_binary(device_id) and
         Enum.any?(entries, &(&1["id"] == id and Progress.tracked?(&1))) do
      {:noreply,
       run(socket, {:manager, device_id, :refresh}, fn ->
         Coordinator.refresh(device_id, id)
       end)}
    else
      {:noreply, put_flash(socket, :error, "Select this task tree's manager first.")}
    end
  end

  def handle_event(action, %{"id" => id}, socket)
      when action in ["rebind_attempt", "reconcile_execution"] do
    %{device_id: device_id, status: status, executions: entries} = socket.assigns
    entry = Enum.find(entries, &(&1["id"] == id and &1["device_id"] == device_id))

    if is_nil(socket.assigns.execution_request) and recovery_action?(action, entry, status) do
      request = {:execution, device_id, id, action}
      %{"project_id" => project_id, "task_id" => task_id} = entry

      {:noreply,
       socket
       |> assign(execution_request: request, execution_observation: nil)
       |> start_async(request, fn ->
         case action do
           "rebind_attempt" -> Execution.rebind(device_id, project_id, task_id)
           "reconcile_execution" -> Execution.reconcile(device_id, project_id, task_id)
         end
       end)}
    else
      {:noreply, socket |> load_connection() |> put_flash(:error, "Execution action unavailable")}
    end
  end

  def handle_event("select_identity", %{"identity" => identity}, socket) do
    case String.split(identity, ":", parts: 2) do
      [kind, id] ->
        {:noreply, run(socket, :select_identity, fn -> Inbound.select(kind, id) end)}

      _ ->
        {:noreply, put_flash(socket, :error, "Select an Agent identity")}
    end
  end

  def handle_event("device_action", %{"id" => id, "action" => action}, socket)
      when action in ~w(connect disconnect forget) do
    {:noreply,
     run(socket, {:device_action, id}, fn ->
       case action do
         "connect" -> Inbound.connect(id)
         "disconnect" -> Inbound.disconnect(id)
         "forget" -> Inbound.forget(id)
       end
     end)}
  end

  def handle_event("use_device", params, socket) do
    id = blank_device(params["id"])

    if is_nil(id) or Enum.any?(socket.assigns.devices, &(&1["id"] == id)) do
      socket =
        socket
        |> assign(
          device_id: id,
          projects: [],
          manager: nil,
          marking: nil,
          stepping: nil,
          execution_observation: nil
        )
        |> load_connection()

      {:noreply, run(socket, :tasks, fn -> load_tasks(id) end)}
    else
      {:noreply, put_flash(socket, :error, "Device identity is unavailable")}
    end
  end

  def handle_event("open_mark_processed", %{"id" => id} = params, socket),
    do:
      {:noreply,
       socket
       |> reset_react_form("mark-processed-form")
       |> assign(marking: %{id: id, device_id: blank_device(params["device"])})}

  def handle_event("cancel_mark_processed", _params, socket),
    do: {:noreply, assign(socket, marking: nil)}

  def handle_event("mark_processed", %{"note" => note}, socket) do
    %{id: event_id, device_id: device_id} = socket.assigns.marking

    {:noreply,
     socket
     |> assign(marking: nil)
     |> start_async(:mark_processed, fn ->
       SynapsisSamgita.mark_processed(event_id, String.trim(note), device_id)
     end)}
  end

  def handle_event("claim", %{"project" => project_id, "task" => task_id}, socket) do
    task =
      Enum.find_value(socket.assigns.projects, fn p ->
        Enum.find(p.tasks, &(&1["id"] == task_id))
      end)

    device_id = socket.assigns.device_id
    {:noreply, run(socket, :step, fn -> SynapsisSamgita.claim(project_id, task, device_id) end)}
  end

  def handle_event("attempt_start", %{"id" => id}, socket) do
    device_id = socket.assigns.device_id
    {:noreply, run(socket, :step, fn -> SynapsisSamgita.attempt_start(id, device_id) end)}
  end

  def handle_event("open_progress", %{"id" => id}, socket),
    do: {:noreply, socket |> reset_react_form("step-form") |> assign(stepping: {:progress, id})}

  def handle_event("open_report", %{"id" => id}, socket),
    do: {:noreply, socket |> reset_react_form("step-form") |> assign(stepping: {:report, id})}

  def handle_event("cancel_step", _params, socket), do: {:noreply, assign(socket, stepping: nil)}

  def handle_event("submit_step", params, socket) do
    device_id = socket.assigns.device_id

    fun =
      case socket.assigns.stepping do
        {:progress, id} ->
          summary = String.trim(params["summary"] || "")
          fn -> SynapsisSamgita.attempt_progress(id, summary, device_id) end

        {:report, id} ->
          note = String.trim(params["note"] || "")
          result = if note == "", do: nil, else: %{"note" => note}
          effects = params["effects_resolved"] != "false"
          outcome = if params["outcome"] == "failed", do: "failed", else: "succeeded"
          fn -> SynapsisSamgita.attempt_report(id, outcome, effects, result, device_id) end
      end

    {:noreply, socket |> assign(stepping: nil) |> run(:step, fun)}
  end

  @impl true
  def handle_async({:manager, device_id, action}, result, socket) do
    socket = assign(socket, busy: false)

    if socket.assigns.device_id == device_id do
      {:noreply, manager_feedback(socket, action, result)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:execution, device_id, id, action}, result, socket) do
    socket = assign(socket, execution_request: nil)

    if socket.assigns.device_id == device_id,
      do: {:noreply, socket |> load_connection() |> recovery_feedback(id, action, result)},
      else: {:noreply, socket}
  end

  def handle_async(:select_identity, {:ok, {:ok, _device}}, socket),
    do:
      {:noreply,
       socket
       |> assign(busy: false)
       |> reset_react_form("samgita-identity-form")
       |> load_devices()
       |> put_flash(:info, "Identity saved. Confirm this device in Samgita to connect.")}

  def handle_async({:device_action, _id}, {:ok, {:ok, _}}, socket),
    do: {:noreply, socket |> assign(busy: false) |> load_devices() |> load_connection()}

  def handle_async(_name, {:ok, {:error, reason}}, socket) when is_atom(reason),
    do:
      {:noreply,
       socket
       |> assign(busy: false)
       |> load_devices()
       |> put_flash(:error, "Samgita: #{reason}")}

  def handle_async(:mark_processed, {:ok, {:ok, %{reported: true}}}, socket),
    do:
      {:noreply,
       socket |> load_events() |> put_flash(:info, "Marked processed and reported to Samgita")}

  def handle_async(:mark_processed, {:ok, {:ok, %{reported: {:error, code}}}}, socket),
    do:
      {:noreply,
       socket
       |> load_events()
       |> put_flash(:error, "Marked processed locally; not reported to Samgita: #{code}")}

  def handle_async(:mark_processed, {:ok, {:error, _}}, socket),
    do: {:noreply, socket |> load_events() |> put_flash(:error, "Event could not be updated")}

  def handle_async(_name, {:ok, {:error, %{code: code}}}, socket),
    do: {:noreply, socket |> assign(busy: false) |> put_flash(:error, "Samgita: #{code}")}

  def handle_async(:tasks, {:ok, {:ok, projects}}, socket),
    do: {:noreply, assign(socket, busy: false, projects: projects)}

  def handle_async(:connect, {:ok, {:ok, _status}}, socket),
    do: {:noreply, socket |> assign(busy: false) |> run(:tasks, fn -> load_tasks(nil) end)}

  def handle_async(_name, {:ok, _result}, socket),
    do: {:noreply, socket |> assign(busy: false) |> load_connection()}

  def handle_async(_name, {:exit, _reason}, socket),
    do: {:noreply, socket |> assign(busy: false) |> put_flash(:error, "Samgita request failed")}

  @impl true
  def handle_info({:samgita_inbox_changed, _id}, socket), do: {:noreply, load_events(socket)}

  def handle_info({"done", %{automation_result: _}}, socket),
    do: handle_info(:check_chat_receipts, socket)

  def handle_info(:check_chat_receipts, socket) do
    entries = Notifications.with_receipts(socket.assigns.coordinations)
    {:noreply, show_coordinations(socket, entries)}
  end

  def handle_info({:samgita_status, status}, socket) do
    socket = assign(socket, legacy_status: status)

    if is_nil(socket.assigns.device_id),
      do: {:noreply, assign(socket, status: status)},
      else: {:noreply, socket}
  end

  def handle_info({:samgita_device_status, status}, socket) do
    socket = load_devices(socket)

    if socket.assigns.device_id == status.device_id,
      do: {:noreply, load_connection(socket)},
      else: {:noreply, socket}
  end

  def handle_info({:samgita_attempt, view}, socket) do
    socket =
      if is_nil(Map.get(view, :device_id)),
        do:
          assign(socket, legacy_attempts: Map.put(socket.assigns.legacy_attempts, view.id, view)),
        else: socket

    if Map.get(view, :device_id) == socket.assigns.device_id,
      do: {:noreply, assign(socket, attempts: Map.put(socket.assigns.attempts, view.id, view))},
      else: {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp run(socket, name, fun), do: socket |> assign(busy: true) |> start_async(name, fun)

  defp manager_feedback(socket, :refresh, {:ok, :ok}),
    do: socket |> load_events() |> put_flash(:info, "Subtasks refreshed from Samgita.")

  defp manager_feedback(socket, action, {:ok, {:ok, options}}) do
    socket = assign(socket, manager: options)
    if action == :save, do: put_flash(socket, :info, "Project coordination saved."), else: socket
  end

  defp manager_feedback(socket, _, {:ok, {:error, :responsible_manager_required}}),
    do:
      put_flash(
        socket,
        :error,
        "This identity must be the project's responsible manager in Samgita."
      )

  defp manager_feedback(socket, _, {:ok, {:error, :invalid_coordination_settings}}),
    do:
      put_flash(
        socket,
        :error,
        "Choose current project workers and an active chat for this Agent."
      )

  defp manager_feedback(socket, _, _),
    do:
      put_flash(
        socket,
        :error,
        "Could not confirm project coordination. Check the selected identity and connection."
      )

  defp recovery_action?(
         action,
         %{"phase" => "recovery_required", "device_id" => id} = entry,
         %{state: :connected, device_id: id} = status
       ) do
    action == "reconcile_execution" or Execution.rebindable?(entry, status)
  end

  defp recovery_action?(_, _, _), do: false

  defp recovery_feedback(socket, _id, "rebind_attempt", {:ok, {:ok, _entry}}),
    do: put_flash(socket, :info, "Attempt rebound. The execution outcome still needs review.")

  defp recovery_feedback(socket, id, "reconcile_execution", {:ok, {:ok, %{task: task} = result}}) do
    assign(socket,
      execution_observation: %{id: id, task_state: task["state"], operation: result[:operation]}
    )
  end

  defp recovery_feedback(socket, _, _, {:ok, {:error, :rebind_uncertain}}),
    do: put_flash(socket, :error, "Rebind outcome is uncertain. Check the operation status.")

  defp recovery_feedback(socket, _, _, {:ok, {:error, :rebind_rejected}}),
    do: put_flash(socket, :error, "Samgita rejected the Attempt rebind.")

  defp recovery_feedback(socket, _, _, _),
    do: put_flash(socket, :error, "Could not confirm the execution state. Check its status.")

  defp load_tasks(device_id) do
    with {:ok, projects} <- SynapsisSamgita.list_projects(device_id) do
      {:ok,
       Enum.map(projects, fn project ->
         tasks =
           case SynapsisSamgita.list_tasks(project["id"], device_id) do
             {:ok, tasks} -> tasks
             _ -> []
           end

         %{id: project["id"], name: project["name"] || project["id"], tasks: tasks}
       end)}
    end
  end

  defp load_config(socket), do: assign(socket, config: SamgitaConfig.get())

  defp load_events(socket) do
    {coordinations, error} =
      case Coordinator.list(socket.assigns.device_id) do
        entries when is_list(entries) -> {entries, false}
        {:error, _} -> {[], true}
      end

    socket
    |> assign(events: Inbox.list(@event_limit), coordination_error: error)
    |> show_coordinations(coordinations)
  end

  defp show_coordinations(socket, entries) do
    if connected?(socket) do
      previous = deferred_chats(socket.assigns.coordinations)
      current = deferred_chats(entries)
      added = current -- previous

      for id <- previous -- current,
          do: Phoenix.PubSub.unsubscribe(Synapsis.PubSub, "session:#{id}")

      for id <- added, do: Phoenix.PubSub.subscribe(Synapsis.PubSub, "session:#{id}")
      # Close the race between the initial receipt read and subscription.
      if added != [], do: send(self(), :check_chat_receipts)
    end

    assign(socket, coordinations: entries)
  end

  defp deferred_chats(entries) do
    for %{"notification" => %{"status" => "deferred", "chat_id" => id}} <- entries,
        uniq: true,
        do: id
  end

  defp load_devices(socket) do
    internal =
      Enum.map(Synapsis.AgentConfigs.list_enabled(), fn agent ->
        {"agent:#{agent.id}", "Synapsis · #{Synapsis.AgentConfig.display_name(agent)}"}
      end)

    local =
      Synapsis.LocalAgentConfigs.list()
      |> Enum.filter(&(&1.kind in ~w(codex sigma)))
      |> Enum.map(&{"local_agent:#{&1.id}", "#{String.capitalize(&1.kind)} · #{&1.name}"})

    assign(socket,
      devices: Devices.list(),
      device_statuses: Map.new(Inbound.list(), &{&1.device_id, &1}),
      identity_options: [{"", "Select an Agent identity"} | internal ++ local]
    )
  end

  defp load_connection(socket) do
    id = socket.assigns.device_id

    {executions, execution_error} =
      if id do
        case SynapsisSamgita.Execution.list(id) do
          entries when is_list(entries) -> {entries, false}
          {:error, _} -> {[], true}
        end
      else
        {[], false}
      end

    socket = load_events(socket)

    assign(socket,
      executions: executions,
      execution_error: execution_error,
      status: if(id, do: Inbound.status(id), else: SynapsisSamgita.status()),
      legacy_status: SynapsisSamgita.status(),
      legacy_attempts: Map.new(SynapsisSamgita.list_attempts(), &{&1.id, &1}),
      attempts: Map.new(SynapsisSamgita.list_attempts(id), &{&1.id, &1})
    )
  end

  defp event_id(entry), do: entry["event"]["event_id"]

  defp event_row_id(%{"device_id" => id} = entry) when is_binary(id),
    do: "samgita-event-#{id}-#{event_id(entry)}"

  defp event_row_id(entry), do: "samgita-event-#{event_id(entry)}"
  defp blank_device(id) when id in [nil, ""], do: nil
  defp blank_device(id), do: id

  defp status_variant("completed"), do: "success"
  defp status_variant("succeeded"), do: "success"
  defp status_variant("running"), do: "info"
  defp status_variant(s) when s in ["accepted", "children_accepted"], do: "success"

  defp status_variant(s) when s in ["needs_attention", "blocked", "recovery_required"],
    do: "error"

  defp status_variant(s) when s in ["failed", "rejected", "lost"], do: "error"
  defp status_variant(_), do: "warning"

  defp phase_label("children_accepted"), do: "All subtasks accepted"
  defp phase_label("ready_for_next_step"), do: "Checking progress"
  defp phase_label("awaiting_human_review"), do: "Awaiting human review"
  defp phase_label("deferred"), do: "Queued in chat"

  defp phase_label("no_registered_executor_or_planner"),
    do: "No eligible worker or manager. Check the project settings and send a new request."

  defp phase_label(nil), do: "Unconfirmed"
  defp phase_label(value), do: value |> String.replace("_", " ") |> String.capitalize()

  defp secret_label(kind), do: Map.fetch!(@secret_labels, kind)

  defp active_attempts?(attempts),
    do: Enum.any?(Map.values(attempts), &(&1.state in ["leased", "running"]))

  defp active_attempt?(attempts, task_id),
    do:
      Enum.any?(
        Map.values(attempts),
        &(&1.task_id == task_id and &1.state in ["leased", "running"])
      )

  defp manager_settings(assigns) do
    manager = assigns.manager
    chats = for {id, title} <- manager.chats, do: {id, "#{title} · #{String.slice(id, 0, 8)}"}

    # A route with no type filter subscribes to all project events.
    missing =
      case manager.subscriptions do
        [] -> []
        types -> Coordinator.event_types() -- types
      end

    values = %{
      "device_id" => manager.device_id,
      "project_id" => manager.project_id,
      "workers" => manager.selected,
      "dispatch_mode" => manager.dispatch_mode,
      "chat_id" => manager.chat_id || ""
    }

    assigns = assign(assigns, choices: [{"", "Off"} | chats], missing: missing, values: values)

    ~H"""
    <div
      id="samgita-manager-settings"
      class="space-y-3 rounded border border-outline-variant p-3 text-sm"
    >
      <h3 class="font-medium break-words">{@project.name} · {@manager.name}</h3>
      <p :if={@missing != []} role="status" class="text-warning break-words">
        Enable these events on the responsible route in Samgita for automatic updates
        · {Enum.join(@missing, ", ")}
      </p>
      <.react_form
        id="samgita-coordination-form"
        structure={@manager}
        values={@values}
        phx-submit="save_coordination"
        class="space-y-4"
      >
        <input type="hidden" name="device_id" value={@manager.device_id} />
        <input type="hidden" name="project_id" value={@manager.project_id} />
        <fieldset class="min-w-0 space-y-2">
          <legend class="font-medium">Remote project workers</legend>
          <p class="text-on-surface-variant">
            {@manager.local |> length()} local workers available. Only selected remote members can
            receive new assignments. Each worker needs a task.assigned route in Samgita.
          </p>
          <p :if={@manager.remote == []}>No other enabled project workers.</p>
          <input type="checkbox" name="workers[]" value="" hidden checked />
          <label :for={id <- @manager.remote} class="flex items-start gap-2">
            <input type="checkbox" name="workers[]" value={id} checked={id in @manager.selected} />
            <code class="break-all text-xs">{id}</code>
          </label>
        </fieldset>
        <.dm_select
          id="samgita-dispatch-mode"
          name="dispatch_mode"
          label="Task order"
          value={@values["dispatch_mode"]}
          options={[{"parallel", "All at once"}, {"sequential", "One at a time"}]}
        />
        <p class="text-xs text-on-surface-variant">
          One at a time waits for acceptance in Samgita before assigning the next step.
          Switching back pauses existing sequences and sends new plans all at once.
          Choose One at a time again to resume paused sequences.
        </p>
        <.dm_select
          id="samgita-manager-chat"
          name="chat_id"
          label="Progress chat"
          value={@values["chat_id"]}
          options={@choices}
        />
        <p class="text-xs text-on-surface-variant">
          Send assignment, result and review updates to this Agent’s chat.
          Human acceptance stays in Samgita.
        </p>
        <:actions>
          <.dm_btn type="submit" native_submit variant="primary" size="sm">Save coordination</.dm_btn>
        </:actions>
      </.react_form>
      <.dm_link
        :if={@manager.chat_id && List.keymember?(@manager.chats, @manager.chat_id, 0)}
        navigate={~p"/agent/agents/#{@manager.name}/sessions/#{@manager.chat_id}"}
      >
        Open progress chat
      </.dm_link>
      <p :if={@manager.chat_id && !List.keymember?(@manager.chats, @manager.chat_id, 0)} role="status">
        Saved chat unavailable. Choose an active chat to resume updates.
      </p>
      <.dm_link :if={@manager.chats == []} navigate={~p"/agent/agents/#{@manager.name}/sessions"}>
        Start a chat with this Agent
      </.dm_link>
    </div>
    """
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, secret_kinds: Map.keys(@secret_labels) |> Enum.sort())

    ~H"""
    <div class="max-w-6xl mx-auto p-4 sm:p-6 space-y-6">
      <div class="flex items-center justify-between gap-3">
        <h1 class="text-2xl font-bold">Samgita</h1>
        <.dm_badge variant={if @status.state == :connected, do: "success", else: "warning"} soft>
          {@status.state}
        </.dm_badge>
      </div>

      <.dm_card id="samgita-connection" variant="bordered">
        <:title>Samgita address</:title>
        <div class="space-y-4">
          <p :if={SecretHub.managed?(:base_url)} class="break-all text-sm">
            {@config.base_url} · Pinned by service configuration
          </p>
          <p :if={SecretHub.managed?(:devices)} class="text-sm">SecretHub manages device tokens.</p>
          <p :if={SecretHub.managed?(:github)} class="text-sm">
            SecretHub manages the pilot GitHub publisher credential.
          </p>
          <.react_form
            :if={!SecretHub.managed?(:base_url)}
            for={%{}}
            id="samgita-url-form"
            values={%{"base_url" => @config.base_url || ""}}
            draft={react_form_draft(assigns, "samgita-url-form")}
            phx-submit="save_base_url"
            class="flex flex-col sm:flex-row gap-2 sm:items-end"
          >
            <div class="flex-1">
              <.dm_input
                id="samgita-base-url"
                type="text"
                name="base_url"
                value={@config.base_url || ""}
                placeholder="http://10.100.10.28:4870"
                label="Samgita URL"
              />
            </div>
            <:actions>
              <.dm_btn type="submit" native_submit variant="primary">Save</.dm_btn>
            </:actions>
          </.react_form>

          <details id="samgita-server-mode" class="space-y-4">
            <summary class="cursor-pointer text-sm font-medium">
              Server initiated connections (optional)
            </summary>
            <div class="grid gap-3 sm:grid-cols-2">
              <div
                :for={kind <- @secret_kinds}
                class="flex items-center justify-between gap-3 rounded border border-outline-variant p-3"
              >
                <div class="text-sm">
                  <div class="font-medium">{secret_label(kind)}</div>
                  <div data-role={"#{kind}-status"} class="text-xs text-on-surface-variant">
                    {cond do
                      SecretHub.managed?(kind) -> "Managed by SecretHub"
                      Map.fetch!(@config, String.to_existing_atom(kind <> "?")) -> "configured"
                      true -> "not set"
                    end}
                  </div>
                </div>
                <.dm_btn
                  :if={!SecretHub.managed?(kind)}
                  variant="ghost"
                  size="xs"
                  phx-click="rotate_secret"
                  phx-value-kind={kind}
                  confirm="Generating a new value invalidates the current one in Samgita. Continue?"
                  confirm_title="Generate new secret?"
                  confirm_text="Generate"
                >
                  Generate
                </.dm_btn>
              </div>
            </div>

            <div :if={@revealed} role="status" class="rounded border border-primary p-3 space-y-2">
              <div class="text-sm">
                Copy the {secret_label(@revealed.kind)} into Samgita now. It will not be shown again.
              </div>
              <code data-role="revealed-secret" class="block break-all text-sm">{@revealed.secret}</code>
              <.dm_btn variant="ghost" size="xs" phx-click="dismiss_secret">Done</.dm_btn>
            </div>

            <div class="flex flex-wrap items-center gap-3 text-sm">
              <.dm_btn
                variant="primary"
                size="sm"
                phx-click="connect"
                disabled={@busy or active_attempts?(@legacy_attempts)}
              >
                {if @legacy_status.state == :connected, do: "Reconnect", else: "Connect"}
              </.dm_btn>
              <span :if={active_attempts?(@legacy_attempts)} class="text-xs text-on-surface-variant">
                Finish open attempts before reconnecting.
              </span>
              <span :if={@legacy_status.agent_id} class="text-on-surface-variant">
                Agent <code>{@legacy_status.agent_id}</code>
                · connection <code>{@legacy_status.connection_id}</code>
              </span>
              <span :if={@legacy_status.last_error} class="text-error">{@legacy_status.last_error}</span>
            </div>
          </details>
        </div>
      </.dm_card>

      <.dm_card id="samgita-devices" variant="bordered">
        <:title>Remembered Agent identities</:title>
        <div class="space-y-4">
          <p class="text-sm text-on-surface-variant">
            Select each Agent to connect to Samgita. Confirm new devices in Samgita;
            each identity keeps its own connection and saved device identity.
          </p>
          <.react_form
            for={%{}}
            id="samgita-identity-form"
            values={%{"identity" => ""}}
            draft={react_form_draft(assigns, "samgita-identity-form")}
            phx-submit="select_identity"
            class="flex flex-col sm:flex-row gap-2 sm:items-end"
          >
            <div class="flex-1">
              <.dm_select
                id="samgita-identity"
                name="identity"
                value=""
                label="Agent identity"
                options={@identity_options}
              />
            </div>
            <:actions>
              <.dm_btn
                type="submit"
                native_submit
                variant="primary"
                disabled={@busy or is_nil(@config.base_url)}
              >
                Connect identity
              </.dm_btn>
            </:actions>
          </.react_form>
          <p :if={@devices == []} class="text-sm text-on-surface-variant">
            No remembered identities.
          </p>
          <div
            :for={device <- @devices}
            id={"samgita-device-#{device["id"]}"}
            class="rounded border border-outline-variant p-3 space-y-2"
          >
            <div class="flex flex-wrap items-center gap-2 text-sm">
              <span class="font-medium">{device["name"]}</span>
              <span class="text-on-surface-variant">{device["implementation"]}</span>
              <.dm_badge size="xs" soft>{Map.fetch!(@device_statuses, device["id"]).state}</.dm_badge>
              <span :if={device["agent_id"]} class="font-mono text-xs break-all">{device["agent_id"]}</span>
              <span :if={Map.fetch!(@device_statuses, device["id"]).last_error} class="text-error">
                {Map.fetch!(@device_statuses, device["id"]).last_error}
              </span>
            </div>
            <div class="flex flex-wrap gap-2">
              <.dm_btn
                :if={!device["forgotten"]}
                variant="ghost"
                size="xs"
                phx-click="use_device"
                phx-value-id={device["id"]}
                disabled={@busy}
              >
                {if @device_id == device["id"], do: "Viewing tasks", else: "View tasks"}
              </.dm_btn>
              <.dm_btn
                :if={!device["forgotten"] and !device["enabled"]}
                variant="ghost"
                size="xs"
                phx-click="device_action"
                phx-value-action="connect"
                phx-value-id={device["id"]}
                disabled={@busy}
              >
                Reconnect
              </.dm_btn>
              <.dm_btn
                :if={device["enabled"]}
                variant="ghost"
                size="xs"
                phx-click="device_action"
                phx-value-action="disconnect"
                phx-value-id={device["id"]}
                disabled={@busy}
              >
                Disconnect
              </.dm_btn>
              <.dm_btn
                :if={!device["forgotten"]}
                variant="ghost"
                size="xs"
                phx-click="device_action"
                phx-value-action="forget"
                phx-value-id={device["id"]}
                disabled={@busy}
              >
                Forget device
              </.dm_btn>
            </div>
          </div>
          <.dm_btn
            :if={@device_id}
            variant="ghost"
            size="xs"
            phx-click="use_device"
            phx-value-id=""
            disabled={@busy}
          >
            View server connection tasks
          </.dm_btn>
        </div>
      </.dm_card>

      <.dm_card
        :if={
          @status.state == :connected and @projects != [] and
            Enum.any?(@devices, &(&1["id"] == @device_id and &1["source_kind"] == "agent"))
        }
        id="samgita-project-settings"
        variant="bordered"
      >
        <:title>Project manager settings</:title>
        <p class="text-sm text-on-surface-variant">
          Choose workers and a progress chat for projects managed by this identity.
        </p>
        <div :for={project <- @projects} class="space-y-2 py-2">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <span class="break-words text-sm font-medium">{project.name}</span>
            <.dm_btn
              size="sm"
              variant="ghost"
              phx-click="manage_project"
              phx-value-project={project.id}
              disabled={@busy}
            >
              Configure coordination
            </.dm_btn>
          </div>
          <.manager_settings
            :if={@manager && @manager.project_id == project.id}
            manager={@manager}
            project={project}
          />
        </div>
      </.dm_card>

      <.dm_card id="samgita-events" variant="bordered" padding="none">
        <:title><span class="px-4">Events received</span></:title>
        <p :if={@events == []} class="p-4 text-sm text-on-surface-variant">No events received yet.</p>
        <div :if={@events != []} class="overflow-x-auto">
          <.data_grid
            id="samgita-events-grid"
            label="Samgita events"
            data={@events}
            row_id={&event_row_id/1}
          >
            <:col :let={entry} label="Event" width={210} class="font-mono text-xs">
              {event_id(entry)}
              <div :if={entry["device_id"]} class="text-on-surface-variant">
                {entry["device_id"]}
              </div>
            </:col>
            <:col :let={entry} label="Type">
              {entry["event"]["type"]}
            </:col>
            <:col :let={entry} label="Project" class="font-mono text-xs">
              {entry["event"]["project_ref"]}
            </:col>
            <:col :let={entry} label="Status" width={220}>
              <.dm_badge variant={status_variant(entry["processing_status"])} size="xs" soft>
                {entry["processing_status"]}
              </.dm_badge>
              <span class="text-xs text-on-surface-variant ml-1">{entry["acceptance"]}</span>
              <div :if={entry["note"]} class="text-xs text-on-surface-variant">
                {entry["note"]}
              </div>
            </:col>
            <:col :let={entry} label="Received" width={180} class="text-xs text-on-surface-variant">
              {entry["received_at"]}
            </:col>
            <:col :let={entry} label="Actions" searchable={false} width={160}>
              <.dm_btn
                :if={entry["processing_status"] == "pending"}
                variant="ghost"
                size="xs"
                phx-click="open_mark_processed"
                phx-value-id={event_id(entry)}
                phx-value-device={entry["device_id"] || ""}
              >
                Mark processed
              </.dm_btn>
            </:col>
          </.data_grid>
        </div>
        <div :if={@marking} class="p-4 border-t border-outline-variant">
          <.react_form
            for={%{}}
            id="mark-processed-form"
            values={%{"note" => ""}}
            draft={react_form_draft(assigns, "mark-processed-form")}
            phx-submit="mark_processed"
            class="flex flex-col sm:flex-row gap-2 sm:items-end"
          >
            <div class="flex-1">
              <.dm_input
                id="mark-processed-note"
                type="text"
                name="note"
                value=""
                label={"Note for #{@marking.id}"}
              />
            </div>
            <:actions>
              <.dm_btn type="submit" native_submit variant="primary" size="sm">
                Mark processed
              </.dm_btn>
              <.dm_btn type="button" variant="ghost" size="sm" phx-click="cancel_mark_processed">
                Cancel
              </.dm_btn>
            </:actions>
          </.react_form>
        </div>
      </.dm_card>

      <.dm_card id="samgita-coordination" variant="bordered">
        <:title>Project coordination · human review</:title>
        <p :if={@coordination_error} role="status" class="text-sm text-error">
          Coordination records are unavailable.
        </p>
        <p :if={!@coordination_error and @coordinations == []} class="text-sm text-on-surface-variant">
          No manual project requests coordinated for this identity.
        </p>
        <div
          :for={coordination <- @coordinations}
          class="space-y-2 py-2 text-sm break-words"
          data-coordination-event={coordination["event_id"]}
        >
          <div class="flex flex-wrap items-center gap-2">
            <strong>{get_in(coordination, ["plan", "title"]) || "Project request"}</strong>
            <.dm_badge size="xs" soft variant={status_variant(coordination["phase"])}>
              {phase_label(coordination["phase"])}
            </.dm_badge>
            <.dm_btn
              :if={
                @device_id == coordination["device_id"] and @status.state == :connected and
                  Progress.tracked?(coordination)
              }
              size="xs"
              variant="ghost"
              phx-click="refresh_coordination"
              phx-value-id={coordination["id"]}
              disabled={@busy}
            >
              Refresh progress
            </.dm_btn>
          </div>
          <% counts = coordination["counts"] %>
          <div
            :if={is_integer(coordination["step"])}
            class="space-y-1"
            data-role="coordination-steps"
          >
            <p class="font-medium">{Steps.label(coordination)}</p>
            <p :if={Steps.hint(coordination)} role="status">{Steps.hint(coordination)}</p>
            <details :if={coordination["step"] < counts.total}>
              <summary class="cursor-pointer">
                Next · {Steps.next(coordination)["title"]}
              </summary>
              <ol class="list-decimal ps-5" start={coordination["step"] + 1}>
                <li :for={task <- Enum.drop(coordination["plan"]["tasks"], coordination["step"])}>
                  {task["title"]} · <code class="break-all text-xs">{task["assignee_agent_id"]}</code>
                </li>
              </ol>
            </details>
          </div>
          <p :if={counts.total > 0} data-role="coordination-counts">
            {counts.total} subtasks · {counts.running} running · {counts.review} awaiting review · {counts.accepted} accepted · {counts.attention} need attention
          </p>
          <p :if={coordination["notification"]} class="text-xs text-on-surface-variant">
            Last chat update · {phase_label(coordination["notification"]["status"])}
          </p>
          <p :if={coordination["last_error"]} class="text-error">
            {phase_label(coordination["last_error"])}
          </p>
          <p
            :if={coordination["phase"] == "recovery_required"}
            class="text-xs text-on-surface-variant"
          >
            Interrupted or uncertain work needs reconciliation; no task tree is replayed.
          </p>
          <div
            :for={{_key, child} <- Steps.ordered_children(coordination)}
            class="rounded border border-outline-variant p-2 break-words"
            data-coordination-task={child["task_id"]}
          >
            <div class="flex flex-wrap items-center gap-2">
              <span class="font-medium">{child["title"]}</span>
              <.dm_badge size="xs" soft variant={status_variant(child["task_state"])}>
                {phase_label(child["task_state"])}
              </.dm_badge>
            </div>
            <p :if={child["progress"]}>{child["progress"]}</p>
            <p :if={child["stalled"]} class="text-warning">No recent progress from this worker.</p>
            <p :if={child["execution_hold"]} class="text-warning">Execution on hold in Samgita.</p>
            <p :if={child["reopened"]} class="text-warning">
              Reopened in Samgita. Check before reassigning.
            </p>
            <p
              :if={child["evidence_scope"] == "samgita_execution_report"}
              class="text-xs text-on-surface-variant"
            >
              Samgita execution report
            </p>
            <p :if={child["task_state"] == "awaiting_review"} class="text-xs text-on-surface-variant">
              Execution submitted. Human review and acceptance are still required.
            </p>
            <p :if={child["result"]} class="whitespace-pre-wrap">{child["result"]["summary"]}</p>
            <p :if={child["result"] && child["result"]["status"]}>{child["result"]["status"]}</p>
            <code :if={child["result"] && child["result"]["reference"]} class="text-xs break-all">
              {child["result"]["reference"]}
            </code>
            <div :for={artifact <- child["artifact_references"] || []} class="text-xs break-all">
              {artifact["kind"]}: {artifact["locator"]}
              <span :if={artifact["digest"]}> · {artifact["digest"]}</span>
            </div>
            <p
              :if={child["evidence_scope"] == "event_and_task_state_only"}
              class="text-xs text-on-surface-variant"
            >
              Only event and Task state are visible; no execution report or artifact is available on this host.
            </p>
            <details class="mt-1 text-xs text-on-surface-variant break-all">
              <summary class="cursor-pointer">Task details</summary>
              <p>Task: {child["task_id"]}</p>
              <p>Assignee: {child["assignee_agent_id"]}</p>
              <p :if={child["attempt_id"]}>
                Attempt: {child["attempt_id"]} · {child["attempt_state"]}
              </p>
              <code
                :if={child["result"] && child["result"]["runtime"]}
                class="block whitespace-pre-wrap"
              >
                {JSON.encode!(child["result"]["runtime"])}
              </code>
            </details>
          </div>
          <details class="text-xs text-on-surface-variant break-all">
            <summary class="cursor-pointer">Project details</summary>
            <p>Project: {coordination["project_id"]}</p>
            <p>Manager device: {coordination["device_id"]}</p>
            <p :if={coordination["root_task_id"]}>Parent task: {coordination["root_task_id"]}</p>
            <p>Request: {coordination["event_id"]}</p>
          </details>
        </div>
      </.dm_card>

      <.dm_card id="samgita-tasks" variant="bordered">
        <:title>
          <div class="flex items-center justify-between w-full gap-3">
            <span>Assigned tasks {if @device_id,
              do: "· #{Enum.find_value(@devices, &if(&1["id"] == @device_id, do: &1["name"]))}"}</span>
            <.dm_btn
              :if={@status.state == :connected}
              variant="ghost"
              size="xs"
              phx-click="refresh_tasks"
              disabled={@busy}
            >
              Refresh
            </.dm_btn>
          </div>
        </:title>
        <p :if={@status.state != :connected} class="text-sm text-on-surface-variant">
          Not connected. Connect the selected identity or the server connection to view tasks.
        </p>
        <div :if={@status.state == :connected} class="space-y-4">
          <p :if={@projects == []} class="text-sm text-on-surface-variant">No projects loaded.</p>
          <div :for={project <- @projects} class="space-y-2">
            <div class="font-medium text-sm">{project.name}</div>
            <p :if={project.tasks == []} class="text-xs text-on-surface-variant">
              No tasks assigned to this agent.
            </p>
            <div :for={task <- project.tasks} class="flex items-center justify-between gap-3 text-sm">
              <span>{task["title"]}
              <span class="text-xs text-on-surface-variant">({task["state"]})</span></span>
              <.dm_btn
                :if={task["state"] == "open" and not active_attempt?(@attempts, task["id"])}
                variant="ghost"
                size="xs"
                phx-click="claim"
                phx-value-project={project.id}
                phx-value-task={task["id"]}
                disabled={@busy}
              >
                Claim
              </.dm_btn>
            </div>
          </div>
        </div>

        <div :if={map_size(@attempts) > 0} class="mt-4 space-y-2">
          <div class="font-medium text-sm">Attempts</div>
          <div
            :for={attempt <- Map.values(@attempts)}
            id={"samgita-attempt-#{attempt.id}"}
            class="flex flex-wrap items-center gap-2 text-sm rounded border border-outline-variant p-2"
          >
            <code class="text-xs">{attempt.id}</code>
            <.dm_badge variant={status_variant(attempt.state)} size="xs" soft>
              {attempt.state}
            </.dm_badge>
            <span class="text-xs text-on-surface-variant">v{attempt.version} · lease {attempt.lease_expires_at}</span>
            <span
              :if={attempt.state == "leased" && attempt.start_deadline}
              data-role="start-deadline"
              class="text-xs text-warning"
            >
              start by {attempt.start_deadline}
            </span>
            <span :if={attempt.last_error} class="text-xs text-error">{attempt.last_error}</span>
            <div class="ml-auto flex gap-2">
              <.dm_btn
                :if={attempt.state == "leased"}
                variant="ghost"
                size="xs"
                phx-click="attempt_start"
                phx-value-id={attempt.id}
                disabled={@busy}
              >
                Start
              </.dm_btn>
              <.dm_btn
                :if={attempt.state == "running"}
                variant="ghost"
                size="xs"
                phx-click="open_progress"
                phx-value-id={attempt.id}
              >
                Progress
              </.dm_btn>
              <.dm_btn
                :if={attempt.state == "running"}
                variant="ghost"
                size="xs"
                phx-click="open_report"
                phx-value-id={attempt.id}
              >
                Report
              </.dm_btn>
            </div>
          </div>
        </div>

        <div :if={@device_id} id="samgita-executions" class="mt-4 space-y-2">
          <div class="flex items-center justify-between gap-3">
            <span class="font-medium text-sm">Assigned Task executions</span>
            <.dm_btn variant="ghost" size="xs" phx-click="refresh_executions">
              Refresh execution state
            </.dm_btn>
          </div>
          <p :if={@execution_error} role="status" class="text-sm text-error">
            Execution records are unavailable.
          </p>
          <p :if={!@execution_error and @executions == []} class="text-sm text-on-surface-variant">
            No execution records for this identity.
          </p>
          <div
            :for={execution <- @executions}
            class="rounded border border-outline-variant p-2 text-sm"
            data-task-id={execution["task_id"]}
          >
            <code class="text-xs">{execution["task_id"]}</code>
            <.dm_badge size="xs" soft>{execution["phase"]}</.dm_badge>
            <span :if={execution["last_error"]} class="text-error">{execution["last_error"]}</span>
            <span :if={execution["rebind"]} class="text-xs">
              Attempt rebind: {execution["rebind"]["status"]}
            </span>
            <span
              :if={
                match?(%{"status" => "confirmed", "proof_refreshed" => false}, execution["rebind"])
              }
              class="text-xs"
            >
              Lease proof refresh pending.
            </span>
            <p :if={execution["phase"] == "recovery_required"} class="text-xs text-on-surface-variant">
              Outcome needs reconciliation. This execution will not restart automatically.
            </p>
            <.dm_btn
              :if={recovery_action?("rebind_attempt", execution, @status)}
              variant="ghost"
              size="xs"
              phx-click="rebind_attempt"
              phx-value-id={execution["id"]}
              disabled={@execution_request != nil}
            >
              Rebind Attempt to this connection
            </.dm_btn>
            <.dm_btn
              :if={recovery_action?("reconcile_execution", execution, @status)}
              variant="ghost"
              size="xs"
              phx-click="reconcile_execution"
              phx-value-id={execution["id"]}
              disabled={@execution_request != nil}
            >
              Check operation status
            </.dm_btn>
            <div
              :if={@execution_observation && @execution_observation.id == execution["id"]}
              class="text-xs"
              role="status"
            >
              <p>Samgita reports Task state: {@execution_observation.task_state || "unknown"}</p>
              <p :if={@execution_observation.operation}>
                {@execution_observation.operation.operation} operation: {@execution_observation.operation.status}
                <span :if={@execution_observation.operation[:attempt_id]}>
                  · Attempt <code>{@execution_observation.operation.attempt_id}</code>
                </span>
              </p>
            </div>
          </div>
        </div>

        <div :if={@stepping} class="mt-4 border-t border-outline-variant pt-4">
          <.react_form
            for={%{}}
            id="step-form"
            values={
              %{"summary" => "", "outcome" => "succeeded", "effects_resolved" => "true", "note" => ""}
            }
            draft={react_form_draft(assigns, "step-form")}
            structure={elem(@stepping, 0)}
            phx-submit="submit_step"
            class="space-y-3"
          >
            <.dm_input
              :if={elem(@stepping, 0) == :progress}
              id="step-summary"
              type="text"
              name="summary"
              value=""
              label="Progress summary"
              required
            />
            <.dm_select
              :if={elem(@stepping, 0) == :report}
              id="step-outcome"
              name="outcome"
              value="succeeded"
              label="Outcome"
              options={[{"succeeded", "Succeeded"}, {"failed", "Failed"}]}
            />
            <.dm_select
              :if={elem(@stepping, 0) == :report}
              id="step-effects"
              name="effects_resolved"
              value="true"
              label="Side effects resolved"
              options={[{"true", "Yes — nothing left in flight"}, {"false", "No — hold the task"}]}
            />
            <.dm_input
              :if={elem(@stepping, 0) == :report}
              id="step-note"
              type="text"
              name="note"
              value=""
              label="Result note"
            />
            <:actions>
              <.dm_btn type="submit" native_submit variant="primary" size="sm">
                {if elem(@stepping, 0) == :progress, do: "Send progress", else: "Send report"}
              </.dm_btn>
              <.dm_btn type="button" variant="ghost" size="sm" phx-click="cancel_step">
                Cancel
              </.dm_btn>
            </:actions>
          </.react_form>
        </div>
      </.dm_card>
    </div>
    """
  end
end
