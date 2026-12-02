defmodule Synapsis.Session.TitleStoreTest do
  use ExUnit.Case, async: false
  alias Synapsis.Session.{Store, TitleStore}

  setup do
    :ok = Store.ensure_started()
    id = Ecto.UUID.generate()
    meta = %{id: id, agent: "main", title: nil, status: "idle"}
    :ok = Store.put_meta(id, meta)
    on_exit(fn -> Store.delete_session(id) end)
    %{id: id, meta: meta}
  end

  defp claim(id) do
    event_id = Ecto.UUID.generate()

    :ok =
      Store.commit_turn(id, 0, %{id: event_id, role: "user"}, %{id: id, title: nil, agent: "main"})

    TitleStore.claim(id, Ecto.UUID.generate(), %{event_id: event_id, turn_index: 0})
  end

  test "late raw turn snapshot preserves authoritative manual title and raw CAS semantics", %{
    id: id,
    meta: old
  } do
    :ok = TitleStore.initialize(id, TitleStore.new(nil))
    {:ok, manual} = TitleStore.manual(id, "Chosen")
    :ok = Store.commit_turn(id, 0, %{role: "user"}, old)
    assert {:ok, ^old} = Store.get_meta(id)
    assert {:ok, %{title: "Chosen", title_revision: revision}} = TitleStore.project(old)
    assert revision == manual.title_revision
    assert {:ok, %{value: raw, revision: revision}} = Store.value_snapshot(id, "meta")
    assert raw == old

    assert :ok =
             Store.put_value_if_revision(id, "meta", Map.put(old, :status, "streaming"), revision)
  end

  test "keyed projections preserve the exact ID-free value and its CAS revision", %{id: id} do
    raw = %{"agent" => "main", "title" => "Before rename", "opaque" => {:extra, <<0, 255>>}}
    :ok = Store.put_meta(id, raw)
    assert {:ok, %{value: ^raw, revision: revision} = before} = Store.value_snapshot(id, "meta")
    assert {:ok, _} = TitleStore.manual(id, "Official")
    assert {:ok, listed} = Store.list_metas(with_ids: true)
    assert {^id, ^raw} = List.keyfind(listed, id, 0)
    assert {:ok, %{id: ^id, title: "Official"} = projected} = TitleStore.project(id, raw)
    assert {:ok, [^projected]} = TitleStore.project_many([{id, raw}])
    refute Map.has_key?(projected, "title")
    assert {:ok, ^raw} = Store.get_meta(id)
    assert {:ok, ^before} = Store.value_snapshot(id, "meta")

    assert {:ok, %{succeeded: true}} =
             Concord.Turso.txn(%{
               compare: [
                 {:value, Store.meta_key(id), :==, raw},
                 {:mod_revision, Store.meta_key(id), :==, revision}
               ],
               success: [{:put, Store.meta_key(id), Map.put(raw, "status", "idle"), %{}}],
               failure: []
             })

    assert {:error, :conflict} = Store.put_value_if_revision(id, "meta", raw, revision)
    assert :ok = Store.commit_turn(id, 0, %{role: "user"}, raw)
    assert {:ok, ^raw} = Store.get_meta(id)
    assert {:ok, ^projected} = TitleStore.project(id, raw)
  end

  test "an unreadable sidecar fails both projections", %{id: id, meta: meta} do
    :ok = Store.put_value(id, "title", :invalid_record)
    assert {:error, :invalid_record} = TitleStore.project(id, meta)
    assert {:error, :invalid_record} = TitleStore.project_many([{id, meta}])
  end

  test "a rejected batch read preserves the storage error", %{id: id, meta: meta} do
    previous = Application.fetch_env(:concord, :max_batch_size)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:concord, :max_batch_size, value)
        :error -> Application.delete_env(:concord, :max_batch_size)
      end
    end)

    Application.put_env(:concord, :max_batch_size, 0)
    assert {:error, :batch_too_large} = TitleStore.project_many([{id, meta}])
  end

  test "claim is durable and repeated events cannot claim twice", %{id: id} do
    :ok = TitleStore.initialize(id, TitleStore.new(nil))
    assert {:ok, %{auto_attempted: true}} = claim(id)
    assert {:error, :ineligible} = claim(id)
  end

  test "observed storage ID projects a title over metadata without an embedded ID", %{id: id} do
    raw = %{"title" => "Old title", "extra" => %{"retained" => true}}
    :ok = Store.put_meta(id, raw)
    :ok = TitleStore.initialize(id, TitleStore.new("Official title"))

    assert {:ok, %{"extra" => %{"retained" => true}, title: "Official title"}} =
             TitleStore.project(id, raw)

    assert {:ok, [%{id: ^id, title: "Official title"}]} =
             TitleStore.project_many([{id, raw}])

    assert {:ok, ^raw} = Store.get_meta(id)
    assert {:ok, %{value: ^raw}} = Store.value_snapshot(id, "meta")
  end

  test "manual rename fences pending result, including confirming same text", %{id: id} do
    :ok = TitleStore.initialize(id, TitleStore.new(nil))
    {:ok, pending} = claim(id)
    assert {:ok, manual} = TitleStore.manual(id, "same")
    assert {:error, :stale} = TitleStore.finish(id, pending, {:ok, "auto"})
    assert {:ok, confirmed} = TitleStore.manual(id, "same")
    assert confirmed.title_revision == manual.title_revision + 1
    assert confirmed.title_source == "manual"
  end

  test "ordinary message append allows pending title to complete", %{id: id, meta: meta} do
    :ok = TitleStore.initialize(id, TitleStore.new(nil))
    {:ok, pending} = claim(id)
    :ok = Store.commit_turn(id, 1, %{id: Ecto.UUID.generate(), role: "user"}, meta)

    assert {:ok, %{title: "Generated", title_source: "auto"}} =
             TitleStore.finish(id, pending, {:ok, "Generated"})

    assert {:ok, %{role: "user"}} = Store.get_turn(id, 1)
  end

  test "removed source rejects the result", %{id: id} do
    :ok = TitleStore.initialize(id, TitleStore.new(nil))
    {:ok, pending} = claim(id)
    Concord.Turso.delete(Store.turn_key(id, 0))
    assert {:error, :stale_source} = TitleStore.finish(id, pending, {:ok, "Generated"})
  end

  test "deletion and identity reuse cannot resurrect or accept old result", %{id: id, meta: meta} do
    :ok = TitleStore.initialize(id, TitleStore.new(nil))
    {:ok, pending} = claim(id)
    assert :ok = Store.delete_session(id)
    assert :not_found = TitleStore.snapshot(id)
    assert {:error, :stale} = TitleStore.finish(id, pending, {:ok, "Late"})
    assert {:error, :not_found} = TitleStore.initialize(id, TitleStore.new(nil))
    :ok = Store.put_meta(id, meta)
    :ok = TitleStore.initialize(id, TitleStore.new(nil))
    assert {:error, :stale} = TitleStore.finish(id, pending, {:ok, "Late"})
  end

  test "legacy reads retain old title and cannot claim", %{id: id, meta: meta} do
    assert {:ok, %{title_source: "legacy", title: nil}} = TitleStore.project(meta)
    assert {:error, :legacy} = claim(id)
    assert {:ok, %{title_source: "manual"}} = TitleStore.manual(id, "Legacy renamed")
  end

  test "idempotent initialization preserves manual and attempted state", %{id: id} do
    :ok = TitleStore.initialize(id, TitleStore.new("Explicit"))
    assert {:error, :conflict} = TitleStore.initialize(id, TitleStore.new(nil))
    assert {:ok, %{value: %{title: "Explicit", title_source: "manual"}}} = TitleStore.snapshot(id)
  end

  test "empty title sidecar is authoritative for single and batch reads", %{id: id, meta: meta} do
    stale = Map.put(meta, :title, "Old snapshot title")
    :ok = Store.put_meta(id, stale)
    :ok = TitleStore.initialize(id, TitleStore.new(nil))
    assert {:ok, %{title: nil}} = TitleStore.project(stale)
    assert {:ok, [%{title: nil}]} = TitleStore.project_many([stale])
    assert {:error, :invalid_input} = TitleStore.project(%{id: "invalid/id", title: "old"})
  end

  test "recovery leaves living owners alone and fences confirmed owner loss", %{id: id} do
    :ok = TitleStore.initialize(id, TitleStore.new(nil))
    parent = self()

    owner =
      spawn(fn ->
        {:ok, pending} = claim(id)
        send(parent, {:owned_title, pending})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:owned_title, pending}
    assert :ok = TitleStore.cancel_pending(id)
    assert {:ok, %{value: %{generation: %{status: "pending"}}}} = TitleStore.snapshot(id)
    monitor = Process.monitor(owner)
    send(owner, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}
    assert :ok = TitleStore.cancel_pending(id)

    assert {:ok, %{value: %{generation: %{status: "failed", reason: "owner_lost"}}}} =
             TitleStore.snapshot(id)

    assert {:error, :stale} = TitleStore.finish(id, pending, {:ok, "Late"})
  end

  test "manual intent retries an automatic commit racing its observed title", %{id: id} do
    :ok = TitleStore.initialize(id, TitleStore.new(nil))
    {:ok, pending} = claim(id)
    {:ok, meta} = Concord.KV.get(Store.meta_key(id), engine: :turso, metadata: true)
    observation = %{meta: meta, title: TitleStore.snapshot(id)}
    {:ok, _} = TitleStore.finish(id, pending, {:ok, "Automatic"})

    assert {:ok, %{title: "Human", title_source: "manual", title_revision: 3}} =
             TitleStore.manual(id, "Human", observation)
  end

  test "manual legacy initialization retries metadata edits and fences reused identity", %{
    id: id,
    meta: meta
  } do
    {:ok, raw} = Concord.KV.get(Store.meta_key(id), engine: :turso, metadata: true)
    observation = %{meta: raw, title: :not_found}
    :ok = Store.put_meta(id, Map.put(meta, :title, "Concurrent legacy edit"))

    assert {:ok, %{title: "Human", title_source: "manual"}} =
             TitleStore.manual(id, "Human", observation)

    {:ok, before_delete} = Concord.KV.get(Store.meta_key(id), engine: :turso, metadata: true)
    stale = %{meta: before_delete, title: TitleStore.snapshot(id)}
    :ok = Store.delete_session(id)
    :ok = Store.put_meta(id, meta)
    :ok = TitleStore.initialize(id, TitleStore.new(nil))
    assert {:error, :stale} = TitleStore.manual(id, "Old human request", stale)
    assert {:ok, %{value: %{title: nil, title_source: "provisional"}}} = TitleStore.snapshot(id)
  end

  test "deletion fence refuses fixed-ID initialization after scanning and permits it after cleanup",
       %{id: id, meta: meta} do
    parent = self()

    owner =
      spawn(fn ->
        lease = %{
          owner: :erlang.pid_to_list(self()) |> List.to_string(),
          epoch: :persistent_term.get({TitleStore, :owner_epoch}),
          token: Ecto.UUID.generate()
        }

        :ok = Concord.Turso.put(Store.deletion_key(id), lease)
        Concord.Turso.delete(Store.meta_key(id))
        {:ok, _scanned} = Concord.Turso.prefix_scan(Store.session_prefix(id))
        send(parent, :deletion_scan_complete)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :deletion_scan_complete
    assert {:error, :already_exists} = Store.initialize_session(id, meta, %{})
    assert {:error, :not_found} = TitleStore.initialize(id, TitleStore.new(nil))
    assert :not_found = TitleStore.snapshot(id)
    monitor = Process.monitor(owner)
    send(owner, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}
    assert :ok = Store.delete_session(id)
    assert {:error, :not_found} = Store.get_meta(id)
    assert :not_found = TitleStore.snapshot(id)
    assert :ok = Store.initialize_session(id, meta, %{})
    assert {:ok, %{value: %{auto_attempted: false}}} = TitleStore.snapshot(id)
  end
end
