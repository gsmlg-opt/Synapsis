defmodule Synapsis.Session.Titles do
  @moduledoc "Session title authority and public projection."
  alias Synapsis.Session.{Store, TitleStore}

  def initialize(id, title), do: TitleStore.initialize(id, TitleStore.new(title))
  defdelegate project(meta), to: TitleStore
  defdelegate project(id, meta, opts \\ []), to: TitleStore
  defdelegate project_existing(id, meta), to: TitleStore
  defdelegate project_many(entries), to: TitleStore

  def manual(id, title) when is_binary(title) do
    title = String.trim(title)

    if String.valid?(title) and String.length(title) in 1..500 do
      with {:ok, state} <- TitleStore.manual(id, title),
           :ok <- broadcast(id, state),
           do: {:ok, state}
    else
      {:error, :invalid_title}
    end
  end

  def manual(_, _), do: {:error, :invalid_title}

  def claim(id, source_ref, owner \\ self(), expected_incarnation \\ nil),
    do: TitleStore.claim(id, Ecto.UUID.generate(), source_ref, owner, expected_incarnation)

  def finish(id, claimed, result) do
    result =
      case TitleStore.finish(id, claimed, result) do
        {:error, :stale_source} -> TitleStore.finish(id, claimed, {:error, :cancelled})
        other -> other
      end

    with {:ok, state} <- result,
         :ok <- broadcast(id, state),
         do: {:ok, state}
  end

  def select_input(text) when is_binary(text) do
    if String.valid?(text) do
      text = String.trim(text)
      controls = ~w(/new /reset /clear /compact /help /cancel /retry)
      command = text |> String.split(~r/\s/u, parts: 2) |> List.first()

      if text != "" and command not in controls do
        selected = text |> String.graphemes() |> Enum.take(2_000) |> take_bytes(8_192)
        if selected == "", do: :ineligible, else: {:ok, selected}
      else
        :ineligible
      end
    else
      :ineligible
    end
  end

  def select_input(_), do: :ineligible

  defp take_bytes(graphemes, limit) do
    graphemes
    |> Enum.reduce_while({[], 0}, fn grapheme, {acc, size} ->
      if size + byte_size(grapheme) <= limit,
        do: {:cont, {[grapheme | acc], size + byte_size(grapheme)}},
        else: {:halt, {acc, size}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp broadcast(id, state) do
    with {:ok, meta} <- Store.get_meta(id) do
      event =
        {"session_title_updated",
         Map.merge(Map.take(state, [:title, :title_source, :title_revision]), %{
           session_id: id,
           title_incarnation: state.incarnation
         })}

      Phoenix.PubSub.broadcast(Synapsis.PubSub, "session:#{id}", event)

      Phoenix.PubSub.broadcast(
        Synapsis.PubSub,
        "agent:#{meta[:agent] || meta["agent"]}:sessions",
        event
      )

      :ok
    end
  end
end
