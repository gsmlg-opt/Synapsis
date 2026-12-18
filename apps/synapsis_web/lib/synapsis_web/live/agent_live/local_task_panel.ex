defmodule SynapsisWeb.AgentLive.LocalTaskPanel do
  @moduledoc "Task history and controls scoped to one open, non-voice conversation."
  use SynapsisWeb, :live_component

  alias Synapsis.Agent.LocalTasks

  @impl true
  def update(%{event: :refresh}, socket), do: {:ok, load(socket)}

  def update(%{event: {:ready, agent_id}}, socket) do
    %{tasks: tasks, cursors: cursors, next: next} = socket.assigns
    ids = for task <- tasks, task["agent_id"] == agent_id, do: task["task_id"]

    if ids != [] or not is_nil(next) or tl(cursors) != [] do
      {:ok, socket |> update(:notices, &Map.drop(&1, ids)) |> recover(agent_id)}
    else
      {:ok, socket}
    end
  end

  def update(%{session_id: session}, %{assigns: %{session_id: session}} = socket),
    do: {:ok, socket}

  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign(
        tasks: [],
        cursors: [nil],
        next: nil,
        expanded: nil,
        pending: %{},
        notices: %{},
        initial: true,
        error: false,
        checking: false
      )
      |> load()

    {:ok, socket}
  end

  defp load(socket) do
    session = socket.assigns.session_id
    before = hd(socket.assigns.cursors)
    start_async(socket, :history, fn -> LocalTasks.history(session, before) end)
  end

  defp recover(socket, agent_id) do
    session = socket.assigns.session_id

    socket
    |> assign(:checking, true)
    |> start_async(:recover, fn -> LocalTasks.recover_session(session, agent_id) end)
  end

  @impl true
  def handle_async(:history, {:ok, {:ok, tasks, next}}, socket) do
    expanded = socket.assigns.expanded
    check = socket.assigns.initial and tasks != []

    expanded =
      if is_nil(expanded) and tasks != [], do: Enum.any?(tasks, &pending?/1), else: expanded

    socket =
      assign(socket, tasks: tasks, next: next, expanded: expanded, error: false, initial: false)

    {:noreply, if(check, do: recover(socket, nil), else: socket)}
  end

  def handle_async(:history, _, socket), do: {:noreply, assign(socket, :error, true)}

  def handle_async(:recover, {:ok, :ok}, socket), do: {:noreply, assign(socket, :checking, false)}

  def handle_async(:recover, _, socket),
    do: {:noreply, assign(socket, checking: false, error: true)}

  def handle_async({:action, id}, result, socket) do
    notice =
      case result do
        {:ok, {:ok, %{"interrupt_requested" => true}}} ->
          "Cancellation requested"

        {:ok, {:ok, %{"status" => "unknown_outcome"}}} ->
          "The agent could not confirm this turn."

        {:ok, {:ok, _}} ->
          nil

        {:ok, {:error, :not_running}} ->
          "Start the local agent, then check again."

        {:ok, {:error, :target_changed}} ->
          "The agent configuration points to a different destination."

        {:ok, {:error, :unconfirmed}} ->
          "The agent could not confirm this turn."

        _ ->
          "Could not confirm the request. Check the original thread."
      end

    {:noreply,
     socket
     |> update(:pending, &Map.delete(&1, id))
     |> update(:notices, &Map.put(&1, id, notice))
     |> load()}
  end

  @impl true
  def handle_event("toggle_tasks", _, socket), do: {:noreply, update(socket, :expanded, &(!&1))}

  def handle_event("refresh_tasks", _, %{assigns: %{checking: false}} = socket),
    do: {:noreply, socket |> assign(:notices, %{}) |> load() |> recover(nil)}

  def handle_event("older_tasks", _, %{assigns: %{next: next}} = socket) when not is_nil(next),
    do: {:noreply, page(socket, [next | socket.assigns.cursors])}

  def handle_event("newer_tasks", _, %{assigns: %{cursors: [_, _ | _] = cursors}} = socket),
    do: {:noreply, page(socket, tl(cursors))}

  def handle_event(action, %{"task" => id}, socket)
      when action in ["cancel_task", "check_task"] do
    session = socket.assigns.session_id

    with %{} = task <- Enum.find(socket.assigns.tasks, &(&1["task_id"] == id)),
         true <- allowed?(action, task),
         false <- action == "check_task" and socket.assigns.checking,
         false <- Map.has_key?(socket.assigns.pending, id) do
      {:noreply,
       socket
       |> update(:pending, &Map.put(&1, id, action))
       |> update(:notices, &Map.delete(&1, id))
       |> start_async({:action, id}, fn ->
         if action == "cancel_task",
           do: LocalTasks.interrupt(session, id),
           else: LocalTasks.recover(session, id)
       end)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp page(socket, cursors),
    do: socket |> assign(cursors: cursors, next: nil, notices: %{}) |> load()

  defp allowed?("cancel_task", task),
    do: task["status"] in ~w(running recovery_required) and task["progress"] != :cancelling

  defp allowed?("check_task", %{"status" => "unknown_outcome"} = task),
    do: is_binary(task["thread_id"]) and is_binary(task["turn_id"])

  defp allowed?("check_task", task), do: get_in(task, ["delivery", "status"]) == "missing"

  defp pending?(task),
    do: task["status"] in ~w(starting running recovery_required unknown_outcome)

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <section
        :if={@tasks != [] or @error}
        aria-label="Local tasks"
        class="border-b border-outline-variant bg-surface-container-low text-xs"
      >
        <div class="flex flex-wrap items-center justify-between gap-1 px-3 py-1">
          <.dm_btn
            id="local-tasks-toggle"
            variant="ghost"
            size="sm"
            phx-target={@myself}
            phx-click="toggle_tasks"
            aria-expanded={to_string(@expanded == true)}
            aria-controls="local-task-history"
          >
            <.dm_mdi name={if @expanded, do: "chevron-down", else: "chevron-right"} class="size-4" />
            Local tasks
            <span :if={@tasks != []} class="text-on-surface-variant">
              {if tl(@cursors) == [], do: page_count(@tasks, @next), else: "Page #{length(@cursors)}"}
            </span>
          </.dm_btn>
          <span :if={!@expanded and @tasks != []} class="text-on-surface-variant" role="status">
            {status(Enum.find(@tasks, hd(@tasks), &pending?/1))}
          </span>
          <.dm_btn
            size="xs"
            variant="ghost"
            phx-target={@myself}
            phx-click="refresh_tasks"
            disabled={@checking}
            aria-label="Refresh local tasks"
            title="Refresh local tasks"
          >
            <.dm_mdi name="refresh" class={["size-4", @checking && "animate-spin"]} />
          </.dm_btn>
        </div>
        <p :if={@error} class="px-4 pb-2 text-error" role="alert">
          Task history is unavailable. Refresh to try again.
        </p>
        <div id="local-task-history" hidden={!@expanded} class="max-h-56 overflow-y-auto px-4">
          <ul class="divide-y divide-outline-variant" aria-label="Delegated tasks">
            <li :for={task <- @tasks} id={"local-task-#{task["task_id"]}"} class="space-y-1 py-2">
              <% id = task["task_id"] %>
              <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
                <span class="min-w-0 max-w-full truncate font-semibold" title={task["agent_name"]}>{task[
                  "agent_name"
                ]}</span>
                <.dm_badge variant={variant(task["status"])} size="sm" soft>{status(task)}</.dm_badge>
                <span :if={task["delivery"]} class="text-on-surface-variant">{delivery(task)}</span>
                <div class="ml-auto flex flex-wrap items-center gap-2">
                  <.dm_link
                    :if={task["thread_id"]}
                    navigate={~p"/local-agents/#{task["agent_id"]}/threads/#{task["thread_id"]}"}
                  >Open thread</.dm_link>
                  <.dm_btn
                    :if={allowed?("check_task", task)}
                    size="xs"
                    variant="ghost"
                    phx-target={@myself}
                    phx-click="check_task"
                    phx-value-task={id}
                    disabled={@checking or @pending[id] != nil}
                  >
                    Check again
                  </.dm_btn>
                  <.dm_btn
                    :if={allowed?("cancel_task", task)}
                    size="xs"
                    variant="error"
                    phx-target={@myself}
                    phx-click="cancel_task"
                    phx-value-task={id}
                    disabled={@pending[id] != nil}
                  >
                    Cancel task
                  </.dm_btn>
                </div>
              </div>
              <div class="flex flex-wrap gap-x-3 gap-y-1 text-on-surface-variant">
                <time datetime={task["created_at"]}>{time(task["created_at"])}</time>
                <span class="font-mono break-all" title={id}>{String.slice(id, 0, 8)}</span>
              </div>
              <p :if={task["status"] == "unknown_outcome"} class="text-on-surface-variant">
                {if task["turn_id"],
                  do: "This task may still be running.",
                  else: "The agent did not confirm a turn ID."} Synapsis won’t resubmit it.
              </p>
              <p :if={task["status"] == "failed" && task["reason"]} class="text-on-surface-variant">
                {failure(task["reason"])}
              </p>
              <p :if={@notices[id] && pending?(task) && task["progress"] != :cancelling} role="status">
                {@notices[id]}
              </p>
              <details :if={task["summary"]} id={"local-task-result-#{id}"}>
                <summary class="cursor-pointer font-medium text-on-surface underline">
                  View result
                </summary>
                <p class="mt-1 wrap-anywhere whitespace-pre-wrap">{result_text(task)}</p>
              </details>
            </li>
          </ul>
          <nav
            :if={@next || tl(@cursors) != []}
            class="flex items-center justify-end gap-2 py-2"
            aria-label="Task pages"
          >
            <.dm_btn
              variant="ghost"
              size="xs"
              phx-target={@myself}
              phx-click="newer_tasks"
              disabled={tl(@cursors) == []}
            >
              Newer
            </.dm_btn>
            <span>Page {length(@cursors)}</span>
            <.dm_btn
              variant="ghost"
              size="xs"
              phx-target={@myself}
              phx-click="older_tasks"
              disabled={is_nil(@next)}
            >
              Older
            </.dm_btn>
          </nav>
        </div>
      </section>
    </div>
    """
  end

  defp page_count(tasks, nil), do: length(tasks)
  defp page_count(tasks, _), do: "#{length(tasks)}+"

  defp result_text(%{"summary" => text, "truncated" => true}), do: text <> "…"
  defp result_text(task), do: task["summary"]

  defp failure("thread_unavailable"), do: "Could not open a thread on the local agent."
  defp failure("observer_unavailable"), do: "Synapsis could not start the task observer."
  defp failure(_), do: "The local agent could not complete this task."

  defp status(%{"progress" => :cancelling}), do: "Cancellation requested"
  defp status(%{"status" => "running", "progress" => :writing}), do: "Writing reply"
  defp status(%{"status" => "running", "progress" => :working}), do: "Working"
  defp status(%{"status" => "unknown_outcome"}), do: "Outcome unknown"
  defp status(%{"status" => "recovery_required"}), do: "Recovery required"
  defp status(task), do: String.capitalize(task["status"])

  defp variant("completed"), do: "success"
  defp variant("failed"), do: "error"
  defp variant(state) when state in ["recovery_required", "unknown_outcome"], do: "warning"
  defp variant(_), do: "neutral"

  defp delivery(%{"delivery" => %{"status" => "delivered"}, "status" => "unknown_outcome"}),
    do: "Notice posted"

  defp delivery(%{"delivery" => %{"status" => "delivered"}}), do: "Posted to chat"
  defp delivery(%{"delivery" => %{"status" => "deferred"}}), do: "Queued for chat"
  defp delivery(%{"delivery" => %{"status" => "missing"}}), do: "Awaiting delivery"
  defp delivery(_), do: "Delivery unconfirmed"

  defp time(value) do
    case DateTime.from_iso8601(value) do
      {:ok, date, _} -> Calendar.strftime(date, "%Y-%m-%d %H:%M UTC")
      _ -> value
    end
  end
end
