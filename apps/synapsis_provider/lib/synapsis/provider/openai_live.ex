defmodule Synapsis.Provider.OpenAILive do
  @moduledoc "Connection settings and client events for OpenAI's full-duplex Live API."

  @websocket_url "wss://api.openai.com/v1/live/sessions"
  @provider_types ~w(openai openai_responses openai_compat)
  @pcm_bytes 96_000
  @caption_bytes 32_000
  @transcripts ~w(session.input_transcript.delta session.output_transcript.delta)
  @mute_acks ~w(session.input_audio.muted session.input_audio.unmuted)
  @append_acks ~w(session.thinking.appended session.commentary.appended)
  @handled_events @transcripts ++
                    @mute_acks ++
                    @append_acks ++
                    ~w(session.started session.output_audio.delta session.delegation.created session.usage.updated session.closed error)
  @close_reasons ~w(close_requested expired content remote_hangup connection_lost)

  defguardp valid_id(id) when is_binary(id) and byte_size(id) in 1..256

  @doc "Resolve a server-side API key for the official OpenAI Live endpoint."
  def connection(config) when is_map(config) do
    key = value(config, :api_key)

    cond do
      value(config, :oauth) == true ->
        {:error, :oauth_unsupported}

      value(config, :type) not in @provider_types or
          not official_endpoint?(value(config, :base_url)) ->
        {:error, :invalid_openai_live_provider}

      not is_binary(key) or not Regex.match?(~r/\A[!-~]+\z/, key) ->
        {:error, :missing_api_key}

      true ->
        {:ok, %{websocket_url: @websocket_url, headers: [{"authorization", "Bearer " <> key}]}}
    end
  end

  @doc false
  def official_endpoint?(base) when is_binary(base) do
    case URI.new(base) do
      {:ok,
       %URI{
         scheme: "https",
         host: host,
         port: 443,
         userinfo: nil,
         query: nil,
         fragment: nil,
         path: path
       }}
      when is_binary(host) and path in [nil, "", "/", "/v1", "/v1/"] ->
        String.downcase(host, :ascii) == "api.openai.com"

      _ ->
        false
    end
  end

  def official_endpoint?(_), do: false

  defp value(config, key), do: Map.get(config, key, Map.get(config, Atom.to_string(key)))

  @doc "Start Live with client-managed delegation and the most recent text history."
  def start(model, voice, instructions, history \\ []) do
    %{
      type: "session.start",
      session: %{
        model: model,
        instructions: instructions,
        audio: %{format: %{type: "audio/pcm", rate: 24_000}, output: %{voice: voice}},
        delegation: %{type: "client"},
        input: history |> Enum.take(-128) |> Enum.map(&history_item/1),
        store: false
      }
    }
  end

  defp history_item(%{role: role, text: text}) when role in [:developer, :user, :assistant] do
    content_type = if role == :assistant, do: "output_text", else: "input_text"
    %{type: "message", role: Atom.to_string(role), content: [%{type: content_type, text: text}]}
  end

  def audio(pcm), do: %{type: "session.input_audio.append", audio: Base.encode64(pcm)}

  def mute(muted, event_id \\ Ecto.UUID.generate()) when is_boolean(muted) do
    type = if muted, do: "session.input_audio.mute", else: "session.input_audio.unmute"
    %{type: type, event_id: event_id}
  end

  def thinking(content, delegation_id, event_id) do
    %{
      type: "session.thinking.append",
      content: content,
      delegation_id: delegation_id,
      event_id: event_id
    }
  end

  def commentary(content, delegation_id, event_id) do
    %{
      type: "session.commentary.append",
      content: content,
      delegation_id: delegation_id,
      event_id: event_id
    }
  end

  def close, do: %{type: "session.close"}

  @doc "Decode events from the primary Live WebSocket into voice session actions."
  def event(%{"type" => "session.started", "session" => %{"id" => id}}) when valid_id(id),
    do: :started

  def event(%{"type" => "session.output_audio.delta", "delta" => delta})
      when is_binary(delta) and byte_size(delta) <= div(@pcm_bytes * 4, 3) do
    case Base.decode64(delta) do
      {:ok, pcm} when byte_size(pcm) in 2..@pcm_bytes and rem(byte_size(pcm), 2) == 0 ->
        {:pcm, pcm}

      _ ->
        {:error, :invalid_live_event}
    end
  end

  def event(%{"type" => type, "delta" => text, "start_ms" => first, "end_ms" => last})
      when type in @transcripts and is_binary(text) and byte_size(text) <= @caption_bytes and
             is_integer(first) and first >= 0 and is_integer(last) and last >= first do
    role = if type == "session.input_transcript.delta", do: :user, else: :assistant
    {:transcript, role, text, first, last}
  end

  def event(%{
        "type" => "session.delegation.created",
        "delegation" => %{"id" => id, "target" => "client"},
        "offset_ms" => offset
      })
      when valid_id(id) and is_integer(offset) and offset >= 0,
      do: {:delegation, id, offset}

  def event(%{"type" => type} = ack) when type in @mute_acks or type in @append_acks do
    case ack["client_event_id"] do
      id when is_nil(id) or valid_id(id) ->
        if type in @mute_acks,
          do: {:muted, id, type == "session.input_audio.muted"},
          else: {:appended, id}

      _ ->
        {:error, :invalid_live_event}
    end
  end

  def event(%{"type" => "session.usage.updated", "usage" => %{"seconds" => seconds}})
      when is_number(seconds) and seconds >= 0,
      do: {:usage, seconds}

  def event(%{"type" => "session.closed", "reason" => reason} = event) when is_binary(reason) do
    reason = if reason in @close_reasons, do: reason, else: "unknown"

    case event["usage"] do
      nil ->
        {:closed, reason, nil}

      %{"seconds" => seconds} when is_number(seconds) and seconds >= 0 ->
        {:closed, reason, seconds}

      _ ->
        {:error, :invalid_live_event}
    end
  end

  def event(%{"type" => "error", "error" => error} = event) when is_map(error) do
    id = error["client_event_id"] || event["client_event_id"]
    code = error["code"]

    if is_nil(id) or valid_id(id) do
      code =
        if is_binary(code) and byte_size(code) in 1..128 and
             Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, code),
           do: code,
           else: "unknown"

      {:rejected, id, code}
    else
      {:error, :invalid_live_event}
    end
  end

  def event(%{"type" => type}) when is_binary(type) and type not in @handled_events, do: :ignore
  def event(_), do: {:error, :invalid_live_event}
end
