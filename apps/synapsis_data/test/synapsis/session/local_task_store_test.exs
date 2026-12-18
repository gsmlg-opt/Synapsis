defmodule Synapsis.Session.LocalTaskStoreTest do
  use Synapsis.DataCase, async: false

  alias Synapsis.Session.{LocalTaskStore, Store}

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

  defp task(second) do
    %{
      "task_id" => Ecto.UUID.generate(),
      "status" => "starting",
      "created_at" =>
        DateTime.add(~U[2026-01-01 00:00:00.000000Z], second) |> DateTime.to_iso8601()
    }
  end
end
