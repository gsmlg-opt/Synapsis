defmodule Synapsis.SessionTitleProjectionTest do
  use ExUnit.Case, async: false
  alias Synapsis.Sessions
  alias Synapsis.Session.{Store, Titles}

  test "legacy metadata without embedded IDs can be read and listed by storage identity" do
    id = Ecto.UUID.generate()
    agent = "legacy-projection-#{System.unique_integer([:positive])}"
    raw = %{"agent" => agent, "title" => "Original", "status" => "idle"}
    assert :ok = Store.put_meta(id, raw)
    on_exit(fn -> Store.delete_session(id) end)

    assert {:ok, %{id: ^id, title: "Original", title_source: "legacy"}} =
             Synapsis.Sessions.get(id)

    assert :ok = Titles.initialize(id, "Renamed")

    assert {:ok, %{id: ^id, title: "Renamed"}} = Synapsis.Sessions.get(id)
    assert {:ok, [%{id: ^id, title: "Renamed"}]} = Synapsis.Sessions.list(agent)

    assert {:ok, [%{id: ^id, title: "Renamed"}], []} =
             Synapsis.Sessions.list_sidebar(agent, 20)

    assert {:ok, ^raw} = Store.get_meta(id)
  end

  test "sidebar, list and recent project canonical IDs for mixed metadata" do
    agent = "projection-#{Ecto.UUID.generate()}"
    other_agent = "projection-#{Ecto.UUID.generate()}"
    now = DateTime.utc_now()
    normal_id = persist_meta(%{agent: agent, title: "Current raw", updated_at: now}, :with_id)
    legacy_id = persist_meta(%{agent: agent, title: "Legacy raw", updated_at: now})
    other_id = persist_meta(%{"agent" => other_agent, "title" => "Other legacy"})

    assert {:ok, _} = Titles.manual(normal_id, "Current title")
    assert {:ok, _} = Titles.manual(legacy_id, "Legacy title")
    assert :ok = Store.set_archived(legacy_id, true)

    normal = %{id: normal_id, title: "Current title", updated_at: now}
    legacy = %{id: legacy_id, title: "Legacy title", updated_at: now}
    expected = MapSet.new([normal, legacy])

    assert {:ok, [active], [archived]} = Sessions.list_sidebar(agent, 20)
    assert Map.take(active, Map.keys(normal)) == normal
    assert Map.take(archived, Map.keys(legacy)) == legacy
    assert {:ok, listed} = Sessions.list(agent)
    assert session_fields(listed) == expected
    assert session_fields(Sessions.recent(agent: agent)) == expected

    assert {:ok, [%{id: ^other_id, title: "Other legacy", title_source: "legacy"}], []} =
             Sessions.list_sidebar(other_agent, 20)
  end

  test "an embedded ID cannot redirect a title lookup to another session" do
    agent = "projection-#{Ecto.UUID.generate()}"
    other_id = persist_meta(%{agent: "other", title: "Other raw"}, :with_id)
    meta = %{id: other_id, agent: agent, title: "Local raw"}
    id = persist_meta(meta)
    assert {:ok, _} = Titles.manual(other_id, "Other title")
    assert {:ok, _} = Titles.manual(id, "Local title")
    assert {:ok, before} = Store.value_snapshot(id, "meta")

    assert {:ok, %{id: ^id, title: "Local title"}} = Sessions.get(id)
    assert {:ok, [%{id: ^id, title: "Local title"}]} = Sessions.list(agent)
    assert [%{id: ^id, title: "Local title"}] = Sessions.recent(agent: agent)
    assert {:ok, [%{id: ^id, title: "Local title"}], []} = Sessions.list_sidebar(agent, 20)

    assert {:ok, ^meta} = Store.get_meta(id)
    assert {:ok, ^before} = Store.value_snapshot(id, "meta")

    assert {:ok, other_before} = Store.value_snapshot(other_id, "meta")
    assert {:ok, %{id: ^id, title: "Local title", debug: true}} = Sessions.update_debug(id, true)
    assert {:ok, %{id: ^other_id, debug: true}} = Store.get_meta(id)
    assert {:ok, ^other_before} = Store.value_snapshot(other_id, "meta")
  end

  test "list readers return an error when the real Turso connection is busy" do
    supervisor = start_supervised!(Task.Supervisor)

    Synapsis.DataCase.with_busy_turso(
      fn _release ->
        readers =
          Enum.map(
            [
              fn -> Sessions.list("main") end,
              fn -> Sessions.list_sidebar("main", 20) end,
              fn -> Sessions.recent() end
            ],
            &Task.Supervisor.async_nolink(supervisor, &1)
          )

        assert Task.await_many(readers, 7_000) == List.duplicate({:error, :timeout}, 3)
      end,
      8_000
    )
  end

  test "public durable, list, recent, status and export agree after stale raw metadata commit" do
    id = Ecto.UUID.generate()
    agent = "projection-#{System.unique_integer([:positive])}"

    session = %Synapsis.Session{
      id: id,
      agent: agent,
      title: "Legacy snapshot",
      provider: "anthropic",
      model: "fixture",
      inserted_at: DateTime.utc_now(),
      updated_at: DateTime.utc_now()
    }

    old = Synapsis.Session.to_meta(session)
    :ok = Store.put_meta(id, old)
    :ok = Titles.initialize(id, session.title)
    on_exit(fn -> Store.delete_session(id) end)
    assert {:ok, _} = Titles.manual(id, "Official title")
    :ok = Store.commit_turn(id, 0, %{id: Ecto.UUID.generate(), role: "user", parts: []}, old)
    assert {:ok, ^old} = Store.get_meta(id)
    assert {:ok, %{title: "Official title"}} = Synapsis.Sessions.get(id)
    assert {:ok, [%{title: "Official title"}]} = Synapsis.Sessions.list(agent)
    assert [%{title: "Official title"}] = Synapsis.Sessions.recent(agent: agent)

    assert {:durable, %{meta: %{title: "Official title"}}} =
             Synapsis.Session.Read.live_snapshot(id)

    assert {:ok, %{session: %{title: "Official title"}}} =
             Synapsis.SessionStatus.read(%{}, %{session_id: id, agent_id: agent})

    assert {:ok, json} = Synapsis.Sessions.export(id)

    assert %{"session" => %{"title" => "Official title", "title_source" => "manual"}} =
             Formata.JSON.decode!(json)

    refute json =~ "generation_id"
  end

  for count <- [0, 500] do
    @count count
    test "imported #{@count}-message history retains its protected title in one publication" do
      messages =
        List.duplicate(
          %{role: "user", parts: [%{type: "text", content: "Historical input"}]},
          @count
        )

      json =
        Formata.JSON.encode!(%{
          session: %{title: "Imported work", provider: "anthropic", model: "fixture"},
          messages: messages
        })

      {:ok, before} = Concord.Turso.revision()
      assert {:ok, session} = Synapsis.Session.Sharing.import_session(json)
      on_exit(fn -> Store.delete_session(session.id) end)
      assert {:ok, after_import} = Concord.Turso.revision()
      assert after_import == before + 1
      assert session.title == "[Imported] Imported work"
      assert session.title_source == "legacy"
      assert session.title_auto_attempted
      assert :not_found = Synapsis.Session.TitleStore.snapshot(session.id)

      assert {:error, :legacy} =
               Titles.claim(session.id, %{event_id: Ecto.UUID.generate(), turn_index: 0})

      assert {:ok, export} = Synapsis.Sessions.export(session.id)

      assert %{"session" => %{"title" => "[Imported] Imported work", "title_source" => "legacy"}} =
               Formata.JSON.decode!(export)
    end
  end

  defp persist_meta(meta, identity \\ :as_given) do
    id = Ecto.UUID.generate()
    meta = if identity == :with_id, do: Map.put(meta, :id, id), else: meta
    assert :ok = Store.put_meta(id, meta)
    on_exit(fn -> Store.delete_session(id) end)
    id
  end

  defp session_fields(sessions) do
    MapSet.new(sessions, &Map.take(&1, [:id, :title, :updated_at]))
  end
end
