defmodule Synapsis.SessionStatusTest do
  use ExUnit.Case, async: false
  alias Synapsis.Session.{Store, TitleStore}
  alias Synapsis.SessionStatus

  setup do
    :ok = Store.ensure_started()
    id = Ecto.UUID.generate()
    :ok = Store.put_meta(id, %{id: id, title: "Stored 世界", agent: "archive", status: "idle"})
    on_exit(fn -> Store.delete_session(id) end)
    %{id: id, context: %{session_id: id, agent_id: "main"}}
  end

  test "durable metadata reads without a Worker or turns", ctx do
    assert {:ok, result} = SessionStatus.read(%{}, ctx.context)
    assert result.source == "durable"
    assert result.session.id == ctx.id
    assert result.session.title == "Stored 世界"
    assert result.session.status == "idle"
    assert result.session.provider == nil

    assert Enum.sort(Map.keys(result.session)) ==
             ~w(agent id inserted_at model provider status title updated_at)a

    assert byte_size(Formata.JSON.encode!(result)) <= 65_536
  end

  test "explicit target reads exact persisted metadata", ctx do
    id = Ecto.UUID.generate()
    :ok = Store.put_meta(id, %{id: id, title: "Target"})
    on_exit(fn -> Store.delete_session(id) end)

    assert {:ok, %{session: %{id: ^id, title: "Target"}}} =
             SessionStatus.read(%{"session_id" => id, "source" => "durable"}, ctx.context)
  end

  test "legacy metadata uses the requested id and rejects a conflicting embedded id", ctx do
    id = ctx.id
    assert :ok = Store.put_meta(id, %{title: "Legacy"})
    assert {:ok, _} = TitleStore.manual(id, "Formal")
    assert {:ok, %{session: %{id: ^id, title: "Formal"}}} = SessionStatus.read(%{}, ctx.context)

    assert :ok = Store.put_meta(id, %{id: Ecto.UUID.generate(), title: "Foreign"})
    assert {:error, :malformed_metadata} = SessionStatus.read(%{}, ctx.context)
  end

  test "shared public projection normalizes DateTime and ISO8601 timestamps", ctx do
    assert {:ok, row} =
             SessionStatus.project(
               %{
                 "id" => ctx.id,
                 "inserted_at" => ~U[2026-10-26 01:00:00Z],
                 "updated_at" => "2026-10-26T09:00:00+08:00"
               },
               ctx.id
             )

    assert row.inserted_at == "2026-10-26T01:00:00Z"
    assert row.updated_at == "2026-10-26T01:00:00Z"
  end

  test "absent durable session stays explicit", ctx do
    assert {:error, :not_found} =
             SessionStatus.read(%{"session_id" => Ecto.UUID.generate()}, ctx.context)
  end

  test "expired deadline returns timeout", ctx do
    assert {:error, :timeout} =
             SessionStatus.read(%{}, ctx.context,
               deadline: System.monotonic_time(:millisecond) - 1
             )
  end

  test "the title lookup uses the budget remaining after contended metadata", ctx do
    assert {:ok, _} = TitleStore.manual(ctx.id, "Formal")
    owner = self()
    token = make_ref()
    meta_key = Store.meta_key(ctx.id)
    title_key = Store.value_key(ctx.id, "title")
    assert Code.ensure_loaded?(Concord.KV)
    assert Code.ensure_loaded?(Concord.Turso)

    request =
      Task.async(fn ->
        receive do
          {:start, ^token, deadline} -> SessionStatus.read(%{}, ctx.context, deadline: deadline)
        end
      end)

    :erlang.trace_pattern({Concord.Turso, :get, 2}, true, [:local])
    :erlang.trace_pattern({Concord.KV, :get, 2}, true, [:local])
    :erlang.trace(request.pid, true, [:call, :set_on_spawn, {:tracer, owner}])

    try do
      Synapsis.DataCase.with_busy_turso(fn release ->
        started = System.monotonic_time(:millisecond)
        send(request.pid, {:start, token, started + 1_500})

        assert_receive {:trace, reader, :call, {Concord.Turso, :get, [^meta_key, meta_opts]}},
                       1_000

        refute_receive {:trace, ^reader, :call, {Concord.KV, :get, [^title_key, _opts]}}, 150

        release.()

        assert_receive {:trace, ^reader, :call, {Concord.KV, :get, [^title_key, title_opts]}},
                       1_000

        assert title_opts[:timeout] in 1..(meta_opts[:timeout] - 100)

        assert {:ok, %{session: %{title: "Formal"}}} = Task.await(request, 1_000)
        assert System.monotonic_time(:millisecond) - started < 1_500
      end)
    after
      :erlang.trace_pattern({Concord.Turso, :get, 2}, false, [:local])
      :erlang.trace_pattern({Concord.KV, :get, 2}, false, [:local])
    end
  end
end
