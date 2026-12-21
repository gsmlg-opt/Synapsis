defmodule Synapsis.AutomationMonitor do
  @moduledoc """
  Persistent checkpoints and outstanding chat notifications for recurring monitors.

  The Agent supplies the decision for a given checkpoint. Its Run, history entry,
  checkpoint and pending notification share one conditional transaction.
  """

  alias Concord.Turso, as: KV

  @states "coord/automation_monitors/"
  @pending "coord/automation_notifications/"
  @timeout 5_000

  @doc false
  def prepare(_adapter, run, nil), do: {:ok, run, [], []}

  def prepare(adapter, run, {session, source, id, decide}) do
    key = @states <> session <> "/" <> source <> "/" <> id
    meta = Synapsis.Session.Store.meta_key(session)

    with {:ok, _} <- adapter.get(meta, timeout: @timeout),
         {:ok, previous, compare} <- snapshot(adapter, key) do
      {updated, checkpoint} = decide.(previous)
      # Serialize the check and its notification under the same checkpoint
      # fence. A run UUID and the wall clock do not express commit order.
      sequence = (previous["sequence"] || 0) + 1
      updated = put_in(updated.metadata["automation_delivery"]["sequence"], sequence)
      puts = [{:put, key, Map.put(checkpoint, "sequence", sequence), %{}}]

      notifications =
        if updated.metadata["automation_delivery"]["status"] == "pending" do
          [{:put, @pending <> "#{session}/#{announcement_id(updated)}/announce", run.id, %{}}]
        else
          []
        end

      {:ok, updated, [compare, {:exists, meta, :==, true}], puts ++ notifications}
    else
      {:error, :not_found} ->
        # A deleted destination must not leave an orphaned notification or
        # erase the terminal run. Never redirect it to another conversation.
        delivery = %{
          "mode" => "on_change",
          "source_session_id" => session,
          "status" => "unavailable"
        }

        {:ok, put_in(run.metadata["automation_delivery"], delivery), [], []}

      {:error, _} = error ->
        error
    end
  end

  defp snapshot(adapter, key) do
    case adapter.get(key, timeout: @timeout) do
      {:error, :not_found} ->
        {:ok, nil, {:exists, key, :==, false}}

      {:ok, raw} ->
        previous = Concord.Compression.decompress(raw)
        {:ok, previous, {:value, key, :==, previous}}

      {:error, _} = error ->
        error
    end
  end

  @doc "The session receipt doubles as the ordered pending key for this check."
  def announcement_id(
        %{
          id: id,
          metadata: %{
            "automation_delivery" => %{"mode" => "on_change", "sequence" => sequence},
            "automation_ref" => %{"source" => _, "id" => _}
          }
        } = run
      )
      when is_integer(sequence) and sequence > 0 do
    position = Integer.to_string(sequence) |> String.pad_leading(20, "0")
    monitor_prefix(run) <> position <> "/" <> id
  end

  def announcement_id(run), do: run.id

  defp monitor_prefix(run) do
    %{"source" => source, "id" => id} = run.metadata["automation_ref"]
    "monitor/#{source}/#{id}/"
  end

  @doc "Read pending Run IDs in checkpoint order without scanning run or session history."
  def pending_page(cursor \\ nil) do
    lower = if cursor, do: cursor <> <<0>>, else: @pending
    page(lower, @pending <> "~")
  end

  @doc "A later check can also resume notices missed before the chat acknowledged admission."
  def pending_before(run) do
    session = run.metadata["automation_delivery"]["source_session_id"]
    prefix = @pending <> session <> "/"
    page(prefix <> monitor_prefix(run), prefix <> announcement_id(run))
  end

  defp page(lower, upper) do
    with {:ok, records, page} <-
           KV.list(range: {lower, upper}, limit: 32, queue: true, timeout: @timeout) do
      ids = Enum.map(records, &Concord.Compression.decompress(&1.value))
      {:ok, ids, if(page.has_more, do: page.last_key)}
    end
  end

  @doc "Distinguish committed notices awaiting admission from an uncertain receipt."
  def unobserved_status(receipt_id, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      case KV.get(@pending <> receipt_id, timeout: remaining) do
        {:ok, _} -> {:ok, %{"status" => "pending"}}
        {:error, :not_found} -> {:ok, %{"status" => "unknown_outcome"}}
        error -> error
      end
    else
      {:error, :timeout}
    end
  end

  @doc false
  def completion_ops(session, delivery_id) when is_binary(delivery_id) do
    case String.split(delivery_id, "/") do
      [
        ^session,
        "monitor",
        source,
        <<_::binary-size(36)>>,
        <<_::binary-size(20)>>,
        <<_::binary-size(36)>>,
        "announce"
      ]
      when source in ["routine", "heartbeat"] ->
        [{:delete, {:key, @pending <> delivery_id}, %{}}]

      _ ->
        []
    end
  end

  def completion_ops(_, _), do: []

  @doc false
  def delete_session_ops(id) do
    for prefix <- [@pending, @states], do: {:delete, {:prefix, prefix <> id <> "/"}, %{}}
  end
end
