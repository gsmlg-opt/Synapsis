defmodule Synapsis.Session.LocalTaskStore do
  @moduledoc """
  Session-owned receipts for direct Codex and Sigma tasks. The UUID lookup and
  newest-first history are installed together before a turn can be submitted.
  Deleting the session removes both, and late updates cannot recreate them.
  """

  alias Concord.Turso, as: KV
  alias Synapsis.Session.Store

  @timeout 5_000

  def reserve(session_id, %{"task_id" => id, "created_at" => created} = task) do
    lookup = lookup_key(session_id, id)
    key = task_key(session_id, created, id)

    write(session_id, [{:exists, lookup, :==, false}], [
      {:put, lookup, created, %{}},
      {:put, key, task, %{}}
    ])
  end

  def update(
        session_id,
        %{"task_id" => id, "created_at" => created} = previous,
        %{"task_id" => id, "created_at" => created} = task
      ) do
    key = task_key(session_id, created, id)
    write(session_id, [{:value, key, :==, previous}], [{:put, key, task, %{}}])
  end

  def fetch(session_id, id) do
    with {:ok, created} <- KV.get(lookup_key(session_id, id), timeout: @timeout),
         {:ok, task} <- KV.get(task_key(session_id, created, id), timeout: @timeout) do
      {:ok, Concord.Compression.decompress(task)}
    end
  end

  def recent(session_id, limit) when limit in 1..20 do
    with {:ok, tasks, next} <- page(session_id, limit), do: {:ok, tasks, not is_nil(next)}
  end

  @doc "Continue a descending history strictly before the last timestamp and task ID."
  def page(session_id, limit, before \\ nil) when limit in 1..20 do
    prefix = prefix(session_id)

    upper =
      case before do
        nil -> prefix <> "\u{10FFFF}"
        {created, id} -> task_key(session_id, created, id)
      end

    with {:ok, records, page} <-
           KV.list(
             range: {prefix, upper},
             order: :desc,
             limit: limit,
             queue: true,
             timeout: @timeout
           ) do
      tasks = Enum.map(records, &Concord.Compression.decompress(&1.value))

      next =
        if page.has_more do
          last = List.last(tasks)
          {last["created_at"], last["task_id"]}
        end

      {:ok, tasks, next}
    end
  end

  defp write(session_id, comparisons, writes) do
    spec = %{
      compare: [{:exists, Store.meta_key(session_id), :==, true} | comparisons],
      success: writes,
      failure: []
    }

    case KV.txn(spec, timeout: @timeout) do
      {:ok, %{succeeded: true}} -> :ok
      {:ok, %{succeeded: false}} -> {:error, :conflict}
      {:error, _} -> {:error, :unknown_outcome}
    end
  end

  defp lookup_key(session_id, id), do: Store.value_key(session_id, "local_task_ids/" <> id)
  defp prefix(session_id), do: Store.value_key(session_id, "local_tasks/")
  defp task_key(session_id, created, id), do: prefix(session_id) <> created <> "/" <> id
end
