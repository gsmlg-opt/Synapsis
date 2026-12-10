defmodule Synapsis.Voice.LiveCall do
  @moduledoc false

  # Live transcripts have clocks but no upstream turn or item IDs. Keep a
  # short timestamped context for client delegations, independent of playback.
  defstruct recent: [],
            delegations: %{},
            last_delegation_ms: -1,
            pending: %{},
            pending_audio: nil,
            playback_id: nil,
            suppress_audio: false,
            mute_event: nil,
            start_sent: false,
            hangup_reason: nil,
            closed: false,
            usage: nil

  def remember(call, role, text, start_ms, end_ms) do
    entry = %{
      role: role,
      text: text,
      start_ms: start_ms,
      end_ms: end_ms,
      used: false,
      typed: false
    }

    %{call | recent: Enum.take([entry | call.recent], 64)}
  end

  def typed(call, text) do
    time = Enum.reduce(call.recent, 0, fn entry, latest -> max(entry.end_ms, latest) end)
    updated = remember(call, :user, text, time, time)
    [entry | older] = updated.recent
    %{updated | recent: [%{entry | typed: true} | older]}
  end

  def take_request(call, previous_offset, offset) do
    # A client delegation has no task text. Consume only fresh caller input
    # in this delegation's window; previously executed instructions may still
    # be useful background but must never start another operation on their own.
    in_window = fn entry ->
      entry.role == :user and not entry.used and entry.start_ms <= offset and
        (entry.typed or (previous_offset < offset and entry.end_ms > previous_offset))
    end

    current =
      call.recent |> Enum.reverse() |> Enum.filter(in_window) |> Enum.sort_by(& &1.start_ms)

    request = Enum.map_join(current, "", & &1.text)

    if String.trim(request) != "" do
      background =
        call.recent
        |> Enum.reverse()
        |> Enum.filter(&(&1.start_ms <= offset and not in_window.(&1)))
        |> Enum.sort_by(& &1.start_ms)
        |> Enum.map_join("\n", &"#{&1.role}: #{&1.text}")

      prompt =
        "Prior conversation for reference:\n" <>
          tail(background, 3_000) <>
          "\nCurrent caller request:\n" <> tail(request, 5_000)

      recent =
        Enum.map(call.recent, fn entry ->
          if in_window.(entry), do: %{entry | used: true}, else: entry
        end)

      {prompt, %{call | recent: recent}}
    end
  end

  defp tail(text, count), do: String.slice(text, max(String.length(text) - count, 0), count)

  # Each context append has a 500-token ceiling. A UTF-8 byte bound also
  # covers languages whose tokens do not correspond to whitespace.
  def commentary_chunks(text) do
    text
    |> String.codepoints()
    |> Enum.chunk_while(
      {[], 0},
      fn point, {parts, size} ->
        if size + byte_size(point) <= 440 do
          {:cont, {[point | parts], size + byte_size(point)}}
        else
          {:cont, parts |> Enum.reverse() |> IO.iodata_to_binary(), {[point], byte_size(point)}}
        end
      end,
      fn
        {[], _} = acc -> {:cont, acc}
        {parts, _} -> {:cont, parts |> Enum.reverse() |> IO.iodata_to_binary(), {[], 0}}
      end
    )
  end
end
