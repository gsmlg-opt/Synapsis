defmodule Synapsis.Voice.LiveHistory do
  @moduledoc false

  alias Synapsis.{Message, Part}

  def transcript(session_id, generation, role, text, first, last, event_id \\ nil) do
    id =
      if is_binary(event_id) and byte_size(event_id) in 1..256 do
        Base.url_encode64(:crypto.hash(:sha256, generation <> ":" <> event_id), padding: false)
      else
        Ecto.UUID.generate()
      end

    %Message{
      id: "live-" <> id,
      session_id: session_id,
      role: Atom.to_string(role),
      parts: [%Part.Text{content: text}],
      inserted_at: DateTime.utc_now(),
      input_provenance: %{
        "kind" => "live_transcript",
        "generation" => generation,
        "start_ms" => first,
        "end_ms" => last
      }
    }
  end

  # Provider timestamps remain on the durable fragments. The display and the
  # next session share a readable caption without changing durable turn indexes.
  def group_captions(messages), do: messages |> Enum.reduce([], &join_caption/2) |> Enum.reverse()

  defp join_caption(
         %{
           role: role,
           parts: [%Part.Text{content: next}],
           input_provenance: %{
             "kind" => "live_transcript",
             "generation" => gen,
             "start_ms" => first,
             "end_ms" => last
           }
         } = fragment,
         [
           %{
             role: role,
             parts: [%Part.Text{content: text}],
             input_provenance:
               %{"kind" => "live_transcript", "generation" => gen, "end_ms" => previous} = clock
           } = message
           | rest
         ]
       )
       when first >= previous - 200 and first <= previous + 1_000 do
    if byte_size(text) + byte_size(next) <= 8_000 do
      [
        %{
          message
          | parts: [%Part.Text{content: text <> next}],
            input_provenance: %{clock | "end_ms" => max(last, previous)}
        }
        | rest
      ]
    else
      [fragment, message | rest]
    end
  end

  defp join_caption(message, rest), do: [message | rest]

  def task_results(session_id) do
    case Synapsis.Runtime.Store.list_facts_by_identity(session_id, :live_task_result) do
      {:ok, results} -> results
      _ -> %{}
    end
  end

  def seed(messages, facts) do
    # Reserve room for completed backend work when the previous call ended
    # before the model could speak its result. Never reissue an old delegation.
    results =
      facts
      |> Map.get(:live_task_result, %{})
      |> Map.values()
      |> Enum.sort_by(& &1.completed_at, :desc)
      |> Enum.take(4)
      |> Enum.reverse()
      |> Enum.map(fn result ->
        %{
          role: :user,
          text: "[Prior delegated task result] " <> String.slice(result.text, 0, 240)
        }
      end)

    budget = 8_000 - Enum.sum(Enum.map(results, &byte_size(&1.text)))

    {items, _} =
      messages
      |> Enum.take(-512)
      |> group_captions()
      |> Enum.reverse()
      |> Enum.reduce_while({[], 0}, fn message, {items, bytes} ->
        case seed_text(message, facts) do
          {role, text} when is_binary(text) and text != "" ->
            if bytes + byte_size(text) <= budget and length(items) + length(results) < 128 do
              {:cont, {[%{role: role, text: text} | items], bytes + byte_size(text)}}
            else
              {:halt, {items, bytes}}
            end

          _ ->
            {:cont, {items, bytes}}
        end
      end)

    items ++ results
  end

  defp seed_text(%{role: "user", parts: [%Part.CommittedAudio{} = part]}, facts) do
    {:user, get_in(facts, [:voice_transcript, part.connection_generation <> ":" <> part.item_id])}
  end

  # Live captions cannot be tied to PCM items. Only seed spoken output when
  # the endpoint confirmed playback of that specific item.
  defp seed_text(%{role: "assistant", parts: [%Part.SpokenAudio{} = part]}, facts) do
    key = Enum.join([part.connection_generation, part.item_id, part.content_index], ":")

    if match?(%{generated: true, interrupted: false}, get_in(facts, [:voice_playback, key])),
      do: {:assistant, part.text}
  end

  defp seed_text(%{role: "user", parts: parts}, _facts) do
    {:user, Enum.join(for(%Part.Text{content: text} <- parts, do: text), "\n")}
  end

  defp seed_text(_, _), do: nil
end
