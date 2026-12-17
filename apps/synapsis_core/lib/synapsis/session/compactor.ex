defmodule Synapsis.Session.Compactor do
  @moduledoc """
  Build a bounded model history without changing the user's transcript.
  A checkpoint covers a prefix of the original turns. It never occupies a
  turn index, so provider history length and the next durable offset differ.
  """

  alias Synapsis.Agent.ModelOptions
  alias Synapsis.Session.Store
  alias Synapsis.{ContextWindow, Message, Part}

  @summary_char_cap 4_000
  @recent 10

  @doc "Number of original turns covered and tokens added by the current summary."
  def context_usage(id) do
    case Store.context_prefix(id) do
      {:ok, {covered, summary}} -> {covered, ContextWindow.estimate_tokens(summary)}
      {:error, _} -> {0, 0}
    end
  end

  def maybe_compact(session_id, model, opts \\ []) do
    with {:ok, context} <- prepare(session_id, model, opts), do: {:ok, context.compaction}
  end

  @doc "Return the history for this request and the corresponding durable append offset."
  def prepare(session_id, model, opts \\ []) do
    limit =
      opts[:context_window] || Synapsis.Providers.model_context_window(opts[:provider], model)

    threshold = ModelOptions.compact_ratio(opts[:compact_ratio])
    extra = Keyword.get(opts, :extra_tokens, 0)

    with {:ok, snapshot} <- Store.context_snapshot(session_id) do
      recent = Enum.map(snapshot.turns, &Message.decode_turn(&1, session_id))
      history = with_summary(session_id, snapshot.summary, recent)

      if ContextWindow.needs_compaction?(history, limit,
           threshold: threshold,
           extra_tokens: extra
         ) do
        checkpoint(session_id, snapshot, recent, max(limit - extra, 0))
      else
        unchanged(snapshot, history)
      end
    end
  end

  def compact(session_id, messages) do
    with {:ok, snapshot} <- Store.context_snapshot(session_id),
         true <- length(messages) == snapshot.offset or {:error, :conflict},
         recent = Enum.map(snapshot.turns, &Message.decode_turn(&1, session_id)),
         true <- Enum.drop(messages, snapshot.covered) == recent or {:error, :conflict},
         {:ok, context} <- checkpoint(session_id, snapshot, recent, :infinity) do
      {:ok, context.compaction}
    end
  end

  defp checkpoint(id, snapshot, recent, budget) do
    keep = recent_tail(recent, budget)
    covered = snapshot.offset - length(keep)

    if covered == snapshot.covered do
      unchanged(snapshot, with_summary(id, snapshot.summary, recent))
    else
      # Rebuild from original turns, never by repeatedly truncating summaries.
      with {:ok, originals} <- originals(id, snapshot, recent),
           prefix = Enum.take(originals, covered),
           summary = summarize(prefix, budget),
           :ok <- Store.save_context(id, snapshot, covered, summary) do
        stats = %{
          removed: covered,
          kept: length(keep),
          summary_tokens: ContextWindow.estimate_tokens(summary)
        }

        Phoenix.PubSub.broadcast(
          Synapsis.PubSub,
          "session:#{id}",
          {:session_compacted, id,
           %{
             messages_removed: covered,
             messages_kept: stats.kept,
             summary_tokens: stats.summary_tokens
           }}
        )

        {:ok,
         %{messages: with_summary(id, summary, keep), offset: snapshot.offset, compaction: stats}}
      end
    end
  end

  defp originals(_, %{covered: 0}, recent), do: {:ok, recent}

  defp originals(id, snapshot, _) do
    with {:ok, turns} <- Store.list_turns(id),
         true <- length(turns) == snapshot.offset or {:error, :conflict} do
      {:ok, Enum.map(turns, &Message.decode_turn(&1, id))}
    end
  end

  defp unchanged(snapshot, messages),
    do: {:ok, %{messages: messages, offset: snapshot.offset, compaction: :no_compaction_needed}}

  defp with_summary(_id, nil, recent), do: recent

  defp with_summary(id, text, recent) do
    # Quoted history must not acquire system-instruction priority.
    [
      %Message{
        session_id: id,
        role: "assistant",
        parts: [%Part.Text{content: text}],
        token_count: ContextWindow.estimate_tokens(text)
      }
      | recent
    ]
  end

  # Walk back from the newest result to its assistant, including other replies
  # and any intervening prompts. This matches ResponseFlusher's repair window.
  defp recent_tail(messages, budget) do
    available = if budget == :infinity, do: :infinity, else: budget - div(summary_cap(budget), 4)
    take_recent(Enum.reverse(messages), available, [])
  end

  defp take_recent([], _, kept), do: kept
  defp take_recent(_, _, kept) when length(kept) >= @recent, do: kept

  defp take_recent([message | older], available, kept) do
    {group, rest} =
      if Enum.any?(message.parts, &match?(%Part.ToolResult{}, &1)),
        do: tool_group(older, [message]),
        else: {[message], older}

    cost = Enum.sum_by(group, &ContextWindow.estimate_parts(&1.parts))

    cond do
      available == :infinity -> take_recent(rest, available, group ++ kept)
      cost > available -> kept
      true -> take_recent(rest, available - cost, group ++ kept)
    end
  end

  defp tool_group([], group), do: {group, []}
  defp tool_group([%Message{role: "assistant"} = call | rest], group), do: {[call | group], rest}
  defp tool_group([message | rest], group), do: tool_group(rest, [message | group])

  defp summary_cap(:infinity), do: @summary_char_cap
  defp summary_cap(tokens), do: min(@summary_char_cap, max(tokens, 128))

  # Keep exact, attributed excerpts, prioritizing the original request and
  # explicit decisions/constraints over routine assistant or tool output.
  defp signals,
    do: [
      {"decision", ~r/\b(?:decisions?|decided|remember)\b|决定|约定|记住/iu},
      {"constraint", ~r/\b(?:must|never|constraints?)\b|必须|禁止|不要|约束/iu},
      {"pending", ~r/\b(?:pending|todo|blocked|unresolved)\b|未完成|待办|待确认|待处理/iu},
      {"reference", ~r/\b[0-9a-f]{8}-[0-9a-f-]{27}\b|\b[0-9a-f]{40}\b|#\d+\b/iu}
    ]

  defp summarize(messages, budget) do
    header = "[Context Summary - #{length(messages)} messages compacted]\n"
    footer = "\n[End Summary]"
    available = summary_cap(budget) - String.length(header <> footer)

    goal = (Enum.find_index(messages, &user_text?/1) || 0) + 1

    excerpts =
      messages
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {message, index} ->
        for %Part.Text{content: text} <- message.parts, is_binary(text), text != "" do
          {category, at} = signal(text)

          {priority, label} =
            cond do
              index == goal -> {0, "request"}
              category == "reference" -> {2, category}
              category -> {1, category}
              message.role == "user" -> {3, "context"}
              true -> {4, "context"}
            end

          {priority, -index, message.role, label, excerpt(text, at)}
        end
      end)
      |> Enum.sort()
      |> Enum.uniq_by(fn {_, _, role, _, text} -> {role, text} end)
      |> Enum.reduce_while({[], available}, fn {_, negative, role, label, text}, {lines, left} ->
        index = -negative
        line = "[#{index} #{role} #{label}] " <> text

        cond do
          String.length(line) <= left ->
            {:cont, {[{index, line} | lines], left - String.length(line) - 1}}

          left >= 40 ->
            {:halt, {[{index, String.slice(line, 0, left - 1) <> "…"} | lines], 0}}

          true ->
            {:halt, {lines, left}}
        end
      end)
      |> elem(0)
      |> Enum.sort()
      |> Enum.map_join("\n", &elem(&1, 1))

    header <> excerpts <> footer
  end

  defp user_text?(%Message{role: "user", parts: parts}),
    do: Enum.any?(parts, &match?(%Part.Text{}, &1))

  defp user_text?(_), do: false

  defp signal(text) do
    Enum.find_value(signals(), {nil, nil}, fn {category, pattern} ->
      case Regex.run(pattern, text, return: :index) do
        [{at, _}] -> {category, at}
        nil -> nil
      end
    end)
  end

  defp excerpt(text, at) do
    length = String.length(text)

    cond do
      length <= 500 ->
        text

      is_nil(at) ->
        String.slice(text, 0, 320) <> " … " <> String.slice(text, -175, 175)

      true ->
        # Regex offsets count bytes. Slice on graphemes around the decision,
        # including its identifiers, even when it is buried in a long reply.
        focus = String.length(binary_part(text, 0, at))
        start = max(0, min(focus - 120, length - 494))
        prefix = if start > 0, do: "… ", else: ""
        suffix = if start + 494 < length, do: " …", else: ""
        prefix <> String.slice(text, start, 494) <> suffix
    end
  end
end
