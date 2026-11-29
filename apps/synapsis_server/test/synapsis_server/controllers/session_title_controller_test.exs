defmodule SynapsisServer.SessionTitleControllerTest do
  use SynapsisServer.ConnCase
  alias Synapsis.Session.{Store, Titles}

  setup do
    id = Ecto.UUID.generate()

    session = %Synapsis.Session{
      id: id,
      agent: "main",
      provider: "anthropic",
      model: "test",
      inserted_at: DateTime.utc_now(),
      updated_at: DateTime.utc_now()
    }

    :ok = Store.put_meta(id, Synapsis.Session.to_meta(session))
    :ok = Titles.initialize(id, nil)
    on_exit(fn -> Store.delete_session(id) end)
    %{id: id}
  end

  test "PATCH establishes manual title and GET exposes same official title", %{conn: conn, id: id} do
    conn = patch(conn, "/api/sessions/#{id}/title", %{title: "Manual title"})

    assert %{
             "data" => %{
               "title" => "Manual title",
               "title_source" => "manual",
               "title_revision" => 1
             }
           } = json_response(conn, 200)

    conn = get(recycle(conn), "/api/sessions/#{id}")

    assert %{"data" => %{"title" => "Manual title", "title_revision" => 1}} =
             json_response(conn, 200)
  end

  test "manual validation retains existing 500 grapheme boundary", %{conn: conn, id: id} do
    assert json_response(
             patch(conn, "/api/sessions/#{id}/title", %{title: String.duplicate("a", 501)}),
             422
           )

    assert json_response(
             patch(recycle(conn), "/api/sessions/#{id}/title", %{
               title: String.duplicate("a", 500)
             }),
             200
           )
  end
end
