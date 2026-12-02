defmodule Synapsis.SessionTitleProjectionTest do
  use ExUnit.Case, async: false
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
end
