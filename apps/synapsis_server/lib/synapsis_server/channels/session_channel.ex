defmodule SynapsisServer.SessionChannel do
  @moduledoc "WebSocket channel for real-time session interaction."
  use Phoenix.Channel

  require Logger

  alias Synapsis.Agent.Tools.Approval
  alias Synapsis.Session.{EventReply, InputContext}

  @impl true
  def join("session:" <> session_id, _payload, socket) do
    # NOTE: Do NOT call Phoenix.PubSub.subscribe here — the endpoint's
    # pubsub_server is Synapsis.PubSub, so Phoenix automatically subscribes
    # this channel process to the topic on join. A manual subscribe would
    # create a duplicate subscription, causing every broadcast to be
    # delivered (and pushed) twice.
    Synapsis.Sessions.ensure_running(session_id)
    socket = assign(socket, :session_id, session_id)

    messages =
      session_id
      |> Synapsis.Sessions.get_messages()
      |> Enum.map(&serialize_message/1)

    # Load debug state from session
    {debug_enabled, debug_entries} = load_debug_state(session_id)
    socket = assign(socket, :debug, debug_enabled)

    reply = %{
      messages: messages,
      debug: debug_enabled,
      debug_entries: debug_entries
    }

    reply =
      case Synapsis.Session.Read.live_snapshot(session_id) do
        {:live, %{reply_presentation: view}} when not is_nil(view) ->
          Map.put(reply, :reply_presentation, view)

        _ ->
          reply
      end

    {:ok, reply, socket}
  end

  # Max message content size: 256 KB
  @max_content_bytes 256_000
  # Max images per message
  @max_images 20

  @impl true
  def handle_in("session:message", %{"content" => content, "images" => images}, socket)
      when is_list(images) do
    cond do
      not is_binary(content) ->
        {:reply, {:error, %{reason: "content must be a string"}}, socket}

      byte_size(content) > @max_content_bytes ->
        {:reply, {:error, %{reason: "content too large"}}, socket}

      length(images) > @max_images ->
        {:reply, {:error, %{reason: "too many images"}}, socket}

      not Enum.all?(images, &is_binary/1) ->
        {:reply, {:error, %{reason: "each image must be a file path string"}}, socket}

      true ->
        case send_operator_message(socket.assigns.session_id, %{
               content: content,
               images: images
             }) do
          :ok ->
            {:reply, :ok, socket}

          {:error, reason} ->
            Logger.warning("session_channel_error",
              event: "session:message",
              reason: inspect(reason)
            )

            {:reply, {:error, %{reason: format_error(reason)}}, socket}
        end
    end
  catch
    :exit, _ ->
      Logger.warning("session_channel_error",
        event: "session:message",
        reason: "worker_unavailable"
      )

      {:reply, {:error, %{reason: "worker_unavailable"}}, socket}
  end

  def handle_in("session:message", %{"content" => content}, socket) do
    cond do
      not is_binary(content) ->
        {:reply, {:error, %{reason: "content must be a string"}}, socket}

      byte_size(content) > @max_content_bytes ->
        {:reply, {:error, %{reason: "content too large"}}, socket}

      true ->
        case send_operator_message(socket.assigns.session_id, content) do
          :ok ->
            {:reply, :ok, socket}

          {:error, reason} ->
            Logger.warning("session_channel_error",
              event: "session:message",
              reason: inspect(reason)
            )

            {:reply, {:error, %{reason: format_error(reason)}}, socket}
        end
    end
  catch
    :exit, _ ->
      Logger.warning("session_channel_error",
        event: "session:message",
        reason: "worker_unavailable"
      )

      {:reply, {:error, %{reason: "worker_unavailable"}}, socket}
  end

  def handle_in("session:steer", %{"content" => content}, socket) do
    cond do
      not is_binary(content) ->
        {:reply, {:error, %{reason: "content must be a string"}}, socket}

      byte_size(content) > @max_content_bytes ->
        {:reply, {:error, %{reason: "content too large"}}, socket}

      true ->
        case Synapsis.Sessions.steer_message(socket.assigns.session_id, content) do
          :ok ->
            {:reply, :ok, socket}

          {:error, reason} ->
            Logger.warning("session_channel_error",
              event: "session:steer",
              reason: inspect(reason)
            )

            {:reply, {:error, %{reason: format_error(reason)}}, socket}
        end
    end
  catch
    :exit, _ ->
      Logger.warning("session_channel_error",
        event: "session:steer",
        reason: "worker_unavailable"
      )

      {:reply, {:error, %{reason: "worker_unavailable"}}, socket}
  end

  def handle_in("session:steer", _payload, socket) do
    {:reply, {:error, %{reason: "content is required"}}, socket}
  end

  def handle_in("session:rename", %{"title" => title}, socket) do
    case Synapsis.Sessions.update_title(socket.assigns.session_id, title) do
      {:ok, session} ->
        {:reply,
         {:ok,
          %{
            title: session.title,
            title_source: session.title_source,
            title_revision: session.title_revision
          }}, socket}

      {:error, _} ->
        {:reply, {:error, %{reason: "Invalid session title"}}, socket}
    end
  end

  def handle_in("session:rename", _, socket),
    do: {:reply, {:error, %{reason: "Invalid session title"}}, socket}

  def handle_in("session:cancel", _payload, socket) do
    Synapsis.Sessions.cancel(socket.assigns.session_id)
    {:reply, :ok, socket}
  end

  def handle_in("session:retry", _payload, socket) do
    case Synapsis.Sessions.retry(socket.assigns.session_id) do
      :ok ->
        {:reply, :ok, socket}

      {:error, reason} ->
        Logger.warning("session_channel_error", event: "session:retry", reason: inspect(reason))
        {:reply, {:error, %{reason: format_error(reason)}}, socket}
    end
  catch
    :exit, _ ->
      Logger.warning("session_channel_error",
        event: "session:retry",
        reason: "worker_unavailable"
      )

      {:reply, {:error, %{reason: "worker_unavailable"}}, socket}
  end

  def handle_in("session:tool_approve", %{"tool_use_id" => tool_use_id}, socket)
      when is_binary(tool_use_id) do
    Synapsis.Sessions.approve_tool(socket.assigns.session_id, tool_use_id)
    {:reply, :ok, socket}
  end

  def handle_in("session:tool_approve", _payload, socket) do
    {:reply, {:error, %{reason: "tool_use_id must be a string"}}, socket}
  end

  def handle_in("session:tool_deny", %{"tool_use_id" => tool_use_id}, socket)
      when is_binary(tool_use_id) do
    Synapsis.Sessions.deny_tool(socket.assigns.session_id, tool_use_id)
    {:reply, :ok, socket}
  end

  def handle_in("session:tool_deny", _payload, socket) do
    {:reply, {:error, %{reason: "tool_use_id must be a string"}}, socket}
  end

  def handle_in(
        "session:ask_user_response",
        %{"ref" => ref, "response" => response},
        socket
      )
      when is_binary(ref) and is_binary(response) do
    Phoenix.PubSub.broadcast(
      Synapsis.PubSub,
      "ask_user_response:#{socket.assigns.session_id}",
      {:user_response, ref, response}
    )

    {:reply, :ok, socket}
  end

  def handle_in("session:ask_user_response", _payload, socket) do
    {:reply, {:error, %{reason: "ref and response must be strings"}}, socket}
  end

  def handle_in("session:switch_agent", %{"agent" => agent}, socket)
      when is_binary(agent) do
    case Synapsis.Sessions.switch_agent(socket.assigns.session_id, agent) do
      :ok ->
        {:reply, :ok, socket}

      {:error, reason} ->
        Logger.warning("session_channel_error",
          event: "session:switch_agent",
          reason: inspect(reason)
        )

        {:reply, {:error, %{reason: format_error(reason)}}, socket}
    end
  catch
    :exit, _ ->
      Logger.warning("session_channel_error",
        event: "session:switch_agent",
        reason: "worker_unavailable"
      )

      {:reply, {:error, %{reason: "worker_unavailable"}}, socket}
  end

  def handle_in("session:switch_agent", _payload, socket) do
    {:reply, {:error, %{reason: "agent must be a string"}}, socket}
  end

  def handle_in("toggle_debug", %{"enabled" => enabled}, socket)
      when is_boolean(enabled) do
    session_id = socket.assigns.session_id

    case Synapsis.Sessions.update_debug(session_id, enabled) do
      {:ok, _session} ->
        broadcast!(socket, "debug_toggled", %{enabled: enabled})
        {:noreply, assign(socket, :debug, enabled)}

      {:error, _reason} ->
        {:reply, {:error, %{reason: "Failed to toggle debug"}}, socket}
    end
  end

  def handle_in("toggle_debug", _payload, socket) do
    {:reply, {:error, %{reason: "enabled must be a boolean"}}, socket}
  end

  def handle_in(_event, _payload, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_info({:ask_user, _ref, payload}, socket) do
    push(socket, "ask_user", Map.take(payload, [:ref, :question, :options]))
    {:noreply, socket}
  end

  def handle_info({:todo_update, _session_id, todos}, socket) do
    push(socket, "todo_update", %{todos: todos})
    {:noreply, socket}
  end

  def handle_info({event, payload}, socket) when is_binary(event) do
    # Filter debug events based on debug flag
    case event do
      "debug_request" ->
        if socket.assigns[:debug], do: push(socket, event, payload)

      "debug_response" ->
        if socket.assigns[:debug], do: push(socket, event, payload)

      _ ->
        push(socket, event, payload)
    end

    {:noreply, socket}
  end

  def handle_info(_msg, socket) do
    {:noreply, socket}
  end

  defp send_operator_message(session_id, input) do
    with {:ok, input_context} <-
           InputContext.capture_operator(session_id, %{
             requester_id: Approval.operator_id(),
             origin: "channel"
           }) do
      Synapsis.Sessions.send_message(session_id, input, input_context)
    end
  end

  # -- Debug state loading --

  defp load_debug_state(session_id) do
    case Synapsis.Session.Store.get_meta(session_id) do
      {:ok, %{debug: true}} ->
        entries =
          if Code.ensure_loaded?(SynapsisServer.DebugStore) and
               Process.whereis(SynapsisServer.DebugStore) != nil do
            SynapsisServer.DebugStore.list_entries(session_id)
          else
            []
          end

        {true, entries}

      _ ->
        {false, []}
    end
  end

  # -- Serialization --

  defp serialize_message(message) do
    data = %{
      id: message.id,
      role: message.role,
      parts: Enum.map(message.parts, &serialize_part/1),
      inserted_at: message.inserted_at
    }

    case EventReply.project(message) do
      nil -> data
      view -> Map.put(data, :reply_presentation, view)
    end
  end

  defp serialize_part(%Synapsis.Part.Text{content: content}),
    do: %{type: "text", content: content}

  defp serialize_part(%Synapsis.Part.ToolUse{} = p),
    do: %{
      type: "tool_use",
      tool: p.tool,
      tool_use_id: p.tool_use_id,
      input: p.input,
      status: p.status
    }

  defp serialize_part(%Synapsis.Part.ToolResult{} = p) do
    data = %{
      type: "tool_result",
      tool_use_id: p.tool_use_id,
      content: p.content,
      is_error: p.is_error
    }

    if is_nil(p.projection), do: data, else: Map.put(data, :projection, p.projection)
  end

  defp serialize_part(%Synapsis.Part.Reasoning{content: content}),
    do: %{type: "reasoning", content: content}

  defp serialize_part(%Synapsis.Part.File{path: path, content: content}),
    do: %{type: "file", path: path, content: content}

  defp serialize_part(%Synapsis.Part.Image{media_type: mt, data: data}),
    do: %{type: "image", media_type: mt, data: data}

  defp serialize_part(%Synapsis.Part.DeliveredImage{} = part),
    do: %{
      type: "delivered_image",
      descriptor: part.descriptor,
      delivery: part.delivery,
      name: part.name
    }

  defp serialize_part(%Synapsis.Part.Video{} = part),
    do: %{type: "video", descriptor: part.descriptor, delivery: part.delivery, name: part.name}

  defp serialize_part(%Synapsis.Part.CommittedAudio{} = part),
    do: part |> Map.from_struct() |> Map.put(:type, "committed_audio")

  defp serialize_part(%Synapsis.Part.SpokenAudio{} = part),
    do: part |> Map.from_struct() |> Map.put(:type, "spoken_audio")

  defp serialize_part(%Synapsis.Part.Audio{} = part),
    do: %{type: "audio", descriptor: part.descriptor, delivery: part.delivery, name: part.name}

  defp serialize_part(%Synapsis.Part.Agent{agent: agent, message: message}),
    do: %{type: "agent", agent: agent, message: message}

  defp serialize_part(_), do: %{type: "unknown"}

  defp format_error(reason) when is_atom(reason), do: to_string(reason)
  defp format_error(_reason), do: "Operation failed"
end
