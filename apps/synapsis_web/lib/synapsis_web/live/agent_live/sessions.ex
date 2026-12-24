defmodule SynapsisWeb.AgentLive.Sessions do
  @moduledoc "Chat interface for a named agent with session sidebar and PubSub streaming."
  use SynapsisWeb, {:live_view, log: false}
  require Logger

  import SynapsisWeb.AgentLive.Components, only: [agent_portrait: 1]

  alias Synapsis.{ContextWindow, Image, Providers, Sessions, VoiceSession}
  alias Synapsis.Agent.ModelOptions
  alias Synapsis.Agent.Tools.Approval
  alias Synapsis.Session.{Compactor, InputContext, PendingInputStore, Worker}
  alias SynapsisServer.VoiceImageController
  alias SynapsisWeb.AgentLive.LocalTaskPanel
  alias SynapsisWeb.{ChatBridge, AgentLive.SessionChat, ToolResultView}

  @running_statuses ~w(streaming tool_executing)

  @impl true
  def mount(%{"agent_id" => agent_id}, _session, socket) do
    agent_config = Synapsis.Agent.Resolver.resolve(agent_id)
    provider_configured? = agent_model_ready?(agent_config)

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Synapsis.PubSub, "heartbeat:notifications")
      Providers.subscribe()
      SynapsisLocalAgents.subscribe_all()
      Phoenix.PubSub.subscribe(Synapsis.PubSub, "agent:#{agent_id}:sessions")
    end

    {:ok,
     assign(socket,
       page_title: "#{String.capitalize(agent_id)} Agent",
       agent_id: agent_id,
       composer_host: to_string(:net_adm.localhost()),
       agent_config: agent_config,
       configured_models: Providers.configured_models(),
       provider_configured: provider_configured?,
       sessions: [],
       archived_sessions: [],
       current_session: nil,
       messages: [],
       context_usage: {0, 0},
       branch_prompt: nil,
       queued_inputs: [],
       streaming_text: "",
       reply_presentation: nil,
       streaming_reasoning: "",
       tool_calls: %{},
       permission_requests: [],
       subagent_roster: %{agents: []},
       runtime_permissions: [],
       user_questions: [],
       heartbeat_notifications: [],
       code_agent_sessions: %{},
       session_status: "idle",
       awaiting_session_idle: false,
       delete_session: nil,
       rename_session: nil,
       rename_error: nil,
       show_sidebar: false,
       react_chat: nil,
       react_chat_initial: nil,
       voice_chat: nil,
       voice_image_token: nil
     )}
  end

  @impl true
  def handle_params(%{"session_id" => session_id} = params, _uri, socket) do
    agent_id = params["agent_id"] || socket.assigns.agent_id
    socket = load_sessions(socket, agent_id)

    # Unsubscribe from previous session
    if old = socket.assigns.current_session do
      Phoenix.PubSub.unsubscribe(Synapsis.PubSub, "session:#{old.id}")

      if Sessions.voice?(old),
        do: Phoenix.PubSub.unsubscribe(Synapsis.PubSub, VoiceSession.chat_topic(old.id))
    end

    case Sessions.get(session_id) do
      {:ok, session} ->
        Phoenix.PubSub.subscribe(Synapsis.PubSub, "session:#{session.id}")

        if Sessions.voice?(session),
          do: Phoenix.PubSub.subscribe(Synapsis.PubSub, VoiceSession.chat_topic(session.id))

        voice_chat = load_voice_chat(socket, session)

        messages = if voice_chat, do: [], else: Sessions.get_messages(session.id)
        # ADR-006 B2: the live process is the read authority for current state,
        # so a fresh mount mid-turn shows the in-flight status/text; fall back to
        # the durable/DB status when the process is down.
        {status, in_flight, user_questions, roster, permissions, error, presentation} =
          live_session_state(session)

        messages =
          case socket.assigns.branch_prompt do
            %Synapsis.Message{session_id: ^session_id} = prompt
            when status in @running_statuses ->
              echo_prompt(messages, prompt)

            _ ->
              messages
          end

        {:noreply,
         assign(socket,
           agent_id: agent_id,
           current_session: session,
           delete_session: nil,
           rename_session: nil,
           rename_error: nil,
           session_access: Synapsis.Tool.Permission.session_config(session.id),
           show_sidebar: false,
           configured_models: Providers.configured_models(),
           messages: messages,
           context_usage: if(voice_chat, do: {0, 0}, else: Compactor.context_usage(session.id)),
           voice_chat: voice_chat,
           voice_image_token: if(voice_chat, do: VoiceImageController.token(session.id)),
           branch_prompt: nil,
           queued_inputs: PendingInputStore.queued_prompts(session.id),
           streaming_text: in_flight,
           reply_presentation: presentation,
           streaming_reasoning: "",
           tool_calls: %{},
           permission_requests: [],
           subagent_roster: roster,
           runtime_permissions: permissions,
           user_questions: user_questions,
           code_agent_sessions: %{},
           session_status: status,
           awaiting_session_idle: false
         )
         |> start_chat()
         |> then(fn socket ->
           if is_binary(error), do: put_flash(socket, :error, error), else: socket
         end)}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> assign(:current_session, nil)
         |> put_flash(:error, "Session not found")
         |> push_navigate(to: ~p"/agent/agents/#{agent_id}/sessions")}

      {:error, reason} ->
        # Storage layer unavailable (e.g. Concord not ready) — degrade instead of
        # crashing the LiveView mount.
        Logger.warning("session_load_failed", session_id: session_id, reason: inspect(reason))

        {:noreply,
         socket
         |> assign(
           agent_id: agent_id,
           current_session: nil,
           messages: [],
           queued_inputs: [],
           subagent_roster: %{agents: []},
           runtime_permissions: [],
           user_questions: []
         )
         |> put_flash(:error, "Could not load session — storage is temporarily unavailable")
         |> push_navigate(to: ~p"/agent/agents/#{agent_id}/sessions")}
    end
  end

  def handle_params(%{"agent_id" => agent_id}, uri, socket) do
    agent = Synapsis.Agent.Resolver.resolve(agent_id)

    if agent.kind == :host_voice and agent.enabled do
      case Sessions.create(agent_id, %{interactive: true}) do
        {:ok, session} ->
          {:noreply,
           push_navigate(socket, to: ~p"/agent/agents/#{agent_id}/sessions/#{session.id}")}

        {:error, _reason} ->
          {:noreply,
           socket
           |> refresh_model_catalog()
           |> put_flash(:error, "Could not open the Device Voice Agent conversation")}
      end
    else
      show_session_list(agent_id, uri, socket)
    end
  end

  defp show_session_list(agent_id, _uri, socket) do
    socket = load_sessions(socket, agent_id)

    if old = socket.assigns.current_session do
      Phoenix.PubSub.unsubscribe(Synapsis.PubSub, "session:#{old.id}")
    end

    {:noreply,
     assign(socket,
       agent_id: agent_id,
       current_session: nil,
       delete_session: nil,
       rename_session: nil,
       rename_error: nil,
       messages: [],
       branch_prompt: nil,
       queued_inputs: [],
       streaming_text: "",
       reply_presentation: nil,
       streaming_reasoning: "",
       tool_calls: %{},
       permission_requests: [],
       subagent_roster: %{agents: []},
       runtime_permissions: [],
       user_questions: [],
       session_status: "idle",
       react_chat: nil,
       react_chat_initial: nil,
       voice_chat: nil,
       voice_image_token: nil
     )}
  end

  defp refresh_model_catalog(socket) do
    agent_config = Synapsis.Agent.Resolver.resolve(socket.assigns.agent_id)

    assign(socket,
      agent_config: agent_config,
      provider_configured: agent_model_ready?(agent_config),
      configured_models: Providers.configured_models()
    )
  end

  @doc false
  def agent_model_ready?(%{
        kind: kind,
        provider: provider,
        voice_model: model,
        enabled: enabled
      })
      when kind in [:voice, :host_voice],
      do: enabled and is_binary(provider) and provider != "" and is_binary(model) and model != ""

  def agent_model_ready?(%{provider: provider}) when provider in [nil, ""], do: false

  def agent_model_ready?(agent_config) do
    model = agent_config.model || Providers.default_model(agent_config.provider)

    case Providers.get_runtime_by_name(agent_config.provider) do
      {:ok, provider} -> Providers.model_runtime_available?(provider, model)
      {:error, :provider_unavailable} -> false
      {:error, :not_found} -> true
    end
  end

  # ADR-006 B2: resolve status, in-flight text and pending questions from the live read authority
  # (the running session process), falling back to Concord's durable snapshot
  # and finally the DB status. Returns UI status vocabulary ("idle"/"streaming").
  defp live_session_state(session) do
    case Synapsis.Session.Read.live_snapshot(session.id) do
      {:live, %{status: status, in_flight_text: text} = snapshot} ->
        {live_status_string(status), text || "", public_user_questions(snapshot),
         Map.get(snapshot, :subagents, %{agents: []}),
         Map.get(snapshot, :runtime_permissions, []), Map.get(snapshot, :error),
         Map.get(snapshot, :reply_presentation)}

      {:durable, %{meta: %{status: status}}} when is_binary(status) ->
        {status, "", [], %{agents: []}, [], nil, nil}

      _ ->
        {session.status || "idle", "", [], %{agents: []}, [], nil, nil}
    end
  end

  defp live_status_string(:running), do: "streaming"
  defp live_status_string(:waiting), do: "idle"
  defp live_status_string(other), do: to_string(other)

  # --- Events ---

  @max_content_bytes 256_000

  @impl true
  def handle_event(event, params, socket)
      when event in ~w(chat.send chat.stop chat.retry chat.action chat.sync) do
    request_id = params["request_id"]

    cond do
      not ChatBridge.valid_scope?(socket, params) or is_nil(socket.assigns.current_session) ->
        {:reply, %{status: "error", message: "Conversation changed"}, socket}

      event != "chat.sync" and host_history?(socket.assigns) ->
        {:reply, %{status: "error", message: "Device Voice Agent history is read-only"}, socket}

      not is_nil(request_id) and
          (not is_binary(request_id) or byte_size(request_id) > 128) ->
        {:reply, %{status: "error", message: "Invalid request ID"}, socket}

      true ->
        case ChatBridge.request_reply(socket, request_id) do
          nil ->
            {reply, socket} = chat_event(event, params, socket)
            socket = ChatBridge.remember_request(socket, request_id, reply)
            {:reply, reply, sync_chat(socket)}

          reply ->
            {:reply, reply, socket}
        end
    end
  end

  def handle_event(event, params, socket) do
    if host_history?(socket.assigns) and
         event not in ~w(toggle_sidebar switch_session create_session cancel_delete_session) do
      {:noreply, put_flash(socket, :error, "Device Voice Agent history is read-only")}
    else
      {:noreply, socket} = handle_session_event(event, params, socket)
      {:noreply, sync_chat(socket)}
    end
  end

  defp chat_event("chat.sync", _params, socket) do
    socket = assign(socket, :voice_chat, load_voice_chat(socket, socket.assigns.current_session))
    {%{status: "ok"}, socket |> refresh_user_questions() |> sync_chat() |> ChatBridge.snapshot()}
  end

  defp chat_event("chat.send", params, socket) do
    with true <-
           Sessions.voice?(socket.assigns.current_session) or
             socket.assigns.react_chat.admission.canSubmit,
         true <- is_binary(params["request_id"]) and params["request_id"] != "",
         {:ok, images} <- Image.decode_payloads(params["images"] || []) do
      submit_message(params["text"], images, socket)
    else
      {:error, {_reason, message}} -> {%{status: "error", message: message}, socket}
      _ -> {%{status: "error", message: "Message cannot be sent"}, socket}
    end
  end

  defp chat_event("chat.stop", _params, socket) do
    if running_session_status?(socket.assigns.session_status) do
      case operation_reply(Sessions.cancel(socket.assigns.current_session.id), socket) do
        {%{status: "ok"} = reply, socket} -> {reply, assign(socket, :user_questions, [])}
        result -> result
      end
    else
      {%{status: "error", message: "Session is not running"}, socket}
    end
  end

  defp chat_event("chat.retry", _params, socket) do
    if socket.assigns.react_chat.admission.canRetry do
      operation_reply(Sessions.retry(socket.assigns.current_session.id), socket)
    else
      {%{status: "error", message: "Session cannot be retried"}, socket}
    end
  end

  defp chat_event("chat.action", %{"action" => "switch_model"} = params, socket) do
    session = socket.assigns.current_session
    catalog = Providers.configured_models()
    socket = assign(socket, :configured_models, catalog)
    models = ModelOptions.choices(socket.assigns.agent_config, catalog)

    model = Enum.find(models, &(&1.id == params["model_id"]))

    cond do
      Sessions.voice?(session) ->
        {%{status: "error", message: "Voice models are configured in agent settings"}, socket}

      socket.assigns.awaiting_session_idle or
          running_session_status?(socket.assigns.session_status) ->
        model_switch_error(:session_busy, socket)

      is_nil(model) ->
        model_switch_error(:model_unavailable, socket)

      true ->
        case Sessions.switch_model(session.id, model.provider, model.model) do
          :ok -> {%{status: "ok"}, maybe_refresh_current_session(socket)}
          {:error, reason} -> model_switch_error(reason, socket)
        end
    end
  end

  defp chat_event("chat.action", %{"action" => "steer", "text" => text}, socket)
       when is_binary(text) do
    text = String.trim(text)

    if running_session_status?(socket.assigns.session_status) and
         socket.assigns.user_questions == [] and text != "" and
         byte_size(text) <= @max_content_bytes do
      operation_reply(Sessions.steer_message(socket.assigns.current_session.id, text), socket)
    else
      {%{status: "error", message: "Session cannot be steered"}, socket}
    end
  end

  defp chat_event("chat.action", %{"action" => action, "input_id" => id}, socket)
       when action in ~w(remove_queued steer_queued) and is_binary(id) do
    session_id = socket.assigns.current_session.id
    item = Enum.find(socket.assigns.react_chat.metadata.queue, &(&1.id == id))

    cond do
      is_nil(item) ->
        {%{status: "error", message: "Message is no longer queued"}, socket}

      action == "remove_queued" ->
        queued_input_reply(Sessions.remove_queued_input(session_id, id), id, socket)

      item.steerable and socket.assigns.react_chat.admission.canSteer ->
        queued_input_reply(Sessions.steer_queued_input(session_id, id), id, socket)

      true ->
        {%{status: "error", message: "Message cannot be steered"}, socket}
    end
  end

  defp chat_event(
         "chat.action",
         %{"action" => "answer_question", "ref" => ref, "response" => response} = params,
         socket
       ) do
    valid? =
      is_binary(params["request_id"]) and params["request_id"] != "" and
        is_binary(ref) and ref != "" and byte_size(ref) <= 128 and
        is_binary(response) and String.trim(response) != "" and
        byte_size(response) <= @max_content_bytes

    if valid? do
      case answer_question(socket.assigns.current_session.id, ref, response) do
        :ok ->
          {%{status: "ok"}, refresh_user_questions(socket)}

        {:error, :question_not_pending} ->
          {%{status: "error", message: "Question is no longer pending"},
           refresh_user_questions(socket)}

        _ ->
          {%{status: "error", message: "Question could not be answered"}, socket}
      end
    else
      {%{status: "error", message: "Invalid question response"}, socket}
    end
  end

  defp chat_event("chat.action", %{"action" => action, "message_id" => id} = params, socket)
       when action in ~w(edit_message fork_message retry_message) and is_binary(id) do
    source = socket.assigns.current_session

    with true <- is_binary(params["request_id"]) and params["request_id"] != "",
         true <- message_action_available?(socket, id, action),
         message <- Enum.find(socket.assigns.messages, &(&1.id == id)),
         {:ok, input} <- SessionChat.user_prompt_input(message),
         {:ok, prompt} <- branch_prompt(action, params, input),
         {:ok, branch} <-
           Sessions.fork(source.id, at_message: id, include_message: is_nil(prompt)) do
      publish_message_branch(socket, branch, prompt)
    else
      {:error, :invalid_message} ->
        {%{status: "error", message: "Enter a message within the size limit"}, socket}

      {:error, _reason} ->
        {%{status: "error", message: "Could not create a session at this message"}, socket}

      _ ->
        {%{status: "error", message: "Message action is unavailable"}, socket}
    end
  end

  defp chat_event("chat.action", %{"action" => "regenerate", "message_id" => id}, socket) do
    valid? = Enum.any?(socket.assigns.messages, &(&1.id == id and &1.role == "assistant"))

    if valid? and socket.assigns.session_status == "idle" and
         not subagents_enabled?(socket.assigns.current_session) do
      case Sessions.regenerate(socket.assigns.current_session.id, id) do
        :ok ->
          {%{status: "ok"},
           assign(socket,
             session_status: "streaming",
             messages: Sessions.get_messages(socket.assigns.current_session.id),
             context_usage: Compactor.context_usage(socket.assigns.current_session.id),
             streaming_text: "",
             streaming_reasoning: "",
             tool_calls: %{}
           )}

        result ->
          operation_reply(result, socket)
      end
    else
      {%{status: "error", message: "Response cannot be regenerated"}, socket}
    end
  end

  defp chat_event(
         "chat.action",
         %{"action" => action, "tool_use_id" => id, "message_id" => message_id},
         socket
       )
       when action in ~w(approve_tool deny_tool) do
    valid? =
      message_id == SessionChat.live_id(socket.assigns.current_session.id) and
        Enum.any?(socket.assigns.permission_requests, &(&1.tool_use_id == id))

    if valid? do
      result =
        if action == "approve_tool",
          do: Sessions.approve_tool(socket.assigns.current_session.id, id),
          else: Sessions.deny_tool(socket.assigns.current_session.id, id)

      case operation_reply(result, socket) do
        {%{status: "ok"} = reply, socket} ->
          {reply,
           update(
             socket,
             :permission_requests,
             &Enum.reject(&1, fn request -> request.tool_use_id == id end)
           )}

        result ->
          result
      end
    else
      {%{status: "error", message: "Permission request is no longer pending"}, socket}
    end
  end

  defp chat_event("chat.action", %{"action" => "dismiss_heartbeat", "message_id" => id}, socket) do
    if Enum.any?(socket.assigns.heartbeat_notifications, &("heartbeat-#{&1.id}" == id)) do
      {%{status: "ok"},
       update(
         socket,
         :heartbeat_notifications,
         &Enum.reject(&1, fn notification -> "heartbeat-#{notification.id}" == id end)
       )}
    else
      {%{status: "error", message: "Notification is no longer available"}, socket}
    end
  end

  defp chat_event(_event, _params, socket),
    do: {%{status: "error", message: "Unsupported chat action"}, socket}

  defp model_switch_error(reason, socket) do
    message =
      case reason do
        :session_busy ->
          "Wait for the session to become idle before switching models"

        {:history_incompatible, _} ->
          "Session history cannot be sent to this model"

        :db_update_failed ->
          "Failed to save the session model"

        reason when reason in [:model_unavailable, :provider_unavailable] ->
          "Selected model is unavailable"

        _ ->
          "Failed to switch session model"
      end

    {%{status: "error", message: message}, socket}
  end

  defp operation_reply(:ok, socket), do: {%{status: "ok"}, socket}
  defp operation_reply({:ok, _result}, socket), do: {%{status: "ok"}, socket}

  defp operation_reply(_result, socket),
    do: {%{status: "error", message: "Session action failed"}, socket}

  defp message_action_available?(socket, message_id, action) do
    case Enum.find(socket.assigns.react_chat.messages, &(&1.id == message_id)) do
      %{actions: actions} ->
        Enum.any?(actions, &(&1.id == action and not Map.get(&1, :disabled, false)))

      nil ->
        false
    end
  end

  defp branch_prompt("fork_message", _params, _input), do: {:ok, nil}

  defp branch_prompt("retry_message", _params, {text, images}),
    do: validate_branch_prompt(text, images)

  defp branch_prompt("edit_message", %{"text" => text}, {_original, images}) when is_binary(text),
    do: validate_branch_prompt(String.trim(text), images)

  defp branch_prompt(_action, _params, _input), do: {:error, :invalid_message}

  defp validate_branch_prompt(text, images) do
    if byte_size(text) <= @max_content_bytes and (String.trim(text) != "" or images != []),
      do: {:ok, {text, images}},
      else: {:error, :invalid_message}
  end

  defp publish_message_branch(socket, branch, prompt) do
    result =
      case prompt do
        nil -> {:ok, nil}
        {text, images} -> send_operator_message(branch.id, text, images)
      end

    case result do
      {:ok, submitted} ->
        {%{status: "ok"},
         socket
         |> assign(:branch_prompt, submitted)
         |> push_patch(to: ~p"/agent/agents/#{branch.agent}/sessions/#{branch.id}")}

      {:error, reason} ->
        Logger.warning("message_branch_send_failed",
          session_id: branch.id,
          reason: inspect(reason)
        )

        message =
          if reason in [:unknown_outcome, :timeout, :worker_timeout, :worker_unavailable],
            do: "New session created. Check it to confirm whether the message was sent.",
            else: "New session created. Could not send the message."

        {%{status: "error", message: message}, load_sessions(socket, socket.assigns.agent_id)}
    end
  end

  defp queued_input_reply(result, id, socket) do
    drop = fn socket ->
      update(socket, :queued_inputs, &Enum.reject(&1, fn i -> i.id == id end))
    end

    case result do
      :ok ->
        {%{status: "ok"}, drop.(socket)}

      # Started or withdrawn elsewhere; the started turn or broadcast owns it now.
      {:error, :input_not_queued} ->
        {%{status: "error", message: "Message is no longer queued"}, drop.(socket)}

      {:error, :not_steerable} ->
        {%{status: "error", message: "Messages with images cannot steer"}, socket}

      _ ->
        {%{status: "error", message: "Queued message action failed"}, socket}
    end
  end

  defp handle_session_event("toggle_subagents", _params, socket) do
    case socket.assigns.current_session do
      nil ->
        {:noreply, socket}

      session ->
        case Worker.set_subagents(session.id, not subagents_enabled?(session)) do
          {:ok, updated} ->
            {:noreply, assign(socket, :current_session, updated)}

          {:error, _} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               "Subagents can be changed when the session and its agents are idle"
             )}
        end
    end
  end

  defp handle_session_event(
         "resolve_runtime_permission",
         %{"interaction-id" => id, "decision" => decision},
         socket
       )
       when decision in ["allow", "deny"] do
    pending? = Enum.any?(socket.assigns.runtime_permissions, &(&1.interaction_id == id))

    if socket.assigns.current_session && pending? do
      case Worker.resolve_runtime(socket.assigns.current_session.id, id, decision == "allow") do
        :ok ->
          {:noreply, socket}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "This approval is no longer available")}
      end
    else
      {:noreply, put_flash(socket, :error, "This approval is no longer available")}
    end
  end

  defp handle_session_event("resolve_runtime_permission", _params, socket),
    do: {:noreply, put_flash(socket, :error, "Invalid approval decision")}

  defp handle_session_event("send_message", %{"value" => content, "images" => images}, socket) do
    send_message_with_images(content, images, socket)
  end

  defp handle_session_event("send_message", %{"content" => content, "images" => images}, socket) do
    send_message_with_images(content, images, socket)
  end

  defp handle_session_event("send_message", %{"value" => content}, socket) do
    send_message(content, [], socket)
  end

  defp handle_session_event("send_message", %{"content" => content}, socket) do
    send_message(content, [], socket)
  end

  defp handle_session_event("image_attachment_error", _params, socket) do
    {:noreply, put_flash(socket, :error, "Could not read image attachment")}
  end

  defp handle_session_event("steer_message", %{"value" => content}, socket) do
    steer_message(content, socket)
  end

  defp handle_session_event("steer_message", %{"content" => content}, socket) do
    steer_message(content, socket)
  end

  defp handle_session_event("toggle_sidebar", _params, socket) do
    {:noreply, assign(socket, :show_sidebar, !socket.assigns.show_sidebar)}
  end

  defp handle_session_event("create_session", _params, socket) do
    agent_id = socket.assigns.agent_id
    # Re-resolve to pick up any config changes saved from the setting page
    agent_config = Synapsis.Agent.Resolver.resolve(agent_id)
    provider = agent_config.provider || "anthropic"
    model = agent_config.model || Synapsis.Providers.default_model(provider)

    result =
      if agent_model_ready?(agent_config),
        do:
          Sessions.create(agent_id, %{
            provider: provider,
            model: model,
            agent: agent_id,
            interactive: true
          }),
        else: {:error, :model_unavailable}

    case result do
      {:ok, session} ->
        sessions = [session | Enum.reject(socket.assigns.sessions, &(&1.id == session.id))]

        {:noreply,
         socket
         |> assign(sessions: sessions)
         |> push_patch(to: ~p"/agent/agents/#{agent_id}/sessions/#{session.id}")}

      {:error, :model_unavailable} ->
        {:noreply,
         socket
         |> refresh_model_catalog()
         |> put_flash(
           :error,
           "Agent model #{provider}/#{model} is unavailable. Configure an available model in agent settings."
         )}

      {:error, reason} ->
        Logger.warning("session_create_failed", reason: inspect(reason))
        {:noreply, put_flash(socket, :error, "Failed to create session")}
    end
  end

  defp handle_session_event("fork_voice_session", _params, socket) do
    session = socket.assigns.current_session

    with true <- Sessions.voice?(session) and not Sessions.host_voice?(session),
         {:ok, branch} <- Sessions.fork(session.id) do
      {:noreply, push_patch(socket, to: ~p"/agent/agents/#{branch.agent}/sessions/#{branch.id}")}
    else
      _ -> {:noreply, put_flash(socket, :error, "Could not copy the voice conversation")}
    end
  end

  defp handle_session_event("switch_session", %{"id" => session_id}, socket) do
    agent_id = socket.assigns.agent_id
    {:noreply, push_patch(socket, to: ~p"/agent/agents/#{agent_id}/sessions/#{session_id}")}
  end

  defp handle_session_event("edit_session_title", %{"id" => session_id}, socket) do
    session = sidebar_session(socket, session_id)
    {:noreply, assign(socket, rename_session: session, rename_error: nil)}
  end

  defp handle_session_event("cancel_rename_session", _params, socket) do
    {:noreply, assign(socket, rename_session: nil, rename_error: nil)}
  end

  defp handle_session_event(
         "rename_session",
         %{"title" => title},
         %{assigns: %{rename_session: %{id: id}}} = socket
       )
       when is_binary(title) do
    title = String.trim(title)

    with true <- String.length(title) in 1..500,
         {:ok, updated} <- Sessions.update_title(id, title) do
      socket =
        if match?(%{id: ^id}, socket.assigns.current_session),
          do:
            update(
              socket,
              :current_session,
              &struct(
                &1,
                Map.take(updated, [:title, :title_source, :title_revision, :title_incarnation])
              )
            ),
          else: socket

      {:noreply,
       socket
       |> assign(rename_session: nil, rename_error: nil)
       |> load_sessions(socket.assigns.agent_id)}
    else
      false ->
        {:noreply, assign(socket, :rename_error, "Enter a title from 1 to 500 characters.")}

      {:error, _} ->
        {:noreply, assign(socket, :rename_error, "Could not rename the session.")}
    end
  end

  defp handle_session_event("rename_session", _params, socket), do: {:noreply, socket}

  defp handle_session_event("fork_session", %{"id" => session_id}, socket) do
    with %Synapsis.Session{} <- sidebar_session(socket, session_id),
         {:ok, branch} <- Sessions.fork(session_id) do
      {:noreply, push_patch(socket, to: ~p"/agent/agents/#{branch.agent}/sessions/#{branch.id}")}
    else
      _ -> {:noreply, put_flash(socket, :error, "Could not fork the session")}
    end
  end

  defp handle_session_event(event, %{"id" => session_id}, socket)
       when event in ~w(archive_session restore_session) do
    archived? = event == "archive_session"
    agent_id = socket.assigns.agent_id

    with %Synapsis.Session{} = session <- sidebar_session(socket, session_id),
         :ok <- Sessions.set_archived(session, archived?) do
      if archived? and match?(%{id: ^session_id}, socket.assigns.current_session) do
        {:noreply, push_navigate(socket, to: ~p"/agent/agents/#{agent_id}/sessions")}
      else
        {:noreply, load_sessions(socket, agent_id)}
      end
    else
      _ ->
        message =
          if archived?, do: "Could not archive the session", else: "Could not restore the session"

        {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp handle_session_event("confirm_delete_session", %{"id" => session_id}, socket) do
    {:noreply, assign(socket, :delete_session, sidebar_session(socket, session_id))}
  end

  defp handle_session_event("cancel_delete_session", _params, socket) do
    {:noreply, assign(socket, :delete_session, nil)}
  end

  defp handle_session_event(
         "delete_session",
         %{"id" => session_id},
         %{assigns: %{delete_session: %{id: session_id}}} = socket
       ) do
    agent_id = socket.assigns.agent_id

    case Sessions.delete(session_id) do
      {:ok, _session_id} ->
        socket = socket |> assign(:delete_session, nil) |> load_sessions(agent_id)

        if socket.assigns.current_session && socket.assigns.current_session.id == session_id do
          {:noreply,
           socket
           |> push_navigate(to: ~p"/agent/agents/#{agent_id}/sessions")}
        else
          {:noreply, socket}
        end

      {:error, :not_found} ->
        {:noreply,
         socket
         |> assign(:delete_session, nil)
         |> load_sessions(agent_id)
         |> put_flash(:error, "Session not found")}

      {:error, reason} ->
        Logger.warning("session_delete_failed", session_id: session_id, reason: inspect(reason))

        {:noreply,
         socket
         |> assign(:delete_session, nil)
         |> put_flash(:error, "Failed to delete session")}
    end
  end

  defp handle_session_event("delete_session", _params, socket), do: {:noreply, socket}

  defp handle_session_event("cancel_stream", _params, socket) do
    if session = socket.assigns.current_session do
      Sessions.cancel(session.id)
    end

    {:noreply, assign(socket, :user_questions, [])}
  end

  defp handle_session_event("retry", _params, socket) do
    if session = socket.assigns.current_session do
      Sessions.retry(session.id)
    end

    {:noreply, socket}
  end

  defp handle_session_event("regenerate", %{"id" => message_id}, socket) do
    case socket.assigns.current_session do
      nil ->
        {:noreply, socket}

      session ->
        socket =
          socket
          |> assign(:session_status, "streaming")
          |> assign(:tool_calls, %{})

        case Sessions.regenerate(session.id, message_id) do
          :ok ->
            {:noreply,
             assign(socket,
               messages: Sessions.get_messages(session.id),
               context_usage: Compactor.context_usage(session.id)
             )}

          {:error, reason} ->
            Logger.warning("session_regenerate_failed",
              session_id: session.id,
              reason: inspect(reason)
            )

            {:noreply,
             socket
             |> assign(:session_status, "idle")
             |> assign(:messages, Sessions.get_messages(session.id))
             |> put_flash(:error, "Could not regenerate response")}
        end
    end
  end

  defp handle_session_event("approve_tool", %{"tool-use-id" => tool_use_id}, socket) do
    if session = socket.assigns.current_session do
      Sessions.approve_tool(session.id, tool_use_id)
    end

    requests = Enum.reject(socket.assigns.permission_requests, &(&1.tool_use_id == tool_use_id))
    {:noreply, assign(socket, :permission_requests, requests)}
  end

  defp handle_session_event("deny_tool", %{"tool-use-id" => tool_use_id}, socket) do
    if session = socket.assigns.current_session do
      Sessions.deny_tool(session.id, tool_use_id)
    end

    requests = Enum.reject(socket.assigns.permission_requests, &(&1.tool_use_id == tool_use_id))
    {:noreply, assign(socket, :permission_requests, requests)}
  end

  defp handle_session_event("dismiss_heartbeat", %{"id" => id_str}, socket) do
    case Integer.parse(id_str) do
      {id, ""} ->
        {:noreply,
         update(socket, :heartbeat_notifications, fn notifs ->
           Enum.reject(notifs, &(&1.id == id))
         end)}

      _ ->
        {:noreply, socket}
    end
  end

  defp send_message_with_images(content, images, socket) do
    case Image.decode_payloads(images) do
      {:ok, image_parts} -> send_message(content, image_parts, socket)
      {:error, {_reason, message}} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp send_message(content, image_parts, socket) do
    {_reply, socket} = submit_message(content, image_parts, socket)
    {:noreply, socket}
  end

  defp submit_message(content, image_parts, socket)
       when is_binary(content) and is_list(image_parts) do
    content = String.trim(content)

    cond do
      (content == "" and image_parts == []) or is_nil(socket.assigns.current_session) ->
        {%{status: "error", message: "Enter a message or attach an image"}, socket}

      byte_size(content) > @max_content_bytes ->
        {%{status: "error", message: "Message too large"},
         put_flash(socket, :error, "Message too large")}

      Sessions.voice?(socket.assigns.current_session) ->
        submit_voice_message(socket, content, image_parts)

      true ->
        session_id = socket.assigns.current_session.id
        running? = running_session_status?(socket.assigns.session_status)

        case send_operator_message(session_id, content, image_parts) do
          {:ok, submitted} ->
            socket =
              if running? do
                socket
              else
                socket
                |> update(:messages, &echo_prompt(&1, submitted))
                |> assign(session_status: "streaming", tool_calls: %{})
              end

            {%{status: "ok"}, push_event(socket, "clear_chat_input", %{})}

          {:error, reason} ->
            Logger.warning("session_send_failed", session_id: session_id, reason: inspect(reason))

            if running? do
              {%{status: "error", message: "Failed to queue message"},
               put_flash(socket, :error, "Failed to queue message")}
            else
              {%{status: "error", message: "Failed to send message"},
               socket
               |> assign(:messages, Sessions.get_messages(session_id))
               |> assign(:session_status, "error")
               |> put_flash(:error, "Failed to send message")}
            end
        end
    end
  end

  defp submit_message(_content, _image_parts, socket),
    do: {%{status: "error", message: "Invalid message"}, socket}

  defp submit_voice_message(socket, text, images) do
    case VoiceSession.submit(socket.assigns.current_session.id, text, images) do
      :ok ->
        {%{status: "ok"}, socket}

      {:error, :voice_offline} ->
        {%{status: "error", message: "Start a call to send a message"}, socket}

      {:error, :unsupported_voice_image} ->
        {%{status: "error", message: "Use PNG, JPEG or WebP images"}, socket}

      {:error, :voice_message_too_large} ->
        {%{status: "error", message: "Message and images are too large for the voice call"},
         socket}

      {:error, :voice_delegate_unavailable} ->
        {%{
           status: "error",
           message: "To send an image, select a delegate Agent and enable spawn_agent."
         }, socket}

      {:error, :voice_delegate_busy} ->
        {%{status: "error", message: "The delegate is busy. Try again when a task finishes."},
         socket}

      {:error, :voice_input_queue_full} ->
        {%{status: "error", message: "The call's message queue is full"}, socket}

      {:error, _} ->
        {%{status: "error", message: "Failed to send message to the call"}, socket}
    end
  end

  defp send_operator_message(session_id, content, image_parts) do
    with {:ok, input_context} <-
           InputContext.capture_operator(session_id, %{
             requester_id: Approval.operator_id(),
             origin: "liveview"
           }),
         :ok <- Sessions.send_message(session_id, content, image_parts, input_context) do
      {:ok,
       %Synapsis.Message{
         id: input_context["input_id"],
         session_id: session_id,
         role: "user",
         parts: optimistic_user_parts(content, image_parts),
         inserted_at: DateTime.utc_now()
       }}
    end
  end

  defp echo_prompt(messages, prompt) do
    if Enum.any?(messages, &(&1.id == prompt.id)), do: messages, else: messages ++ [prompt]
  end

  defp optimistic_user_parts("", [_image | _] = image_parts), do: image_parts

  defp optimistic_user_parts(content, image_parts),
    do: [%Synapsis.Part.Text{content: content} | image_parts]

  defp steer_message(content, socket) when is_binary(content) do
    content = String.trim(content)

    cond do
      content == "" or is_nil(socket.assigns.current_session) ->
        {:noreply, socket}

      not running_session_status?(socket.assigns.session_status) or
          socket.assigns.user_questions != [] ->
        {:noreply, socket}

      byte_size(content) > @max_content_bytes ->
        {:noreply, put_flash(socket, :error, "Message too large")}

      true ->
        session_id = socket.assigns.current_session.id

        case Sessions.steer_message(session_id, content) do
          :ok ->
            {:noreply, socket}

          {:error, reason} ->
            Logger.warning("session_steer_failed",
              session_id: session_id,
              reason: inspect(reason)
            )

            {:noreply, put_flash(socket, :error, "Failed to steer session")}
        end
    end
  end

  defp steer_message(_content, socket), do: {:noreply, socket}

  # --- PubSub handle_info ---

  @impl true
  def handle_info({:local_task_changed, id}, socket) do
    if match?(%{id: ^id}, socket.assigns.current_session), do: update_tasks(socket, :refresh)
    {:noreply, socket}
  end

  def handle_info(
        {:local_agent_event, %{type: :status, agent_id: id, data: %{state: :running}}},
        socket
      ) do
    update_tasks(socket, {:ready, id})
    {:noreply, socket}
  end

  def handle_info({:local_agent_event, _}, socket), do: {:noreply, socket}

  def handle_info(
        {"session_title_updated", %{session_id: id, title_revision: revision} = event},
        socket
      ) do
    event =
      case Synapsis.Session.Titles.project(id, %{}) do
        {:ok, %{title_incarnation: incarnation, title_revision: current_revision} = projected}
        when incarnation == event.title_incarnation and current_revision >= revision ->
          Map.put(projected, :session_id, id)

        _ ->
          nil
      end

    update_title = fn session ->
      if session && event && session.id == id &&
           session.title_incarnation in [nil, event[:title_incarnation]] &&
           event.title_revision > (session.title_revision || 0),
         do:
           struct(
             session,
             Map.take(event, [:title, :title_source, :title_revision, :title_incarnation])
           ),
         else: session
    end

    {:noreply,
     socket
     |> update(:current_session, update_title)
     |> update(:sessions, &Enum.map(&1, update_title))
     |> update(:archived_sessions, &Enum.map(&1, update_title))}
  end

  def handle_info({"text_delta", %{reply_presentation: presentation, text: text}}, socket)
      when is_map(presentation) and is_binary(text) do
    case accept_reply_presentation(socket, presentation) do
      {:ok, socket} ->
        {:noreply, socket |> update(:streaming_text, &(&1 <> text)) |> sync_chat()}

      :stale ->
        {:noreply, socket}
    end
  end

  def handle_info({"reply_presentation", presentation}, socket) when is_map(presentation) do
    case accept_reply_presentation(socket, presentation) do
      {:ok, socket} -> {:noreply, sync_chat(socket)}
      :stale -> {:noreply, socket}
    end
  end

  def handle_info({"text_delta", %{text: text}}, socket) when is_binary(text) do
    if socket.assigns.current_session do
      socket = socket |> assign(:reply_presentation, nil) |> sync_chat()
      id = SessionChat.live_id(socket.assigns.current_session.id)

      socket =
        if Enum.any?(socket.assigns.react_chat.messages, &(&1.id == id)) do
          socket
        else
          socket |> assign(:session_status, "streaming") |> sync_chat()
        end

      {:noreply,
       socket
       |> update(:streaming_text, &(&1 <> text))
       |> ChatBridge.delta(id, text)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(
        {:voice_chat, id, %{revision: revision} = snapshot},
        %{assigns: %{current_session: %{id: id}, voice_chat: %{revision: previous}}} = socket
      )
      when revision > previous do
    {:noreply, socket |> assign(:voice_chat, snapshot) |> sync_chat()}
  end

  def handle_info({:voice_chat, _, _}, socket), do: {:noreply, socket}

  def handle_info({:provider_catalog_changed}, socket) do
    {:noreply, socket |> refresh_model_catalog() |> sync_chat()}
  end

  def handle_info(message, socket) do
    {:noreply, socket} = handle_session_info(message, socket)
    {:noreply, sync_chat(socket)}
  end

  defp handle_session_info({:ask_user, _ref, payload}, socket) do
    case socket.assigns.current_session do
      %{id: id} when not is_map_key(payload, :session_id) or payload.session_id == id ->
        {:noreply, refresh_user_questions(socket)}

      _ ->
        {:noreply, socket}
    end
  end

  defp handle_session_info({:ask_user_closed, _ref}, socket),
    do: {:noreply, refresh_user_questions(socket)}

  defp handle_session_info({"reasoning", %{text: text}}, socket) do
    {:noreply, update(socket, :streaming_reasoning, &(&1 <> text))}
  end

  defp handle_session_info({"tool_use", %{tool: name, tool_use_id: id} = payload}, socket) do
    tool_calls =
      Map.put(socket.assigns.tool_calls, id, %{
        name: name,
        status: "running",
        input: payload[:input] || %{},
        result: nil
      })

    {:noreply, assign(socket, :tool_calls, tool_calls)}
  end

  defp handle_session_info({"tool_result", %{tool_use_id: id} = payload}, socket) do
    status = if payload[:is_error], do: "error", else: "complete"
    result = %{status: status, result: payload[:content], display: tool_result_display(payload)}

    tool_calls =
      Map.update(
        socket.assigns.tool_calls,
        id,
        result,
        fn tc -> Map.merge(tc, result) end
      )

    {:noreply, assign(socket, :tool_calls, tool_calls)}
  end

  defp handle_session_info({"permission_request", payload}, socket) do
    {:noreply, update(socket, :permission_requests, &[payload | &1])}
  end

  defp handle_session_info({"subagents", roster}, socket) when is_map(roster) do
    {:noreply, assign(socket, :subagent_roster, roster)}
  end

  defp handle_session_info({"runtime_permissions", pending}, socket) when is_list(pending) do
    {:noreply, assign(socket, :runtime_permissions, pending)}
  end

  defp handle_session_info({"permission_requests", %{tools: tools}}, socket)
       when is_list(tools) do
    {:noreply, update(socket, :permission_requests, &(tools ++ &1))}
  end

  defp handle_session_info({"input_queued", %{id: id, kind: "prompt", content: content}}, socket) do
    queued =
      if session = socket.assigns.current_session do
        Enum.find(PendingInputStore.queued_prompts(session.id), &(&1.id == id))
      end

    queued = queued || %{id: id, kind: "prompt", content: content}
    {:noreply, update(socket, :queued_inputs, &append_unique_input(&1, queued))}
  end

  defp handle_session_info({"input_queued", %{kind: "steer"}}, socket) do
    {:noreply, socket}
  end

  defp handle_session_info({"input_withdrawn", %{id: id}}, socket) do
    {:noreply, update(socket, :queued_inputs, &Enum.reject(&1, fn input -> input.id == id end))}
  end

  defp handle_session_info({"input_started", %{id: id}}, socket) do
    {:noreply, update(socket, :queued_inputs, &Enum.reject(&1, fn input -> input.id == id end))}
  end

  defp handle_session_info({:prompt_committed, id}, socket) do
    case socket.assigns.current_session do
      %{id: ^id} -> {:noreply, assign(socket, :messages, Sessions.get_messages(id))}
      _ -> {:noreply, socket}
    end
  end

  defp handle_session_info({"music_completion_applied", %{session_id: id}}, socket) do
    case socket.assigns.current_session do
      %{id: ^id} ->
        # Both messages and the occurrence receipt have committed. Refresh only
        # durable history; the follow-up owns the existing live streaming state.
        {:noreply, assign(socket, :messages, Sessions.get_messages(id))}

      _ ->
        {:noreply, socket}
    end
  end

  defp handle_session_info({"done", payload}, socket) do
    if match?(%{automation_result: _}, payload), do: update_tasks(socket, :refresh)
    name = socket.assigns.agent_id

    messages =
      if session = socket.assigns.current_session do
        Sessions.get_messages(session.id)
      else
        []
      end

    # The reply can be complete while the Worker is still reconciling queued inputs.
    awaiting_session_idle =
      socket.assigns.awaiting_session_idle or
        running_session_status?(socket.assigns.session_status)

    {:noreply,
     socket
     |> clear_transient_generation()
     |> load_sessions(name)
     |> assign(
       messages: messages,
       session_status: "idle",
       awaiting_session_idle: awaiting_session_idle
     )}
  end

  defp handle_session_info({"session_status", %{status: status}}, socket) do
    {:noreply, assign_session_status(socket, status)}
  end

  defp handle_session_info({"error", %{message: msg}}, socket) do
    {:noreply,
     socket
     |> put_flash(:error, msg)
     |> assign_session_status("error")}
  end

  defp handle_session_info({"model_switched", _payload}, socket) do
    if session = socket.assigns.current_session do
      case Sessions.get(session.id) do
        {:ok, updated} ->
          {:noreply,
           assign(socket,
             current_session: updated,
             configured_models: Providers.configured_models()
           )}

        _ ->
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  defp handle_session_info({"auditing", _payload}, socket), do: {:noreply, socket}

  defp handle_session_info({:session_compacted, session_id, _metadata}, socket) do
    case socket.assigns.current_session do
      %{id: ^session_id} ->
        {:noreply, assign(socket, :context_usage, Compactor.context_usage(session_id))}

      _ ->
        {:noreply, socket}
    end
  end

  defp handle_session_info({:system_message, %{type: :compaction} = payload}, socket) do
    {:noreply, put_flash(socket, :info, payload.text)}
  end

  defp handle_session_info(
         {:heartbeat_completed, _config_id, %{name: name, executed_at: ts, result: result}},
         socket
       ) do
    notification = %{
      name: name,
      timestamp: ts,
      result: String.slice(result || "", 0, 500),
      id: System.unique_integer([:positive])
    }

    {:noreply,
     update(socket, :heartbeat_notifications, fn notifs ->
       [notification | notifs] |> Enum.take(10)
     end)}
  end

  defp handle_session_info(
         {"code_agent_spawned", %{sub_session_id: sub_id, prompt: prompt}},
         socket
       ) do
    entry = %{prompt: prompt, status: "running", tool_calls: [], completion: nil}
    {:noreply, update(socket, :code_agent_sessions, &Map.put(&1, sub_id, entry))}
  end

  defp handle_session_info(
         {"code_agent_event", %{sub_session_id: sub_id, event: event, payload: payload}},
         socket
       ) do
    {:noreply, update_code_agent(socket, sub_id, event, payload)}
  end

  defp handle_session_info(_msg, socket), do: {:noreply, socket}

  # --- Render ---

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex h-full">
      <%!-- Mobile sidebar toggle --%>
      <.dm_btn
        variant="ghost"
        phx-click="toggle_sidebar"
        aria-label={if(@show_sidebar, do: "Close sessions", else: "Open sessions")}
        aria-controls="agent-session-sidebar"
        aria-expanded={to_string(@show_sidebar)}
        class="md:hidden fixed top-16 left-2 z-20"
      >
        <.dm_icon name={if(@show_sidebar, do: "ui:close", else: "ui:menu")} class="w-5 h-5" />
      </.dm_btn>

      <%!-- Sidebar --%>
      <aside
        id="agent-session-sidebar"
        class={[
          "w-64 bg-surface-container text-on-surface border-r border-outline-variant flex flex-col shrink-0 transition-transform shadow-lg md:shadow-none",
          "fixed md:relative inset-y-0 left-0 z-10 md:z-auto md:visible md:translate-x-0 pt-16 md:pt-0",
          if(@show_sidebar, do: "translate-x-0", else: "invisible -translate-x-full")
        ]}
        data-agent-session-sidebar
      >
        <%!-- Agent header --%>
        <div class="px-4 py-3 border-b border-outline-variant bg-surface-container-high">
          <div class="flex items-center justify-between gap-2">
            <.dm_link
              navigate={~p"/agent/agents"}
              class="inline-flex items-center gap-1 text-xs text-on-surface-variant hover:text-on-surface transition-colors"
            >
              <.dm_icon name="ui:chevron-left" class="w-3.5 h-3.5" /> Agents
            </.dm_link>
            <.dm_link
              navigate={~p"/agent/agents/#{@agent_id}/config"}
              aria-label="Agent settings"
              class="inline-flex h-8 w-8 items-center justify-center rounded-md text-on-surface-variant hover:bg-surface-container-highest hover:text-on-surface transition-colors"
            >
              <.dm_icon name="ui:settings" class="w-4 h-4" />
            </.dm_link>
          </div>

          <div class="mt-3 flex items-center gap-3 min-w-0">
            <.agent_portrait src={@agent_config.portrait} class="size-10" />
            <div class="min-w-0">
              <h2 class="text-sm font-semibold truncate">
                {agent_display_name(@agent_config, @agent_id)}
              </h2>
              <p :if={not @provider_configured} class="text-xs text-on-surface-variant truncate">
                Agent model unavailable
              </p>
            </div>
          </div>

          <%= if @provider_configured and @agent_config.kind != :host_voice do %>
            <.dm_btn variant="primary" class="w-full mt-3" phx-click="create_session">
              <.dm_icon name="ui:add" class="w-4 h-4" /> New Session
            </.dm_btn>
          <% else %>
            <.dm_tooltip
              :if={@agent_config.kind != :host_voice}
              content="Configure an available model in agent settings"
              position="bottom"
              color="warning"
            >
              <.dm_btn variant="ghost" class="w-full mt-3 opacity-60 cursor-not-allowed" disabled>
                <.dm_icon name="ui:add" class="w-4 h-4" /> New Session
              </.dm_btn>
            </.dm_tooltip>
          <% end %>
        </div>

        <%!-- Session list --%>
        <h2 class="px-3 pt-3 pb-2 text-xs font-bold tracking-widest text-on-surface-variant uppercase">
          Sessions
        </h2>
        <nav class="flex-1 space-y-0.5 overflow-y-auto pr-6 pb-2 pl-1" aria-label="Agent sessions">
          <.session_list_item
            :for={session <- @sessions}
            session={session}
            active={@current_session != nil && session.id == @current_session.id}
            manageable={@agent_config.kind != :host_voice and not Sessions.host_voice?(session)}
          />
          <details
            :if={@archived_sessions != []}
            id="archived-sessions"
            open={
              @current_session != nil &&
                Enum.any?(@archived_sessions, &(&1.id == @current_session.id))
            }
            class="mt-2 border-t border-outline-variant pt-1"
          >
            <summary class="cursor-pointer px-3 py-2 text-xs text-on-surface-variant">
              Archived sessions
            </summary>
            <.session_list_item
              :for={session <- @archived_sessions}
              session={session}
              active={@current_session != nil && session.id == @current_session.id}
              manageable={@agent_config.kind != :host_voice and not Sessions.host_voice?(session)}
              archived
            />
          </details>
          <.empty_state
            :if={@sessions == [] and @archived_sessions == []}
            icon="ui:chat"
            title="No sessions"
            description="Create a new session to get started"
            class="py-8"
          />
        </nav>
      </aside>

      <%!-- Main chat area --%>
      <main class="flex-1 min-w-0 flex flex-col">
        <%= if @current_session do %>
          <%!-- Session header --%>
          <div
            id="session-header"
            class="flex flex-wrap items-center gap-x-3 gap-y-1.5 border-b border-outline-variant bg-surface-container-low py-2 pl-14 pr-3 md:px-4"
          >
            <div class="flex min-w-0 flex-1 basis-48 items-center gap-2">
              <.agent_portrait src={@agent_config.portrait} class="size-8" />
              <div class="min-w-0">
                <h2 class="font-medium text-sm truncate">{session_title(@current_session)}</h2>
                <div class="text-xs text-on-surface-variant">
                  <span class="text-primary/70" data-session-agent-meta>
                    {@agent_config.label || String.capitalize(@agent_id)}
                  </span>
                </div>
              </div>
            </div>
            <div
              :if={!Sessions.voice?(@current_session) and not host_history?(assigns)}
              class="flex min-w-0 flex-wrap items-center gap-2"
            >
              <.dm_btn
                id="session-subagents-toggle"
                variant="ghost"
                size="xs"
                phx-click="toggle_subagents"
                aria-pressed={to_string(subagents_enabled?(@current_session))}
                disabled={subagents_busy?(@session_status, @subagent_roster)}
              >
                Subagents {if(subagents_enabled?(@current_session), do: "enabled", else: "disabled")}
              </.dm_btn>
              <.dm_btn
                :if={@session_status == "error" and not subagents_enabled?(@current_session)}
                variant="ghost"
                size="xs"
                phx-click="retry"
              >
                <.dm_icon name="ui:refresh" class="w-4 h-4" /> Retry
              </.dm_btn>
            </div>
          </div>

          <.live_component
            :if={show_local_tasks?(assigns)}
            module={LocalTaskPanel}
            id={"session-local-tasks-#{@current_session.id}"}
            session_id={@current_session.id}
          />

          <.subagents_panel
            :if={
              not host_history?(assigns) and
                (@subagent_roster.agents != [] ||
                   @runtime_permissions != [] || subagents_need_attention?(@subagent_roster))
            }
            roster={@subagent_roster}
            permissions={@runtime_permissions}
          />

          <p
            :if={host_history?(assigns)}
            class="px-5 py-3 text-sm text-on-surface-variant"
            data-host-history
          >
            This is read-only history.
            <.dm_link navigate={~p"/agent/agents/#{@agent_id}/sessions"}>
              {if @agent_config.kind == :host_voice,
                do: "Open the Device Voice Agent conversation",
                else: "Open current Agent sessions"}
            </.dm_link>
          </p>

          <.voice_controls
            :if={Sessions.voice?(@current_session) and not host_history?(assigns)}
            session={@current_session}
            agent={@agent_config}
          />

          <.dm_react_chat
            id={@react_chat_initial.id}
            conversation_id={@react_chat_initial.conversation_id}
            messages={@react_chat_initial.messages}
            metadata={@react_chat_initial.metadata}
            runtime={@react_chat_initial.runtime}
            admission={@react_chat_initial.admission}
            label={@react_chat_initial.metadata.assistantLabel}
            hook="SynapsisReactChat"
            class="synapsis-react-chat synapsis-session-chat flex min-h-0 flex-1 flex-col"
          />

          <%!-- Status bar --%>
          <.session_status_bar
            session_status={@session_status}
            context_label={session_context_size_label(@messages, @context_usage)}
            model_label={session_model_label(@current_session)}
            has_session={true}
          />
        <% else %>
          <%!-- Empty state --%>
          <div class="flex-1 flex items-center justify-center">
            <.empty_state
              icon="ui:agent"
              title={"#{String.capitalize(@agent_id)} Agent"}
              description={
                if @provider_configured,
                  do: "Create or select a session to start chatting",
                  else: "Configure an available model in agent settings to start chatting"
              }
            >
              <:action>
                <%= if @provider_configured do %>
                  <.dm_btn variant="secondary" phx-click="create_session">
                    <.dm_icon name="ui:add" class="w-4 h-4" /> New Session
                  </.dm_btn>
                <% else %>
                  <.dm_link navigate={~p"/agent/agents/#{@agent_id}/config"}>
                    <.dm_btn variant="secondary">
                      <.dm_icon name="ui:settings" class="w-4 h-4" /> Go to Settings
                    </.dm_btn>
                  </.dm_link>
                <% end %>
              </:action>
            </.empty_state>
          </div>
        <% end %>
      </main>

      <.dm_modal
        :if={@rename_session}
        id="rename-session-modal"
        size="sm"
        phx-hook="MCPFormModal"
        data-close-event="cancel_rename_session"
      >
        <:title>Rename session</:title>
        <:body>
          <.dm_form for={%{}} id="rename-session-form" phx-submit="rename_session" class="space-y-4">
            <.dm_input
              id="rename-session-title"
              name="title"
              label="Title"
              value={@rename_session.title || ""}
              required
              maxlength="500"
              autofocus
            />
            <p :if={@rename_error} role="alert" class="text-sm text-error">{@rename_error}</p>
            <div class="flex justify-end gap-2">
              <.dm_btn type="button" variant="ghost" phx-click="cancel_rename_session">
                Cancel
              </.dm_btn>
              <.dm_btn type="submit" variant="primary">Save</.dm_btn>
            </div>
          </.dm_form>
        </:body>
      </.dm_modal>

      <div
        :if={@delete_session}
        id="delete-session-modal"
        class="fixed inset-0 z-50 flex items-center justify-center px-4 py-6"
        role="presentation"
      >
        <button
          type="button"
          class="absolute inset-0 bg-scrim/50"
          aria-label="Cancel delete session"
          phx-click="cancel_delete_session"
        ></button>
        <section
          role="dialog"
          aria-modal="true"
          aria-labelledby="delete-session-title"
          class="relative w-full max-w-sm rounded-md border border-outline-variant bg-surface-container-high text-on-surface shadow-xl"
        >
          <div class="flex items-start gap-3 border-b border-outline-variant p-4">
            <div class="mt-0.5 rounded-md bg-error-container p-2 text-on-error-container">
              <.dm_icon name="ui:trash" class="h-5 w-5" />
            </div>
            <div class="min-w-0">
              <h2 id="delete-session-title" class="text-base font-semibold">Delete session?</h2>
              <p class="mt-1 text-sm text-on-surface-variant">
                This removes <span class="font-medium text-on-surface">{session_title(@delete_session)}</span>.
              </p>
            </div>
          </div>
          <div class="flex justify-end gap-2 p-4">
            <.dm_btn variant="ghost" phx-click="cancel_delete_session">
              Cancel
            </.dm_btn>
            <.dm_btn variant="error" phx-click="delete_session" phx-value-id={@delete_session.id}>
              Delete
            </.dm_btn>
          </div>
        </section>
      </div>
    </div>
    """
  end

  # --- Helpers ---

  attr :session, :map, required: true
  attr :agent, :map, required: true

  defp voice_controls(assigns) do
    ~H"""
    <section class="max-h-[46dvh] shrink-0 overflow-auto px-3 py-2 sm:px-5">
      <div class="mx-auto w-full max-w-5xl">
        <div
          id={"voice-controls-v5-#{@session.id}"}
          phx-hook="VoiceControls"
          phx-update="ignore"
          phx-mounted={JS.ignore_attributes(["data-active", "data-ready"])}
          data-session={@session.id}
          data-token={SynapsisServer.VoiceChannel.token(@session.id)}
          data-mode={if Sessions.host_voice?(@session), do: "host", else: "browser"}
          data-host={to_string(:net_adm.localhost())}
          data-active="false"
          data-ready="false"
          class="group flex flex-col gap-4 rounded-lg border border-outline-variant bg-surface-container p-4"
        >
          <div class="flex flex-wrap items-center justify-between gap-3">
            <div class="min-w-0">
              <p data-voice-status role="status" class="font-medium">Connecting controls</p>
              <p data-voice-playback class="mt-1 text-sm text-on-surface-variant" hidden></p>
            </div>
            <div class="flex flex-wrap items-center gap-2">
              <button
                type="button"
                class="btn btn-primary btn-sm disabled:opacity-50 disabled:cursor-not-allowed"
                data-action="start"
                disabled
              >
                Start call
              </button>
              <.dm_btn
                :if={!Sessions.host_voice?(@session)}
                type="button"
                size="sm"
                variant="primary"
                data-voice-fork
                phx-click="fork_voice_session"
                phx-disable-with="Copying…"
                hidden
              >
                Copy chat and continue
              </.dm_btn>
              <.dm_btn type="button" size="sm" variant="error" data-action="stop" hidden>
                Hang up
              </.dm_btn>
            </div>
          </div>
          <p
            data-voice-error
            role="alert"
            class="rounded-md bg-error-container px-3 py-2 text-sm text-on-error-container"
            hidden
          >
          </p>
          <div class="flex flex-wrap items-center gap-2">
            <.dm_btn
              type="button"
              size="sm"
              variant="secondary"
              data-action="mute"
              aria-pressed="false"
              hidden
            >
              Mute microphone
            </.dm_btn>
            <.dm_btn type="button" size="sm" variant="secondary" data-action="commit_audio" hidden>
              Send audio
            </.dm_btn>
            <.dm_btn type="button" size="sm" variant="secondary" data-action="stop_playback" hidden>
              Stop playback
            </.dm_btn>
          </div>
          <p data-voice-devices class="text-xs text-on-surface-variant break-words">
            {if Sessions.host_voice?(@session),
              do: "Host audio on #{:net_adm.localhost()}.",
              else: "Web audio in this browser."}
          </p>
          <ul data-voice-tasks class="space-y-2 text-sm" hidden></ul>
        </div>
      </div>
    </section>
    """
  end

  defp start_chat(socket) do
    session_id = socket.assigns.current_session.id

    ChatBridge.start(
      socket,
      "agent-chat-#{session_id}",
      session_id,
      SessionChat.snapshot(socket.assigns)
    )
  end

  defp sync_chat(%{assigns: %{current_session: nil}} = socket), do: socket

  defp sync_chat(socket) do
    ChatBridge.sync(socket, SessionChat.snapshot(socket.assigns))
  end

  defp load_voice_chat(socket, session) do
    if Sessions.voice?(session) do
      case VoiceSession.chat_snapshot(session.id) do
        {:error, :voice_timeout} ->
          if connected?(socket), do: VoiceSession.request_chat_snapshot(session.id)
          last_voice_chat(socket, session.id)

        snapshot ->
          snapshot
      end
    end
  end

  defp last_voice_chat(%{assigns: %{current_session: %{id: id}, voice_chat: snapshot}}, id)
       when is_map(snapshot),
       do: snapshot

  defp last_voice_chat(_, _) do
    %{revision: -1, phase: :syncing, messages: [], facts: %{}, reply: nil, queued: 0, busy: false}
  end

  defp refresh_user_questions(%{assigns: %{current_session: nil}} = socket),
    do: assign(socket, :user_questions, [])

  defp refresh_user_questions(socket) do
    questions =
      case Synapsis.Session.Read.live_snapshot(socket.assigns.current_session.id) do
        {:live, snapshot} -> public_user_questions(snapshot)
        _ -> []
      end

    assign(socket, :user_questions, questions)
  end

  defp public_user_questions(snapshot) do
    snapshot
    |> Map.get(:user_questions, [])
    |> Enum.map(&Map.take(&1, [:ref, :question, :options]))
  end

  defp answer_question(session_id, ref, response) do
    Worker.answer_question(session_id, ref, response)
  catch
    :exit, _ -> {:error, :question_not_pending}
  end

  defp host_history?(assigns),
    do: Sessions.host_history?(assigns.current_session, assigns.agent_config)

  defp show_local_tasks?(assigns),
    do:
      not is_nil(assigns.current_session) and not Sessions.voice?(assigns.current_session) and
        not host_history?(assigns)

  defp update_tasks(socket, event) do
    if show_local_tasks?(socket.assigns) do
      send_update(LocalTaskPanel,
        id: "session-local-tasks-#{socket.assigns.current_session.id}",
        event: event
      )
    end
  end

  defp load_sessions(socket, agent_name) do
    case Sessions.list_sidebar(agent_name, 50) do
      {:ok, active, archived} ->
        assign(socket, sessions: active, archived_sessions: archived)

      {:error, reason} ->
        Logger.warning("session_sidebar_load_failed", agent: agent_name, reason: inspect(reason))

        socket =
          if socket.assigns.agent_id == agent_name,
            do: socket,
            else: assign(socket, sessions: [], archived_sessions: [])

        put_flash(socket, :error, "Could not load sessions")
    end
  end

  defp sidebar_session(socket, id) do
    Enum.find(socket.assigns.sessions ++ socket.assigns.archived_sessions, fn session ->
      session.id == id and not Sessions.host_voice?(session)
    end)
  end

  defp session_title(%{title: title}) when is_binary(title) and title != "", do: title

  defp session_title(%{id: id}) when is_binary(id) do
    "Session #{String.slice(id, 0..7)}"
  end

  defp session_title(_session), do: "this session"

  defp agent_display_name(%{assistant_name: name}, _agent_id) when name not in [nil, ""], do: name

  defp agent_display_name(agent_config, agent_id) do
    base =
      case agent_config do
        %{label: label} when label not in [nil, ""] -> label
        _ -> String.capitalize(agent_id)
      end

    if String.ends_with?(base, "Agent"), do: base, else: "#{base} Agent"
  end

  defp assign_session_status(socket, status) when status in ~w(streaming tool_executing) do
    live = Synapsis.Session.Read.live_snapshot(socket.assigns.current_session.id)

    # ADR-006: the live worker is the read authority for the in-flight turn. The
    # durable status only becomes "streaming" once turn preparation commits the
    # input, so consulting it first hid every run still preparing as idle/error.
    case {live, fetch_current_session(socket)} do
      {{:live, %{status: :running}}, _session} ->
        socket
        # A new run supersedes the previous run's error alert.
        |> clear_flash(:error)
        |> refresh_reply_presentation(live)
        |> assign(:session_status, status)

      # Stale active status after the run finished.
      {_live, {:ok, %{status: terminal_status} = session}}
      when terminal_status in ~w(idle error) ->
        socket
        |> assign(:current_session, session)
        |> clear_transient_generation()
        |> assign(:session_status, terminal_status)

      _ ->
        socket
        |> clear_flash(:error)
        |> refresh_reply_presentation(live)
        |> assign(:session_status, status)
    end
  end

  defp assign_session_status(socket, status) when status in ~w(idle error) do
    messages =
      if session = socket.assigns.current_session do
        Sessions.get_messages(session.id)
      else
        []
      end

    socket
    |> maybe_refresh_current_session()
    |> clear_transient_generation()
    |> assign(:messages, messages)
    |> assign(session_status: status, awaiting_session_idle: false)
  end

  defp assign_session_status(socket, status), do: assign(socket, :session_status, status)

  defp refresh_reply_presentation(socket, live) do
    case {socket.assigns[:reply_presentation], live} do
      {%{phase: phase}, {:live, %{reply_presentation: nil}}}
      when phase in ["committed", "closed"] ->
        assign(socket, :reply_presentation, nil)

      {%{phase: phase, occurrence_id: previous},
       {:live, %{reply_presentation: %{occurrence_id: occurrence} = presentation}}}
      when phase in ["committed", "closed"] and occurrence != previous ->
        assign(socket, :reply_presentation, presentation)

      _ ->
        socket
    end
  end

  defp maybe_refresh_current_session(socket) do
    case fetch_current_session(socket) do
      {:ok, session} -> assign(socket, :current_session, session)
      _ -> socket
    end
  end

  defp fetch_current_session(%{assigns: %{current_session: %{id: id}}}) do
    Sessions.get(id)
  end

  defp fetch_current_session(_socket), do: {:error, :not_found}

  defp running_session_status?(status), do: status in @running_statuses

  defp session_context_size_label(messages, {covered, summary_tokens}) do
    tokens = summary_tokens + ContextWindow.total_tokens(Enum.drop(messages, covered))
    "#{format_context_tokens(tokens)} #{token_unit(tokens)}"
  end

  attr(:roster, :map, required: true)
  attr(:permissions, :list, required: true)

  defp subagents_panel(assigns) do
    ~H"""
    <section
      id="session-subagents"
      aria-label="Subagents"
      class="max-h-52 space-y-2 overflow-y-auto border-b border-outline-variant bg-surface-container-low px-4 py-2"
    >
      <div class="flex items-center justify-between gap-2 text-xs">
        <h3 class="font-semibold">Subagents</h3>
        <span :if={@roster.agents != []} class="text-on-surface-variant">
          {length(@roster.agents)}
        </span>
      </div>
      <div :if={subagents_need_attention?(@roster)} role="status" class="text-xs space-y-1">
        <.dm_badge variant="warning" size="sm">Recovery required</.dm_badge>
        <p>
          <%= if @roster[:error] == :storage_unavailable do %>
            Agent status is temporarily unavailable.
          <% else %>
            Some agent work could not be confirmed. Subagents are unavailable until the session is recovered.
          <% end %>
        </p>
        <p :if={@roster[:root]} class="text-on-surface-variant">
          Session work: {subagent_status(@roster.root.status)}
        </p>
      </div>
      <ul :if={@roster.agents != []} class="flex flex-wrap gap-2" aria-label="Session agents">
        <li
          :for={agent <- @roster.agents}
          class="flex items-center gap-2 rounded-md bg-surface-container px-2 py-1 text-xs"
        >
          <span class="font-medium">{agent.name}</span>
          <.dm_badge size="sm">{subagent_status(agent.status)}</.dm_badge>
          <span :if={agent[:historical] == true} class="text-on-surface-variant">Historical</span>
        </li>
      </ul>
      <div
        :for={pending <- @permissions}
        data-runtime-permission={pending.interaction_id}
        class="rounded-md border border-outline-variant p-2 text-xs space-y-2"
      >
        <p>
          <span class="font-semibold">{approval_agent_name(pending)}</span>
          requests permission to use <span class="font-mono">{pending.request.tool_name}</span>
        </p>
        <pre class="max-h-24 overflow-auto whitespace-pre-wrap break-all text-on-surface-variant">{Formata.JSON.encode!(pending.request.arguments, pretty: true)}</pre>
        <div class="flex gap-2">
          <.dm_btn
            variant="primary"
            size="xs"
            phx-click="resolve_runtime_permission"
            phx-value-interaction-id={pending.interaction_id}
            phx-value-decision="allow"
          >
            Allow
          </.dm_btn>
          <.dm_btn
            variant="ghost"
            size="xs"
            phx-click="resolve_runtime_permission"
            phx-value-interaction-id={pending.interaction_id}
            phx-value-decision="deny"
          >
            Deny
          </.dm_btn>
        </div>
      </div>
    </section>
    """
  end

  defp subagents_enabled?(session), do: Synapsis.Session.subagents_enabled?(session)

  defp subagents_busy?(status, roster) do
    subagents_need_attention?(roster) || running_session_status?(status) ||
      Enum.any?(roster.agents, fn agent ->
        to_string(agent.status) not in ~w(completed errored interrupted closed shutdown)
      end)
  end

  defp subagents_need_attention?(roster) do
    roster[:recovery_required] == true || not is_nil(roster[:error]) ||
      get_in(roster, [:root, :status]) in [:unknown_outcome, "unknown_outcome"]
  end

  defp subagent_status(status) when status in [:unknown_outcome, "unknown_outcome"],
    do: "Needs attention"

  defp subagent_status(status),
    do: status |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp approval_agent_name(%{child: %{name: "/root"}}), do: "Assistant"
  defp approval_agent_name(%{child: %{name: name}}), do: name
  defp approval_agent_name(_), do: "Assistant"

  defp session_model_label(%{model: model}) when is_binary(model) and model != "", do: model
  defp session_model_label(_session), do: nil

  defp format_context_tokens(tokens) when tokens >= 1_000_000 do
    compact_number(tokens / 1_000_000, "M")
  end

  defp format_context_tokens(tokens) when tokens >= 1_000 do
    compact_number(tokens / 1_000, "K")
  end

  defp format_context_tokens(tokens), do: Integer.to_string(tokens)

  defp compact_number(value, suffix) do
    rounded = Float.round(value, 1)

    formatted =
      if rounded == trunc(rounded) do
        Integer.to_string(trunc(rounded))
      else
        :erlang.float_to_binary(rounded, decimals: 1)
      end

    formatted <> suffix
  end

  defp token_unit(1), do: "token"
  defp token_unit(_count), do: "tokens"

  defp clear_transient_generation(socket) do
    # Preserve tool calls with error status so failed tools remain visible in chat
    error_tool_calls =
      socket.assigns.tool_calls
      |> Enum.filter(fn {_id, tc} -> tc[:status] == "error" end)
      |> Map.new()

    assign(socket,
      streaming_text: "",
      streaming_reasoning: "",
      tool_calls: error_tool_calls,
      permission_requests: [],
      user_questions: []
    )
  end

  defp accept_reply_presentation(socket, presentation) do
    current = socket.assigns[:reply_presentation]
    session = socket.assigns.current_session

    valid? =
      is_map(session) and presentation[:session_id] == session.id and
        presentation[:version] == 1 and presentation[:policy] == "manual_event_message" and
        is_integer(presentation[:revision])

    same? = is_map(current) and current[:occurrence_id] == presentation[:occurrence_id]

    fresh? =
      cond do
        not valid? ->
          false

        same? ->
          current[:phase] != "closed" and presentation.revision > current.revision

        true ->
          case Synapsis.Session.Read.live_snapshot(session.id) do
            {:live, %{reply_presentation: live}} when is_map(live) ->
              live.occurrence_id == presentation[:occurrence_id] and
                live.revision >= presentation.revision

            _ ->
              false
          end
      end

    if fresh? do
      socket = assign(socket, :reply_presentation, presentation)

      socket =
        if presentation[:phase] in ["committed", "closed"] do
          assign(socket, :messages, Sessions.get_messages(session.id))
        else
          assign(socket, :session_status, "streaming")
        end

      {:ok, socket}
    else
      :stale
    end
  end

  defp append_unique_input(inputs, queued) do
    if Enum.any?(inputs, &(&1.id == queued.id)), do: inputs, else: inputs ++ [queued]
  end

  defp update_code_agent(socket, sub_id, "tool_use", %{tool: name} = payload) do
    update(socket, :code_agent_sessions, fn sessions ->
      Map.update(sessions, sub_id, %{}, fn entry ->
        tc = %{
          id: payload[:tool_use_id],
          name: name,
          input: payload[:input] || %{},
          status: "running",
          result: nil
        }

        %{entry | tool_calls: entry.tool_calls ++ [tc]}
      end)
    end)
  end

  defp update_code_agent(socket, sub_id, "tool_result", %{tool_use_id: id} = payload) do
    status = if payload[:is_error], do: "error", else: "complete"
    result = %{status: status, result: payload[:content], display: tool_result_display(payload)}

    update(socket, :code_agent_sessions, fn sessions ->
      Map.update(sessions, sub_id, %{}, fn entry ->
        calls =
          Enum.map(entry.tool_calls, fn call ->
            if call[:id] == id, do: Map.merge(call, result), else: call
          end)

        %{entry | tool_calls: calls}
      end)
    end)
  end

  defp update_code_agent(socket, sub_id, "done", payload) do
    update(socket, :code_agent_sessions, fn sessions ->
      Map.update(sessions, sub_id, %{}, fn entry ->
        %{
          entry
          | status: "complete",
            completion: payload[:content] || payload[:text] || entry.completion
        }
      end)
    end)
  end

  defp update_code_agent(socket, _sub_id, _event, _payload), do: socket

  defp tool_result_display(payload) do
    Synapsis.Part.ToolResult
    |> struct(Map.take(payload, [:tool_use_id, :content, :is_error, :projection]))
    |> ToolResultView.present()
  end
end
