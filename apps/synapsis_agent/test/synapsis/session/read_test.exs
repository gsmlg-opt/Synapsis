defmodule Synapsis.Session.ReadTest do
  @moduledoc "ADR-006 B2: read-authority fallback to Concord when the process is down."
  use ExUnit.Case, async: false

  alias Synapsis.Session.{Read, Snapshot, Store, TitleStore}

  setup do
    assert Store.ensure_started() == :ok
    id = "read-" <> Integer.to_string(System.unique_integer([:positive]))
    on_exit(fn -> Store.delete_session(id) end)
    {:ok, id: id}
  end

  test "falls back to Concord's durable snapshot when no process is running", %{id: id} do
    refute Read.live?(id)

    meta = %{status: "idle", turn_count: 1}
    assert Store.commit_turn(id, 0, %{role: "user", parts: []}, meta) == :ok

    assert {:durable, %{meta: ^meta, turns: [%{role: "user"}]}} = Read.live_snapshot(id)
  end

  test "durable read uses the storage key while rehydration keeps the raw snapshot", %{id: id} do
    other = Ecto.UUID.generate()
    raw = %{"id" => other, "title" => "Stale"}
    assert :ok = Store.put_meta(other, %{id: other})
    assert {:ok, _} = TitleStore.manual(other, "Other session")
    assert :ok = Store.put_meta(id, raw)
    assert {:ok, _} = TitleStore.manual(id, "This session")
    on_exit(fn -> Enum.each([id, other], &Store.delete_session/1) end)

    assert {:ok, %{meta: ^raw, turns: []}} = Snapshot.rehydrate(id)
    assert {:durable, %{meta: %{id: ^id, title: "This session"} = meta}} = Read.live_snapshot(id)
    refute Map.has_key?(meta, "id")
    refute Map.has_key?(meta, "title")
  end

  test "returns :not_found when there is neither a process nor a snapshot", %{id: id} do
    refute Read.live?(id)
    assert {:error, :not_found} = Read.live_snapshot(id)
  end

  test "durable reads project the sidecar using the observed ID", %{id: id} do
    meta = %{"title" => "Original", "status" => "idle", "extra" => true}
    assert :ok = Store.commit_turn(id, 0, %{role: "user", parts: []}, meta)
    assert :ok = Synapsis.Session.Titles.initialize(id, "Renamed")

    assert {:durable, %{meta: %{title: "Renamed", title_source: "manual"} = projected}} =
             Read.live_snapshot(id)

    assert projected["extra"]
    assert {:ok, ^meta} = Store.get_meta(id)
  end
end
