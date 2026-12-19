defmodule Synapsis.Session.LocalTaskStore do
  @moduledoc """
  Session-owned receipts for direct Codex and Sigma tasks. The UUID lookup and
  newest-first history are installed together before a turn can be submitted.
  The pending index holds only the three IDs needed for unattended recovery.
  Deleting the session removes all three, and late updates cannot recreate them.
  """

  alias Concord.Turso, as: KV
  alias Synapsis.Session.Store

  @timeout 5_000
  @pending "coord/local_task_pending/"
  @terminal ~w(completed interrupted failed)

  def reserve(session_id, %{"task_id" => id, "created_at" => created} = task) do
    lookup = lookup_key(session_id, id)
    key = task_key(session_id, created, id)

    writes = [
      {:put, lookup, created, %{}},
      {:put, key, task, %{}}
    ]

    write(session_id, [{:exists, lookup, :==, false}], writes ++ pending_ops(session_id, task))
  end

  def update(
        session_id,
        %{"task_id" => id, "created_at" => created} = previous,
        %{"task_id" => id, "created_at" => created} = task
      ) do
    key = task_key(session_id, created, id)
    writes = [{:put, key, task, %{}} | pending_ops(session_id, task)]
    write(session_id, [{:value, key, :==, previous}], writes)
  end

  @doc "Enroll an unresolved pre-index turn when its original chat checks it."
  def track_pending(session, %{"task_id" => id, "created_at" => created} = task) do
    case pending_ops(session, task) do
      [{:put, key, _, _}] = ops ->
        # A late check must not reinstate a turn after its result was saved.
        write(
          session,
          [
            {:value, task_key(session, created, id), :==, task},
            {:exists, key, :==, false}
          ],
          ops
        )

      _ ->
        :ok
    end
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

  @doc "Page pending {session_id, task_id, agent_id} references without reading any chat history."
  def pending_page(cursor \\ nil, limit \\ 24) when limit in 1..100 do
    upper = if cursor, do: @pending <> cursor, else: @pending <> "\u{10FFFF}"

    with {:ok, records, page} <-
           KV.list(
             range: {@pending, upper},
             order: :desc,
             limit: limit,
             queue: true,
             timeout: @timeout
           ) do
      refs = Enum.map(records, &Concord.Compression.decompress(&1.value))
      next = if page.has_more, do: String.replace_prefix(page.last_key, @pending, "")
      {:ok, refs, next}
    end
  end

  # An earlier unknown-outcome notice has a separate identity from the answer.
  def announcement_id(%{"resolved" => true, "status" => state} = task) when state in @terminal,
    do: task["task_id"] <> "/result"

  def announcement_id(task), do: task["task_id"]

  # The admission receipt alone is not enough. Remove the delivery marker
  # in the same transaction as the assistant message and its consumed receipt.
  @doc false
  def completion_ops(session, delivery_id) when is_binary(delivery_id) do
    case String.split(delivery_id, "/", parts: 3) do
      [^session, <<_::binary-size(36)>>, suffix] when suffix in ["announce", "result/announce"] ->
        [{:delete, {:key, @pending <> delivery_id}, %{}}]

      _ ->
        []
    end
  end

  def completion_ops(_, _), do: []

  @doc false
  def delete_pending_op(session), do: {:delete, {:prefix, @pending <> session <> "/"}, %{}}

  defp pending_ops(session, %{"task_id" => id, "agent_id" => agent} = task)
       when is_binary(agent) and agent != "" do
    ref = {session, id, agent}
    turn = @pending <> session <> "/" <> id

    case task do
      %{"status" => state} when state in @terminal ->
        delivery = @pending <> session <> "/" <> announcement_id(task) <> "/announce"
        [{:delete, {:key, turn}, %{}}, {:put, delivery, ref, %{}}]

      %{"status" => state, "thread_id" => thread, "turn_id" => turn_id}
      when state in ["running", "recovery_required", "unknown_outcome"] and
             is_binary(thread) and thread != "" and is_binary(turn_id) and turn_id != "" ->
        [{:put, turn, ref, %{}}]

      _ ->
        []
    end
  end

  defp pending_ops(_, _), do: []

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
