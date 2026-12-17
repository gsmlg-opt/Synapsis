defmodule Synapsis.Message do
  @moduledoc """
  Message entity — a single turn in a conversation.

  ADR-006 C4: an `embedded_schema` (no DB table). The durable copy of a session's
  messages lives in the node-local Concord store as ordered `turns/<n>` entries
  (see `Synapsis.Session.Store`). This struct is the in-memory shape; the live
  authority during a turn is the session process.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias Synapsis.Session.Store

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  embedded_schema do
    field(:role, :string)
    field(:parts, {:array, Synapsis.Part}, default: [])
    field(:token_count, :integer, default: 0)
    field(:session_id, :binary_id)
    field(:inserted_at, :utc_datetime_usec)
    field(:input_provenance, :map)
    field(:internal_turn_source, :string)
    field(:reply_presentation, :map)
  end

  @valid_roles ~w(user assistant system)

  def changeset(message, attrs) do
    message
    |> cast(attrs, [:id, :role, :parts, :token_count, :session_id])
    |> validate_required([:role, :session_id])
    |> validate_inclusion(:role, @valid_roles)
  end

  @doc """
  List all messages for a session, ordered, from the durable Concord turns.

  Decodes each `turns/<n>` entry (written by `Snapshot.encode_message/1`) back
  into a `%Message{}`. Returns `[]` when the session has no durable snapshot.
  """
  @spec list_by_session(String.t()) :: [%__MODULE__{}]
  def list_by_session(session_id) when is_binary(session_id) do
    case Store.list_turns(session_id) do
      {:ok, turns} -> Enum.map(turns, &decode_turn(&1, session_id))
      _ -> []
    end
  end

  @doc "Read one durable message at its zero-based turn index."
  def get_by_index(session_id, index) do
    with {:ok, turn} <- Store.get_turn(session_id, index) do
      {:ok, decode_turn(turn, session_id)}
    end
  end

  @doc "List at most `limit` newest messages in chronological order."
  @spec list_recent_by_session(String.t(), pos_integer()) :: [%__MODULE__{}]
  def list_recent_by_session(session_id, limit)
      when is_binary(session_id) and is_integer(limit) and limit > 0 do
    case Store.list_recent_turns(session_id, limit) do
      {:ok, turns} -> Enum.map(turns, &decode_turn(&1, session_id))
      _error -> []
    end
  end

  @doc """
  Append a message to a session's durable turns. Accepts a `%Message{}` or an
  attrs map; assigns an id/timestamp when missing. Returns `{:ok, message}`.
  """
  @spec append(String.t(), %__MODULE__{} | map()) :: {:ok, %__MODULE__{}} | {:error, term()}
  def append(session_id, %__MODULE__{} = message) do
    message = ensure_identity(%{message | session_id: session_id})

    case Store.replace_turns(session_id, encode_all(list_by_session(session_id) ++ [message])) do
      :ok -> {:ok, message}
      error -> error
    end
  end

  def append(session_id, attrs) when is_map(attrs) do
    append(session_id, struct(__MODULE__, atomize(attrs)))
  end

  @doc "Replace a session's entire message list (used by fork/share)."
  @spec persist_list(String.t(), [%__MODULE__{}]) :: :ok
  def persist_list(session_id, messages) when is_list(messages) do
    Store.replace_turns(session_id, encode_all(messages))
  end

  @doc "Replace a session's entire message list and metadata in one publication."
  @spec persist_list(String.t(), [%__MODULE__{}], map()) :: :ok | {:error, term()}
  def persist_list(session_id, messages, meta) when is_list(messages) and is_map(meta) do
    Store.replace_turns(session_id, encode_all(messages), meta)
  end

  @doc "Update a single message (matched by id) within its session's turns."
  @spec update_message(%__MODULE__{}) :: {:ok, %__MODULE__{}} | {:error, term()}
  def update_message(%__MODULE__{id: id, session_id: session_id} = message)
      when is_binary(id) and is_binary(session_id) do
    updated =
      session_id
      |> list_by_session()
      |> Enum.map(fn m -> if m.id == id, do: message, else: m end)

    case persist_list(session_id, updated) do
      :ok -> {:ok, message}
      error -> error
    end
  end

  @doc "Encode a `%Message{}` into a durable turn map (id-stamped)."
  def encode(%__MODULE__{} = message) do
    %{
      id: message.id,
      role: message.role,
      token_count: message.token_count || 0,
      inserted_at: message.inserted_at,
      parts: Enum.map(message.parts || [], &encode_part/1)
    }
    |> put_optional(:input_provenance, message.input_provenance)
    |> put_optional(:internal_turn_source, message.internal_turn_source)
    |> put_optional(:reply_presentation, message.reply_presentation)
  end

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  defp encode_all(messages), do: Enum.map(messages, &encode/1)

  defp ensure_identity(%__MODULE__{} = m) do
    %{
      m
      | id: m.id || Ecto.UUID.generate(),
        inserted_at: m.inserted_at || DateTime.utc_now()
    }
  end

  defp atomize(attrs) do
    Map.new(attrs, fn
      {k, v} when is_atom(k) -> {k, v}
      {k, v} -> {String.to_existing_atom(to_string(k)), v}
    end)
  rescue
    _ -> attrs
  end

  defp encode_part(%Synapsis.Part.Text{content: content}),
    do: %{type: "text", text: content || ""}

  defp encode_part(%Synapsis.Part.ToolUse{} = p),
    do: %{
      type: "tool_use",
      id: p.tool_use_id,
      name: p.tool,
      input: p.input || %{},
      status: to_string(p.status || :pending)
    }

  defp encode_part(%Synapsis.Part.ToolResult{} = part) do
    data = %{
      type: "tool_result",
      tool_use_id: part.tool_use_id,
      content: part.content || "",
      is_error: part.is_error || false
    }

    if is_nil(part.projection), do: data, else: Map.put(data, :projection, part.projection)
  end

  defp encode_part(%Synapsis.Part.Reasoning{} = reasoning),
    do: %{
      type: "reasoning",
      content: reasoning.content || "",
      signature: reasoning.signature,
      provider_states: reasoning.provider_states || []
    }

  defp encode_part(%Synapsis.Part.Agent{agent: agent, message: message}),
    do: %{type: "agent", agent: agent, message: message}

  defp encode_part(%Synapsis.Part.File{path: path, content: content}),
    do: %{type: "file", path: path, content: content}

  defp encode_part(%Synapsis.Part.Image{media_type: mt, data: data, path: path}),
    do: %{type: "image", media_type: mt, data: data, path: path}

  defp encode_part(%Synapsis.Part.DeliveredImage{} = part),
    do: %{
      type: "delivered_image",
      descriptor: part.descriptor,
      delivery: part.delivery,
      name: part.name
    }

  defp encode_part(%Synapsis.Part.Video{} = part),
    do: %{type: "video", descriptor: part.descriptor, delivery: part.delivery, name: part.name}

  defp encode_part(%Synapsis.Part.Audio{} = part),
    do: %{type: "audio", descriptor: part.descriptor, delivery: part.delivery, name: part.name}

  defp encode_part(%Synapsis.Part.SpokenAudio{} = part),
    do: part |> Map.from_struct() |> Map.put(:type, "spoken_audio")

  defp encode_part(%Synapsis.Part.CommittedAudio{} = part),
    do: %{
      type: "committed_audio",
      item_id: part.item_id,
      connection_generation: part.connection_generation
    }

  defp encode_part(other), do: %{type: "unknown", raw: inspect(other)}

  @doc "Decode a durable turn from a session store snapshot."
  def decode_turn(turn, session_id) do
    %__MODULE__{
      id: fetch(turn, :id),
      role: fetch(turn, :role),
      token_count: fetch(turn, :token_count) || 0,
      inserted_at: fetch(turn, :inserted_at),
      session_id: session_id,
      input_provenance: fetch(turn, :input_provenance),
      internal_turn_source: fetch(turn, :internal_turn_source),
      reply_presentation: fetch(turn, :reply_presentation),
      parts: turn |> fetch(:parts) |> List.wrap() |> Enum.map(&decode_part/1)
    }
  end

  defp decode_part(%{type: "text"} = p), do: %Synapsis.Part.Text{content: fetch(p, :text) || ""}

  defp decode_part(%{type: "tool_use"} = p),
    do: %Synapsis.Part.ToolUse{
      tool: fetch(p, :name),
      tool_use_id: fetch(p, :id),
      input: fetch(p, :input) || %{},
      status: decode_status(fetch(p, :status))
    }

  defp decode_part(%{type: "tool_result"} = p),
    do: %Synapsis.Part.ToolResult{
      tool_use_id: fetch(p, :tool_use_id),
      content: fetch(p, :content) || "",
      projection: fetch(p, :projection),
      is_error: fetch(p, :is_error) || false
    }

  defp decode_part(%{type: "reasoning"} = p),
    do: %Synapsis.Part.Reasoning{
      content: fetch(p, :content) || fetch(p, :text) || "",
      signature: fetch(p, :signature),
      provider_states: fetch(p, :provider_states) || []
    }

  defp decode_part(%{type: "agent"} = p),
    do: %Synapsis.Part.Agent{agent: fetch(p, :agent), message: fetch(p, :message)}

  defp decode_part(%{type: "file"} = p),
    do: %Synapsis.Part.File{path: fetch(p, :path), content: fetch(p, :content)}

  defp decode_part(%{type: "image"} = p),
    do: %Synapsis.Part.Image{
      media_type: fetch(p, :media_type),
      data: fetch(p, :data),
      path: fetch(p, :path)
    }

  defp decode_part(%{type: "delivered_image"} = p),
    do: %Synapsis.Part.DeliveredImage{
      descriptor: fetch(p, :descriptor),
      delivery: fetch(p, :delivery),
      name: fetch(p, :name)
    }

  defp decode_part(%{type: "video"} = p),
    do: %Synapsis.Part.Video{
      descriptor: fetch(p, :descriptor),
      delivery: fetch(p, :delivery),
      name: fetch(p, :name)
    }

  defp decode_part(%{type: "audio"} = p),
    do: %Synapsis.Part.Audio{
      descriptor: fetch(p, :descriptor),
      delivery: fetch(p, :delivery),
      name: fetch(p, :name)
    }

  defp decode_part(%{type: "spoken_audio"} = part), do: Synapsis.Part.SpokenAudio.from_map(part)

  defp decode_part(%{type: "committed_audio"} = part),
    do: %Synapsis.Part.CommittedAudio{
      item_id: fetch(part, :item_id),
      connection_generation: fetch(part, :connection_generation)
    }

  defp decode_part(_other), do: %Synapsis.Part.Text{content: ""}

  defp decode_status(nil), do: :pending
  defp decode_status(s) when is_atom(s), do: s

  defp decode_status(s) when is_binary(s) do
    String.to_existing_atom(s)
  rescue
    ArgumentError -> :pending
  end

  # Concord round-trips atom-keyed maps, but tolerate string keys defensively.
  defp fetch(map, key) when is_atom(key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end
end
