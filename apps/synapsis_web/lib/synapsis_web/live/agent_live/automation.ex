defmodule SynapsisWeb.AgentLive.Automation do
  @moduledoc false
  use SynapsisWeb, {:live_view, layout: false}

  alias Synapsis.{AgentConfigs, RoutineSchedule}
  alias Synapsis.Agent.Routines
  alias Synapsis.Config.Store

  @impl true
  def mount(_params, %{"agent_id" => agent_id}, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Synapsis.PubSub, "agent:daemon")

    {:ok,
     socket
     |> assign(agent_id: agent_id, form: nil, busy: false, message: nil)
     |> refresh()}
  end

  @impl true
  def handle_event("add_schedule", _params, %{assigns: %{busy: false, form: nil}} = socket) do
    {:noreply,
     assign(socket, form: schedule_form(%{"schedule" => "", "prompt" => ""}), message: nil)}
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
    socket = assign(socket, form: schedule_form(Map.take(params, ["schedule", "prompt"])))

    case schedule_attrs(time, prompt) do
      {:ok, attrs} ->
        run_action(socket, :create, fn ->
          Store.with_write_lock(fn ->
            with %{name: name} <- AgentConfigs.get(agent_id) || {:error, :agent_unavailable} do
              Routines.create(Map.put(attrs, "agent_name", name))
            end
          end)
        end)

      {:error, reason} ->
        {:noreply, assign(socket, message: {:error, error_message(reason)})}
    end
  end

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
        %{assigns: %{agent_id: agent_id, busy: false}} = socket
      )
      when enabled in ["true", "false"] do
    enabled? = enabled == "true"
    target = {source, id}

    run_action(socket, {:enabled, enabled?}, fn ->
      Store.with_write_lock(fn ->
        with %{name: name} <- AgentConfigs.get(agent_id) || {:error, :agent_unavailable},
             {:ok, routine} <- Routines.get(target),
             true <- agent_name(routine) == name do
          Routines.update(target, %{"enabled" => enabled?})
        else
          false -> {:error, :not_found}
          {:error, _} = error -> error
        end
      end)
    end)
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:agent_daemon_event, %{event: "agent.routine.updated"}}, socket) do
    {:noreply, refresh(socket)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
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

  defp refresh(socket) do
    case AgentConfigs.get(socket.assigns.agent_id) do
      %{name: name} ->
        assign(socket,
          agent_available: true,
          routines: Enum.filter(Routines.list(), &(agent_name(&1) == name))
        )

      nil ->
        assign(socket, agent_available: false, routines: [])
    end
  end

  defp agent_name(routine), do: routine["agent_name"] || "main"

  defp schedule_form(params), do: to_form(params, as: :routine)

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

  defp error_message(:schedule),
    do: "Enter a UTC cron expression or a date and time with a UTC offset."

  defp error_message(:past_schedule), do: "Choose a future execution time."
  defp error_message(:invalid_prompt), do: "Enter task content of 1 to 4,000 characters."
  defp error_message(:agent_unavailable), do: "This Agent is no longer available."
  defp error_message(:not_found), do: "This automation is no longer assigned to this Agent."
  defp error_message(:disabled), do: "Enable the automation before running it."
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
        <div class="flex flex-wrap justify-end gap-2">
          <.dm_btn type="button" size="sm" phx-click="cancel_schedule" disabled={@busy}>
            Cancel
          </.dm_btn>
          <.dm_btn type="submit" variant="primary" size="sm" disabled={@busy}>Add schedule</.dm_btn>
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
        </li>
      </ul>
    </section>
    """
  end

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
