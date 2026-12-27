defmodule SynapsisWeb.AgentLive.Automation do
  @moduledoc false
  use SynapsisWeb, {:live_view, layout: false}

  alias Synapsis.{AgentConfigs, RoutineAutomation, RoutineRuns, RoutineSchedule, Sessions}
  alias Synapsis.Agent.Routines
  alias Synapsis.Config.Store

  @impl true
  def mount(_params, %{"agent_id" => agent_id}, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Synapsis.PubSub, "agent:daemon")

    {:ok,
     socket
     |> assign(agent_id: agent_id, form: nil, busy: false, message: nil, chats: nil, history: nil)
     |> refresh()}
  end

  @impl true
  def handle_event("add_schedule", _params, %{assigns: %{busy: false, form: nil}} = socket) do
    {:noreply,
     assign(socket, form: schedule_form(%{"delivery" => "none"}), chats: nil, message: nil)}
  end

  def handle_event(
        "change_schedule",
        %{"routine" => params},
        %{assigns: %{busy: false, form: %Phoenix.HTML.Form{}}} = socket
      )
      when is_map(params) do
    socket = assign(socket, form: schedule_form(params), message: nil)

    if params["delivery"] == "on_change" and is_nil(socket.assigns.chats) do
      name = socket.assigns.agent_name

      {:noreply,
       socket
       |> assign(chats: :loading)
       |> start_async(:notification_chats, fn -> Sessions.notification_chats(name) end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("cancel_schedule", _params, %{assigns: %{busy: false}} = socket) do
    {:noreply, assign(socket, form: nil, message: nil)}
  end

  def handle_event(
        "save_schedule",
        %{"routine" => %{"schedule" => time, "prompt" => prompt} = params},
        %{assigns: %{agent_id: agent_id, form: %Phoenix.HTML.Form{}, busy: false}} = socket
      )
      when is_binary(time) and is_binary(prompt) do
    socket = assign(socket, form: schedule_form(params))

    case schedule_attrs(time, prompt) do
      {:ok, attrs} ->
        run_action(socket, :create, fn ->
          Store.with_write_lock(fn ->
            with %{} = agent <- AgentConfigs.get(agent_id) || {:error, :agent_unavailable} do
              create_schedule(agent, attrs, params)
            end
          end)
        end)

      {:error, reason} ->
        {:noreply, assign(socket, message: {:error, error_message(reason)})}
    end
  end

  def handle_event(
        "run_history",
        %{"source" => source, "id" => id},
        %{assigns: %{busy: false}} = socket
      ) do
    load_history(socket, source, id, nil)
  end

  def handle_event("older_runs", _params, %{assigns: %{busy: false, history: history}} = socket)
      when is_binary(history.next_cursor) do
    load_history(socket, history.automation.source, history.automation.id, history.next_cursor)
  end

  def handle_event("close_history", _params, socket), do: {:noreply, assign(socket, history: nil)}

  def handle_event(
        "run_schedule",
        %{"source" => source, "id" => id},
        %{assigns: %{agent_id: agent_id, busy: false}} = socket
      ) do
    run_action(socket, :run, fn ->
      with %{name: name} <- AgentConfigs.get(agent_id) || {:error, :agent_unavailable} do
        Routines.trigger({source, id}, agent_name: name)
      end
    end)
  end

  def handle_event(
        "set_schedule_enabled",
        %{"source" => source, "id" => id, "enabled" => enabled},
        %{assigns: %{busy: false}} = socket
      )
      when enabled in ["true", "false"] do
    update_schedule(socket, {source, id}, {:enabled, enabled == "true"})
  end

  def handle_event(
        "set_schedule_context",
        %{"id" => id, "target" => target},
        %{assigns: %{busy: false}} = socket
      )
      when target in ["task", "isolated"] do
    update_schedule(socket, {"routine", id}, {:context, target})
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:agent_daemon_event, %{event: "agent.routine.updated"}}, socket) do
    {:noreply, refresh(socket)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:notification_chats, {:ok, {:ok, chats}}, socket) do
    choices =
      for chat <- chats,
          do: {chat.id, "#{chat.title || "Untitled"} · #{String.slice(chat.id, 0, 8)}"}

    {:noreply, assign(socket, chats: choices)}
  end

  def handle_async(:notification_chats, _error, socket),
    do: {:noreply, assign(socket, chats: :unavailable)}

  def handle_async({:routine_action, :history}, {:ok, {:ok, page}}, socket) do
    {:noreply, socket |> assign(busy: false, history: page) |> refresh()}
  end

  def handle_async({:routine_action, :history}, _error, socket) do
    {:noreply, finish_action(socket, {:error, "Unable to load run history. Try refreshing it."})}
  end

  def handle_async({:routine_action, action}, {:ok, {:ok, _result}}, socket) do
    socket = if action == :create, do: assign(socket, form: nil), else: socket
    {:noreply, finish_action(socket, {:info, success_message(action)})}
  end

  def handle_async({:routine_action, _action}, {:ok, {:error, reason}}, socket) do
    {:noreply, finish_action(socket, {:error, error_message(reason)})}
  end

  def handle_async({:routine_action, _action}, {:exit, _reason}, socket) do
    {:noreply, finish_action(socket, {:error, error_message(:unknown_outcome)})}
  end

  defp run_action(socket, action, fun) do
    {:noreply,
     socket
     |> assign(busy: true, message: nil)
     |> start_async({:routine_action, action}, fun)}
  end

  defp finish_action(socket, message),
    do: socket |> assign(busy: false, message: message) |> refresh()

  defp update_schedule(socket, target, action) do
    agent_id = socket.assigns.agent_id

    run_action(socket, action, fn ->
      Store.with_write_lock(fn ->
        with %{name: name} <- AgentConfigs.get(agent_id) || {:error, :agent_unavailable},
             {:ok, routine} <- Routines.get(target),
             true <- agent_name(routine) == name do
          case action do
            {:enabled, enabled?} ->
              Routines.update(target, %{"enabled" => enabled?})

            {:context, context} ->
              if memory_switch?(routine),
                do: Routines.update(target, %{"session_target" => context}),
                else: {:error, :invalid_context}
          end
        else
          false -> {:error, :not_found}
          {:error, _} = error -> error
        end
      end)
    end)
  end

  defp memory_switch?(routine) do
    routine["source"] == "routine" and routine["session_target"] in ["isolated", "task"] and
      RoutineAutomation.supports_task_context?(routine)
  end

  defp load_history(socket, source, id, cursor) do
    agent_id = socket.assigns.agent_id

    run_action(socket, :history, fn ->
      with %{name: name} <- AgentConfigs.get(agent_id) || {:error, :agent_unavailable} do
        RoutineRuns.page(name, source, id, cursor: cursor, limit: 10)
      end
    end)
  end

  defp refresh(socket) do
    case AgentConfigs.get(socket.assigns.agent_id) do
      %{name: name} ->
        routines = Enum.filter(Routines.list(), &(agent_name(&1) == name))
        history = socket.assigns.history

        assign(socket,
          agent_available: true,
          agent_name: name,
          routines: routines,
          history:
            if(
              history && history.requester.name == name &&
                Enum.any?(routines, &history_for?(history, &1)),
              do: history
            )
        )

      nil ->
        assign(socket, agent_available: false, agent_name: nil, routines: [], history: nil)
    end
  end

  defp agent_name(routine), do: routine["agent_name"] || "main"

  defp history_for?(%{automation: %{source: source, id: id}}, routine),
    do: routine["id"] == id and routine["source"] == source

  defp history_for?(_, _), do: false

  defp schedule_form(params) do
    params
    |> Map.take(~w(schedule prompt session_target delivery session_id))
    |> Map.put_new("session_target", "isolated")
    |> to_form(as: :routine)
  end

  defp create_schedule(agent, attrs, params) do
    target = Map.get(params, "session_target", "isolated")
    delivery = Map.get(params, "delivery", "none")

    cond do
      target not in ["isolated", "task"] ->
        {:error, :invalid_context}

      delivery not in ["none", "on_change"] ->
        {:error, :notification_chat}

      delivery == "none" and target == "isolated" ->
        Routines.create(Map.put(attrs, "agent_name", agent.name))

      not is_binary(attrs["schedule"]) ->
        {:error, :recurring_required}

      true ->
        attrs =
          Map.merge(attrs, %{
            "schedule" => %{"kind" => "cron", "expr" => attrs["schedule"], "staggerMs" => 0},
            "session_target" => target,
            "delivery" => %{"mode" => delivery}
          })

        create_recurring(agent, attrs, params["session_id"])
    end
  end

  defp create_recurring(agent, %{"delivery" => %{"mode" => "none"}} = attrs, _session_id) do
    Routines.create(
      Map.merge(attrs, %{"agent_name" => agent.name, "automation_contract_version" => 1})
    )
  end

  defp create_recurring(agent, attrs, session_id) do
    if Sessions.notification_chat?(agent.name, session_id) do
      context = %{session_id: session_id, creator_agent_id: agent.id, requester_name: agent.name}

      case Routines.create_automation(attrs, context) do
        {:ok, %{activation: "failed"}} -> {:error, {:scheduler_reload_failed, :monitor}}
        result -> result
      end
    else
      {:error, :notification_chat}
    end
  end

  defp schedule_attrs(time, prompt) do
    prompt = String.trim(prompt)
    time = String.trim(time)

    with true <- prompt != "" and String.length(prompt) <= 4_000,
         {:ok, schedule} <- parse_schedule(time) do
      {:ok,
       %{
         "name" => prompt |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 60),
         "prompt" => prompt,
         "schedule" => schedule,
         "kind" => "schedule",
         "tool_profile" => "native_agent",
         "enabled" => true
       }}
    else
      false -> {:error, :invalid_prompt}
      {:error, _} = error -> error
    end
  end

  defp parse_schedule(time) when byte_size(time) <= 255 do
    case DateTime.from_iso8601(time) do
      {:ok, datetime, _offset} ->
        if DateTime.after?(datetime, DateTime.utc_now()) do
          {:ok, %{"kind" => "at", "at" => DateTime.to_iso8601(datetime)}}
        else
          {:error, :past_schedule}
        end

      {:error, _} ->
        RoutineSchedule.normalize(time)
    end
  end

  defp parse_schedule(_time), do: {:error, :schedule}

  defp success_message(:create), do: "Schedule added"
  defp success_message(:run), do: "Run queued"
  defp success_message({:enabled, true}), do: "Automation enabled"
  defp success_message({:enabled, false}), do: "Automation disabled"

  defp success_message({:context, "task"}),
    do: "Future runs will remember the last successful result."

  defp success_message({:context, "isolated"}),
    do: "Future runs will start fresh. Run history is unchanged."

  defp error_message(:schedule),
    do: "Enter a UTC cron expression or a date and time with a UTC offset."

  defp error_message(:past_schedule), do: "Choose a future execution time."

  defp error_message(:recurring_required),
    do: "Remembering results and notifying on change both require a recurring UTC cron schedule."

  defp error_message(:invalid_context), do: "Choose a run context."
  defp error_message(:notification_chat), do: "Choose an active chat for this Agent."
  defp error_message(:invalid_prompt), do: "Enter task content of 1 to 4,000 characters."
  defp error_message(:agent_unavailable), do: "This Agent is no longer available."
  defp error_message(:not_found), do: "This automation is no longer assigned to this Agent."
  defp error_message(:disabled), do: "Enable the automation before running it."
  defp error_message(:overlap), do: "This automation is already queued or running."
  defp error_message(:unknown_outcome), do: "The outcome is unknown. Check the latest status."

  defp error_message({:scheduler_reload_failed, _}),
    do: "The scheduler could not apply the change. Check the saved status."

  defp error_message(_reason), do: "Unable to complete the automation action."

  @impl true
  def render(assigns) do
    ~H"""
    <section class="space-y-4 rounded-lg border border-outline-variant bg-surface-container p-4 sm:p-5">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <h3 class="text-lg font-semibold">Automation</h3>
        <.dm_btn
          :if={@agent_available && is_nil(@form)}
          type="button"
          variant="primary"
          size="sm"
          phx-click="add_schedule"
          disabled={@busy}
        >
          Add schedule
        </.dm_btn>
      </div>

      <p :if={match?({:info, _}, @message)} role="status" class="text-sm">
        {elem(@message, 1)}
      </p>
      <p :if={match?({:error, _}, @message)} role="alert" class="text-sm text-error">
        {elem(@message, 1)}
      </p>

      <.dm_form
        :if={@form}
        for={@form}
        id="agent-schedule-form"
        phx-change="change_schedule"
        phx-submit="save_schedule"
        class="space-y-4 rounded-md border border-outline-variant p-4"
      >
        <.dm_input
          field={@form[:schedule]}
          label="Execution time"
          placeholder="0 9 * * *"
          maxlength={255}
          required
        />
        <p class="text-xs text-on-surface-variant">
          Use a UTC cron expression or an ISO 8601 date and time with a UTC offset,
          such as 2030-01-01T09:00:00+08:00.
        </p>
        <.dm_textarea field={@form[:prompt]} label="Task" rows={4} maxlength={4_000} required />
        <.dm_select
          field={@form[:session_target]}
          label="Run context"
          options={[{"isolated", "Start fresh each time"}, {"task", "Remember last result"}]}
          class="min-w-0"
          select_class="max-w-full"
        />
        <p :if={@form[:session_target].value == "task"} class="text-sm text-on-surface-variant">
          Each run starts a new session with up to 4 KiB of this task’s last successful result.
          Failed checks keep the previous result. Requires a recurring schedule.
        </p>
        <.dm_select
          field={@form[:delivery]}
          label="Notifications"
          options={[{"none", "Run history only"}, {"on_change", "Notify on change"}]}
        />
        <div :if={@form[:delivery].value == "on_change"} class="min-w-0 space-y-2">
          <p class="text-sm text-on-surface-variant">
            Use a recurring schedule. The first healthy check stays quiet.
            Changes, problems and recovery go to the selected chat. Every check stays in run history.
          </p>
          <p :if={@chats == :loading} role="status">Loading chats…</p>
          <p :if={@chats == :unavailable} role="alert">Unable to load this Agent’s chats.</p>
          <p :if={@chats == []} class="text-sm">
            <.dm_link navigate={~p"/agent/agents/#{@agent_name}/sessions"}>Start a chat</.dm_link>
            with this Agent before enabling notifications.
          </p>
          <.dm_select
            :if={is_list(@chats) and @chats != []}
            field={@form[:session_id]}
            label="Notification chat"
            prompt="Choose a recent chat"
            options={@chats}
            aria-required="true"
            class="min-w-0"
            select_class="max-w-full"
          />
        </div>
        <div class="flex flex-wrap justify-end gap-2">
          <.dm_btn type="button" size="sm" phx-click="cancel_schedule" disabled={@busy}>
            Cancel
          </.dm_btn>
          <.dm_btn
            type="submit"
            variant="primary"
            size="sm"
            disabled={
              @busy or
                (@form[:delivery].value == "on_change" and
                   (@chats in [nil, [], :loading, :unavailable] or
                      @form[:session_id].value in [nil, ""]))
            }
          >
            Add schedule
          </.dm_btn>
        </div>
      </.dm_form>

      <p :if={@routines == []} class="text-sm text-on-surface-variant">
        No automations for this Agent.
      </p>
      <ul :if={@routines != []} class="divide-y divide-outline-variant">
        <li
          :for={routine <- @routines}
          id={"automation-#{routine["source"]}-#{routine["id"]}"}
          class="space-y-3 py-4"
        >
          <% enabled? = routine["enabled"] != false %>
          <div class="flex flex-wrap items-center justify-between gap-2">
            <div class="min-w-0">
              <h4 class="break-words font-semibold">{routine["name"]}</h4>
              <p class="break-words text-sm text-on-surface-variant">
                {schedule_label(routine["schedule"], routine["timezone"])}
              </p>
              <.dm_switch
                :if={memory_switch?(routine)}
                id={"task-memory-#{routine["id"]}"}
                name="task_memory"
                label="Remember last successful result"
                size="sm"
                label_class="text-sm"
                checked={routine["session_target"] == "task"}
                disabled={@busy}
                phx-click="set_schedule_context"
                phx-value-id={routine["id"]}
                phx-value-target={
                  if routine["session_target"] == "task", do: "isolated", else: "task"
                }
              />
              <p
                :if={routine["delivery"]["mode"] == "on_change"}
                class="flex flex-wrap items-center gap-2 text-sm"
              >
                <span>Notify on change</span>
                <.dm_link
                  :if={routine["automation_origin"]["agent_id"] == @agent_id}
                  class="underline"
                  navigate={
                    ~p"/agent/agents/#{@agent_name}/sessions/#{routine["automation_origin"]["session_id"]}"
                  }
                >
                  Open chat
                </.dm_link>
              </p>
            </div>
            <.dm_badge size="sm" variant={if(enabled?, do: "success", else: "warning")}>
              {if enabled?, do: "Enabled", else: "Disabled"}
            </.dm_badge>
          </div>

          <dl class="grid grid-cols-1 gap-2 text-sm sm:grid-cols-2">
            <div>
              <dt class="text-on-surface-variant">Next run</dt>
              <dd>
                {if enabled?, do: format_time(routine["next_run_at"]), else: "Paused"}
              </dd>
            </div>
            <div>
              <dt class="text-on-surface-variant">Last result</dt>
              <dd>
                {routine["last_status"] || "No runs yet"}
                <span :if={routine["last_run_at"]}> · {format_time(routine["last_run_at"])}</span>
              </dd>
            </div>
          </dl>

          <div class="flex flex-wrap justify-end gap-2">
            <.dm_btn
              type="button"
              size="sm"
              phx-click="run_history"
              phx-value-source={routine["source"]}
              phx-value-id={routine["id"]}
              disabled={@busy}
            >
              {if history_for?(@history, routine), do: "Refresh history", else: "Run history"}
            </.dm_btn>
            <.dm_btn
              type="button"
              variant="primary"
              size="sm"
              phx-click="run_schedule"
              phx-value-source={routine["source"]}
              phx-value-id={routine["id"]}
              disabled={@busy || !enabled?}
            >
              Run now
            </.dm_btn>
            <.dm_btn
              type="button"
              size="sm"
              phx-click="set_schedule_enabled"
              phx-value-source={routine["source"]}
              phx-value-id={routine["id"]}
              phx-value-enabled={if(enabled?, do: "false", else: "true")}
              disabled={@busy}
            >
              {if enabled?, do: "Disable", else: "Enable"}
            </.dm_btn>
          </div>
          <.run_history :if={history_for?(@history, routine)} history={@history} busy={@busy} />
        </li>
      </ul>
    </section>
    """
  end

  defp run_history(assigns) do
    ~H"""
    <section
      aria-label="Run history"
      class="min-w-0 space-y-2 rounded-md border border-outline-variant p-3"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h5 class="font-semibold">Run history</h5>
        <.dm_btn type="button" size="sm" phx-click="close_history" disabled={@busy}>Close</.dm_btn>
      </div>
      <p :if={@history.runs == []} class="text-sm text-on-surface-variant">No recorded runs.</p>
      <ol class="divide-y divide-outline-variant text-sm">
        <li :for={run <- @history.runs} id={"automation-run-#{run.id}"} class="space-y-1 py-2">
          <div class="flex flex-wrap items-center gap-x-2 gap-y-1">
            <time datetime={run.finished_at} class="text-on-surface-variant">{format_time(
              run.finished_at
            )}</time>
            <span>{run.status}</span>
            <span :if={run[:automation_context]}>{context_label(run.automation_context)}</span>
            <span :if={run[:automation_delivery]}>{delivery_label(run.automation_delivery)}</span>
            <.dm_link
              :if={is_binary(run.session_id)}
              navigate={~p"/agent/agents/#{@history.requester.name}/sessions/#{run.session_id}"}
              class="underline"
            >
              View run
            </.dm_link>
          </div>
          <p class="whitespace-pre-wrap [overflow-wrap:anywhere]">{run_text(run)}</p>
        </li>
      </ol>
      <.dm_btn :if={@history.has_more} type="button" size="sm" phx-click="older_runs" disabled={@busy}>
        Older runs
      </.dm_btn>
    </section>
    """
  end

  defp run_text(run) do
    field = if run.summary, do: :summary, else: :error
    text = run[field] || ""
    if run.truncated[field], do: text <> "…", else: text
  end

  defp context_label(%{"status" => "empty"}), do: "No previous result"
  defp context_label(%{"status" => "unavailable"}), do: "Previous result unavailable"
  defp context_label(%{"truncated" => true}), do: "Used previous result (truncated)"
  defp context_label(_), do: "Used previous result"

  defp delivery_label(%{"suppression_reason" => "baseline"}), do: "Quiet · Initial result"

  defp delivery_label(%{"suppression_reason" => "unchanged", "condition" => "failed"}),
    do: "Quiet · Check still failing"

  defp delivery_label(%{"suppression_reason" => "unchanged", "condition" => "alert"}),
    do: "Quiet · Alert unchanged"

  defp delivery_label(%{"suppression_reason" => "unchanged"}), do: "Quiet · Unchanged"

  defp delivery_label(%{"notification_reason" => "failed", "status" => status}),
    do: "Check failed · #{String.replace(status, "_", " ")}"

  defp delivery_label(%{"notification_reason" => reason, "status" => status}),
    do: "#{String.capitalize(reason)} · #{String.replace(status, "_", " ")}"

  defp delivery_label(delivery), do: delivery["status"]

  defp schedule_label(%{"kind" => "cron", "expr" => expr} = schedule, tz),
    do: schedule_label(expr, schedule["tz"] || tz)

  defp schedule_label(%{"kind" => "at", "at" => at}, _tz), do: format_time(at)
  defp schedule_label(%{"kind" => "every", "everyMs" => period}, _tz), do: "Every #{period} ms"
  defp schedule_label(expr, tz) when is_binary(expr), do: "#{expr} · #{tz || "UTC"}"
  defp schedule_label(_schedule, _tz), do: "—"

  defp format_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _offset} -> Calendar.strftime(time, "%Y-%m-%d %H:%M:%S UTC")
      _ -> "—"
    end
  end

  defp format_time(_value), do: "—"
end
