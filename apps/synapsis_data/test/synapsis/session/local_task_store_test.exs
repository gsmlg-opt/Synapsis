defmodule Synapsis.Session.LocalTaskStoreTest do
  use Synapsis.DataCase, async: false

  alias Synapsis.Session.{LocalTaskStore, PendingInputStore, Store}

  setup do
    session = Ecto.UUID.generate()
    :ok = Store.put_meta(session, %{id: session})
    on_exit(fn -> Store.delete_session(session) end)
    %{session: session}
  end

  test "history is newest first, preserves timestamp ties and reports the next page", %{
    session: session
  } do
    tasks = for n <- 1..12, do: task(div(n, 2))
    for entry <- Enum.reverse(tasks), do: assert(:ok = LocalTaskStore.reserve(session, entry))

    ordered = Enum.sort_by(tasks, &{&1["created_at"], &1["task_id"]}, :desc)
    assert {:ok, page, true} = LocalTaskStore.recent(session, 10)
    assert page == Enum.take(ordered, 10)
    assert {:ok, ^ordered, false} = LocalTaskStore.recent(session, 12)
    assert {:ok, first, cursor} = LocalTaskStore.page(session, 5)
    assert :ok = LocalTaskStore.reserve(session, task(20))
    assert {:ok, second, cursor} = LocalTaskStore.page(session, 5, cursor)
    assert {:ok, third, nil} = LocalTaskStore.page(session, 5, cursor)
    assert first ++ second ++ third == ordered
    oldest = List.last(ordered)
    assert {:ok, ^oldest} = LocalTaskStore.fetch(session, oldest["task_id"])
  end

  test "duplicate reservations and stale writes cannot replace the original task", %{
    session: session
  } do
    initial = task(1)
    id = initial["task_id"]
    assert :ok = LocalTaskStore.reserve(session, initial)
    assert {:error, :conflict} = LocalTaskStore.reserve(session, %{task(2) | "task_id" => id})

    complete =
      Map.merge(initial, %{"status" => "completed", "summary" => String.duplicate("结", 1365)})

    assert :ok = LocalTaskStore.update(session, initial, complete)

    assert {:error, :conflict} =
             LocalTaskStore.update(session, initial, %{
               initial
               | "status" => "failed"
             })

    assert {:ok, ^complete} = LocalTaskStore.fetch(session, id)
    assert {:ok, [^complete], false} = LocalTaskStore.recent(session, 10)
    assert :ok = Store.delete_session(session)
    assert {:error, :conflict} = LocalTaskStore.reserve(session, initial)
    assert {:error, :not_found} = LocalTaskStore.fetch(session, id)
  end

  test "a short concurrent store write does not make recent tasks unavailable", %{
    session: session
  } do
    entry = task(1)
    assert :ok = LocalTaskStore.reserve(session, entry)

    with_busy_turso(fn release ->
      read = Task.async(fn -> LocalTaskStore.recent(session, 10) end)
      assert Task.yield(read, 50) == nil
      release.()
      assert {:ok, [^entry], false} = Task.await(read, 1_000)
    end)
  end

  test "pending pages skip reservations and track only confirmed turn IDs and undelivered results",
       %{session: session} do
    agent = Ecto.UUID.generate()
    initial = Map.put(task(1), "agent_id", agent)
    id = initial["task_id"]
    assert :ok = LocalTaskStore.reserve(session, initial)
    unconfirmed = Map.merge(initial, %{"thread_id" => "thread", "status" => "unknown_outcome"})
    assert :ok = LocalTaskStore.update(session, initial, unconfirmed)
    assert [] = pending(session)

    active = active_task(2, agent)
    other_id = active["task_id"]
    assert :ok = LocalTaskStore.reserve(session, active)
    assert [{^session, ^other_id, ^agent}] = pending(session)
    complete = Map.put(active, "status", "completed")
    assert :ok = LocalTaskStore.update(session, active, complete)
    assert {:error, :conflict} = LocalTaskStore.update(session, active, active)
    assert [{^session, ^other_id, ^agent}] = pending(session)
    assert {:ok, input} = admit(session, other_id)
    assert [{^session, ^other_id, ^agent}] = pending(session)
    assert {:ok, 0, _} = consume(session, input)
    assert [] = pending(session)
    assert {:ok, ^unconfirmed} = LocalTaskStore.fetch(session, id)
    assert {:ok, ^complete} = LocalTaskStore.fetch(session, other_id)
  end

  test "an uncertainty notice cannot retire the pending turn or its later answer", %{
    session: session
  } do
    agent = Ecto.UUID.generate()
    task = Map.put(active_task(1, agent), "status", "unknown_outcome")
    id = task["task_id"]
    assert :ok = LocalTaskStore.reserve(session, task)
    assert {:ok, notice} = admit(session, id)
    assert {:ok, 0, _} = consume(session, notice)
    assert [{^session, ^id, ^agent}] = pending(session)
    final = Map.merge(task, %{"status" => "completed", "resolved" => true})
    assert :ok = LocalTaskStore.update(session, task, final)
    assert {:ok, answer} = admit(session, id <> "/result")
    assert {:ok, 0, _} = consume(session, notice)
    assert [{^session, ^id, ^agent}] = pending(session)
    assert {:ok, 1, _} = consume(session, answer)
    assert [] = pending(session)
  end

  test "keyset paging and session deletion cover active and queued tasks without touching other sessions",
       %{session: session} do
    other = Ecto.UUID.generate()
    on_exit(fn -> Store.delete_session(other) end)
    :ok = Store.put_meta(other, %{id: other})
    agent = Ecto.UUID.generate()
    tasks = for n <- 1..15, do: active_task(n, agent)
    for task <- tasks, do: assert(:ok = LocalTaskStore.reserve(session, task))
    task = hd(tasks)
    final = Map.put(task, "status", "interrupted")
    assert :ok = LocalTaskStore.update(session, task, final)
    assert :ok = LocalTaskStore.reserve(other, task)

    assert Enum.sort(pending(session)) ==
             Enum.sort(for t <- tasks, do: {session, t["task_id"], agent})

    assert :ok = Store.delete_session(session)
    assert {:error, :conflict} = LocalTaskStore.update(session, task, final)
    assert [] = pending(session)
    assert pending(other) == [{other, task["task_id"], agent}]
  end

  test "checking an older turn enrolls only the unchanged live receipt", %{session: session} do
    agent = Ecto.UUID.generate()
    active = active_task(1, agent)
    id = active["task_id"]
    created = active["created_at"]
    assert :ok = Store.put_value(session, "local_task_ids/" <> id, created)
    assert :ok = Store.put_value(session, "local_tasks/#{created}/#{id}", active)
    assert [] = pending(session)
    assert :ok = LocalTaskStore.track_pending(session, active)
    assert [{^session, ^id, ^agent}] = pending(session)
    assert {:error, :conflict} = LocalTaskStore.track_pending(session, active)

    final = Map.put(active, "status", "completed")
    assert :ok = LocalTaskStore.update(session, active, final)
    assert {:ok, answer} = admit(session, id)
    assert {:ok, 0, _} = consume(session, answer)
    assert {:error, :conflict} = LocalTaskStore.track_pending(session, active)
    assert :ok = LocalTaskStore.track_pending(session, final)
    assert [] = pending(session)
  end

  defp active_task(n, agent) do
    Map.merge(task(n), %{
      "agent_id" => agent,
      "thread_id" => "thread",
      "turn_id" => "turn",
      "status" => "running"
    })
  end

  defp pending(session, cursor \\ nil) do
    assert {:ok, refs, next} = LocalTaskStore.pending_page(cursor, 3)
    assert length(refs) <= 3
    rest = if next, do: pending(session, next), else: []
    Enum.filter(refs, &(elem(&1, 0) == session)) ++ rest
  end

  defp admit(session, id),
    do: PendingInputStore.append_assistant(session, "Answer", "#{session}/#{id}/announce")

  defp consume(session, input),
    do:
      PendingInputStore.complete_assistant(session, input.id, %{id: input.id, role: "assistant"})

  defp task(second) do
    %{
      "task_id" => Ecto.UUID.generate(),
      "status" => "starting",
      "created_at" =>
        DateTime.add(~U[2026-01-01 00:00:00.000000Z], second) |> DateTime.to_iso8601()
    }
  end
end
