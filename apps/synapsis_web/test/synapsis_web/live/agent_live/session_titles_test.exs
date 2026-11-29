defmodule SynapsisWeb.AgentLive.SessionTitlesTest do
  use SynapsisWeb.ConnCase
  alias Synapsis.Session.{Store, Titles}

  test "agent list events update two windows and reject older title revisions", %{conn: conn} do
    id = Ecto.UUID.generate()

    session = %Synapsis.Session{
      id: id,
      title: "Original title",
      agent: "main",
      provider: "anthropic",
      model: "test",
      inserted_at: DateTime.utc_now(),
      updated_at: DateTime.utc_now()
    }

    :ok = Store.put_meta(id, Synapsis.Session.to_meta(session))
    :ok = Titles.initialize(id, session.title)
    on_exit(fn -> Store.delete_session(id) end)
    {:ok, first, _} = live(conn, "/agent/agents/main/sessions")
    {:ok, second, _} = live(build_conn(), "/agent/agents/main/sessions")
    assert render(first) =~ "Original title"
    assert render(second) =~ "Original title"
    assert {:ok, state} = Titles.manual(id, "Shared latest title")
    assert render(first) =~ "Shared latest title"
    assert render(second) =~ "Shared latest title"

    Phoenix.PubSub.broadcast(
      Synapsis.PubSub,
      "agent:main:sessions",
      {"session_title_updated",
       %{
         session_id: id,
         title: "Stale title",
         title_source: "auto",
         title_revision: state.title_revision - 1
       }}
    )

    refute render(first) =~ "Stale title"
    refute render(second) =~ "Stale title"
  end

  test "old high-revision events cannot name a reused session ID", %{conn: conn} do
    id = Ecto.UUID.generate()

    session = %Synapsis.Session{
      id: id,
      title: "Old identity",
      agent: "main",
      provider: "anthropic",
      model: "test",
      inserted_at: DateTime.utc_now(),
      updated_at: DateTime.utc_now()
    }

    :ok = Store.put_meta(id, Synapsis.Session.to_meta(session))
    :ok = Titles.initialize(id, session.title)
    {:ok, old} = Titles.project(Synapsis.Session.to_meta(session))
    :ok = Store.delete_session(id)
    current = %{session | title: "New identity"}
    :ok = Store.put_meta(id, Synapsis.Session.to_meta(current))
    :ok = Titles.initialize(id, current.title)
    on_exit(fn -> Store.delete_session(id) end)
    {:ok, view, _} = live(conn, "/agent/agents/main/sessions")
    assert render(view) =~ "New identity"

    Phoenix.PubSub.broadcast(
      Synapsis.PubSub,
      "agent:main:sessions",
      {"session_title_updated",
       %{
         session_id: id,
         title: "Obsolete identity title",
         title_source: "manual",
         title_revision: 99_999,
         title_incarnation: old.title_incarnation
       }}
    )

    refute render(view) =~ "Obsolete identity title"
    assert render(view) =~ "New identity"
  end
end
