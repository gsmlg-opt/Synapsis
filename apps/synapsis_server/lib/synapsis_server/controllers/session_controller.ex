defmodule SynapsisServer.SessionController do
  use SynapsisServer, :controller
  require Logger

  alias Synapsis.Sessions
  alias Synapsis.Agent.Tools.Approval
  alias Synapsis.Session.{EventReply, InputContext}

  @max_agent_bytes 255

  def index(conn, params) do
    agent = params["agent"]

    if is_binary(agent) and byte_size(agent) > @max_agent_bytes do
      conn |> put_status(400) |> json(%{error: "agent too long"})
    else
      result =
        if is_binary(agent) and agent != "" do
          Sessions.list(agent)
        else
          with sessions when is_list(sessions) <- Sessions.recent(limit: 50), do: {:ok, sessions}
        end

      case result do
        {:ok, sessions} ->
          json(conn, %{data: Enum.map(sessions, &serialize_session/1)})

        {:error, reason} ->
          Logger.warning("session_list_failed", reason: inspect(reason))
          conn |> put_status(503) |> json(%{error: "Failed to load sessions"})
      end
    end
  end

  def show(conn, %{"id" => id}) do
    case Sessions.get(id) do
      {:ok, session} ->
        data =
          session
          |> serialize_session_with_messages()
          |> Map.merge(live_state(id))

        json(conn, %{data: data})

      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: "Session not found"})

      {:error, reason} ->
        Logger.warning("session_load_failed", session_id: id, reason: inspect(reason))
        conn |> put_status(503) |> json(%{error: "Failed to load session"})
    end
  end

  # ADR-006 B2: the live Session.Worker is the read authority for current state;
  # fall back to Concord's last durable snapshot when the process is down.
  defp live_state(id) do
    case Synapsis.Session.Read.live_snapshot(id) do
      {:live, %{status: status, in_flight_text: text} = snapshot} ->
        %{
          live: true,
          live_status: to_string(status),
          in_flight: text,
          error: Map.get(snapshot, :error)
        }
        |> put_reply_presentation(Map.get(snapshot, :reply_presentation))

      {:durable, %{meta: meta}} ->
        %{live: false, live_status: nil, durable_turn_count: meta[:turn_count]}

      _ ->
        %{live: false, live_status: nil}
    end
  end

  def create(conn, params) do
    agent = params["agent"] || "main"

    if byte_size(agent) > @max_agent_bytes do
      conn |> put_status(400) |> json(%{error: "agent too long"})
    else
      create_session(conn, agent, params)
    end
  end

  defp create_session(conn, agent, params) do
    opts =
      %{
        provider: params["provider"],
        model: params["model"],
        agent: agent,
        title: params["title"]
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    case Sessions.create(agent, opts) do
      {:ok, session} ->
        conn
        |> put_status(201)
        |> json(%{data: serialize_session(session)})

      {:error, %Ecto.Changeset{} = changeset} ->
        conn
        |> put_status(422)
        |> json(%{errors: format_changeset_errors(changeset)})

      {:error, reason} ->
        Logger.warning("session_create_failed", reason: inspect(reason))

        conn
        |> put_status(500)
        |> json(%{error: "Failed to create session"})
    end
  end

  def rename(conn, %{"id" => id, "title" => title}) do
    case Sessions.update_title(id, title) do
      {:ok, session} -> json(conn, %{data: serialize_session(session)})
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "Session not found"})
      {:error, _} -> conn |> put_status(422) |> json(%{error: "Invalid session title"})
    end
  end

  def rename(conn, _), do: conn |> put_status(422) |> json(%{error: "Invalid session title"})

  def delete(conn, %{"id" => id}) do
    case Sessions.delete(id) do
      {:ok, _} ->
        conn |> put_status(204) |> text("")

      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: "Session not found"})

      {:error, :fixed_host_session} ->
        conn |> put_status(409) |> json(%{error: "The Device Voice Agent has a fixed session"})

      {:error, reason} ->
        Logger.warning("session_delete_failed", session_id: id, reason: inspect(reason))

        conn
        |> put_status(500)
        |> json(%{error: "Failed to delete session"})
    end
  end

  @max_content_bytes 256_000
  @max_images 20

  def send_message(conn, %{"id" => id, "content" => content, "images" => images})
      when is_list(images) do
    cond do
      not is_binary(content) ->
        conn |> put_status(400) |> json(%{error: "content must be a string"})

      byte_size(content) > @max_content_bytes ->
        conn |> put_status(413) |> json(%{error: "content too large"})

      length(images) > @max_images ->
        conn |> put_status(400) |> json(%{error: "too many images"})

      not Enum.all?(images, &is_binary/1) ->
        conn |> put_status(400) |> json(%{error: "each image must be a file path string"})

      true ->
        case send_operator_message(id, %{content: content, images: images}) do
          :ok ->
            json(conn, %{status: "ok"})

          {:error, reason} ->
            conn |> put_status(422) |> json(%{error: format_error(reason)})
        end
    end
  end

  def send_message(conn, %{"id" => id, "content" => content}) do
    cond do
      not is_binary(content) ->
        conn |> put_status(400) |> json(%{error: "content must be a string"})

      byte_size(content) > @max_content_bytes ->
        conn |> put_status(413) |> json(%{error: "content too large"})

      true ->
        case send_operator_message(id, content) do
          :ok ->
            json(conn, %{status: "ok"})

          {:error, reason} ->
            conn |> put_status(422) |> json(%{error: format_error(reason)})
        end
    end
  end

  def send_message(conn, %{"id" => _}) do
    conn |> put_status(400) |> json(%{error: "content is required"})
  end

  def steer(conn, %{"id" => id, "content" => content}) do
    cond do
      not is_binary(content) ->
        conn |> put_status(400) |> json(%{error: "content must be a string"})

      byte_size(content) > @max_content_bytes ->
        conn |> put_status(413) |> json(%{error: "content too large"})

      true ->
        case Sessions.steer_message(id, content) do
          :ok ->
            json(conn, %{status: "ok"})

          {:error, reason} ->
            conn |> put_status(422) |> json(%{error: format_error(reason)})
        end
    end
  end

  def steer(conn, %{"id" => _}) do
    conn |> put_status(400) |> json(%{error: "content is required"})
  end

  def fork(conn, %{"id" => id} = params) do
    opts =
      case params["at_message"] do
        nil -> []
        msg_id when is_binary(msg_id) -> [at_message: msg_id]
        _ -> :invalid
      end

    if opts == :invalid do
      conn |> put_status(400) |> json(%{error: "at_message must be a string"})
    else
      opts =
        if Map.has_key?(params, "title"),
          do: Keyword.put(opts, :title, params["title"]),
          else: opts

      fork_session(conn, id, opts)
    end
  end

  defp fork_session(conn, id, opts) do
    case Sessions.fork(id, opts) do
      {:ok, new_session} ->
        conn |> put_status(201) |> json(%{data: serialize_session(new_session)})

      {:error, reason} ->
        conn |> put_status(422) |> json(%{error: format_error(reason)})
    end
  end

  def export_session(conn, %{"id" => id}) do
    case Sessions.export(id) do
      {:ok, json_data} ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("content-disposition", "attachment; filename=\"session-#{id}.json\"")
        |> send_resp(200, json_data)

      {:error, reason} ->
        conn |> put_status(422) |> json(%{error: format_error(reason)})
    end
  end

  def compact(conn, %{"id" => id}) do
    case Sessions.compact(id) do
      {:ok, :no_compaction_needed} ->
        json(conn, %{status: "ok", compacted: false})

      {:ok, %{removed: removed, kept: kept}} ->
        json(conn, %{status: "ok", compacted: true, removed: removed, kept: kept})

      {:error, reason} ->
        conn |> put_status(422) |> json(%{error: format_error(reason)})
    end
  end

  defp send_operator_message(session_id, input) do
    with {:ok, input_context} <-
           InputContext.capture_operator(session_id, %{
             requester_id: Approval.operator_id(),
             origin: "rest"
           }) do
      Sessions.send_message(session_id, input, input_context)
    end
  end

  defp serialize_session(session) do
    %{
      id: session.id,
      title: session.title,
      title_source: session.title_source,
      title_revision: session.title_revision,
      agent: session.agent,
      provider: session.provider,
      model: session.model,
      status: session.status,
      inserted_at: session.inserted_at,
      updated_at: session.updated_at
    }
  end

  defp serialize_session_with_messages(session) do
    base = serialize_session(session)

    messages =
      if Ecto.assoc_loaded?(session.messages) do
        Enum.map(session.messages, &serialize_message/1)
      else
        []
      end

    Map.put(base, :messages, messages)
  end

  defp serialize_message(message) do
    %{
      id: message.id,
      role: message.role,
      parts: Enum.map(message.parts, &serialize_part/1),
      token_count: message.token_count,
      inserted_at: message.inserted_at
    }
    |> put_reply_presentation(EventReply.project(message))
  end

  defp put_reply_presentation(data, nil), do: data
  defp put_reply_presentation(data, view), do: Map.put(data, :reply_presentation, view)

  defp serialize_part(%Synapsis.Part.Text{content: content}) do
    %{type: "text", content: content}
  end

  defp serialize_part(%Synapsis.Part.ToolUse{} = p) do
    %{
      type: "tool_use",
      tool: p.tool,
      tool_use_id: p.tool_use_id,
      input: p.input,
      status: p.status
    }
  end

  defp serialize_part(%Synapsis.Part.ToolResult{} = p) do
    data =
      %{type: "tool_result", tool_use_id: p.tool_use_id, content: p.content, is_error: p.is_error}

    if is_nil(p.projection), do: data, else: Map.put(data, :projection, p.projection)
  end

  defp serialize_part(%Synapsis.Part.Reasoning{content: content}) do
    %{type: "reasoning", content: content}
  end

  defp serialize_part(%Synapsis.Part.File{path: path, content: content}) do
    %{type: "file", path: path, content: content}
  end

  defp serialize_part(%Synapsis.Part.Image{media_type: media_type, data: data}) do
    %{type: "image", media_type: media_type, data: data}
  end

  defp serialize_part(%Synapsis.Part.DeliveredImage{} = part) do
    %{
      type: "delivered_image",
      descriptor: part.descriptor,
      delivery: part.delivery,
      name: part.name
    }
  end

  defp serialize_part(%Synapsis.Part.Video{} = part) do
    %{type: "video", descriptor: part.descriptor, delivery: part.delivery, name: part.name}
  end

  defp serialize_part(%Synapsis.Part.CommittedAudio{} = part),
    do: part |> Map.from_struct() |> Map.put(:type, "committed_audio")

  defp serialize_part(%Synapsis.Part.SpokenAudio{} = part),
    do: part |> Map.from_struct() |> Map.put(:type, "spoken_audio")

  defp serialize_part(%Synapsis.Part.Audio{} = part) do
    %{type: "audio", descriptor: part.descriptor, delivery: part.delivery, name: part.name}
  end

  defp serialize_part(%Synapsis.Part.Agent{agent: agent, message: message}) do
    %{type: "agent", agent: agent, message: message}
  end

  defp serialize_part(_part) do
    %{type: "unknown"}
  end

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(:not_found), do: "Not found"
  defp format_error(:timeout), do: "Request timed out"

  defp format_error(reason) do
    Logger.warning("session_operation_failed", reason: inspect(reason))
    "Operation failed"
  end

  defp format_changeset_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
