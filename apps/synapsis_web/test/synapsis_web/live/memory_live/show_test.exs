defmodule SynapsisWeb.MemoryLive.ShowTest do
  use SynapsisWeb.ConnCase
  import SynapsisWeb.ReactFormHelpers

  alias Synapsis.Memory

  defp create_semantic_memory(attrs) do
    defaults = %{
      scope: "shared",
      scope_id: "",
      kind: "fact",
      title: "Test Memory Title",
      summary: "Test summary content for this memory",
      tags: ["test", "sample"],
      source: "human",
      importance: 0.8,
      confidence: 0.9,
      freshness: 1.0,
      contributed_by: "test_agent"
    }

    {:ok, memory} = Memory.store_semantic(Map.merge(defaults, attrs))
    memory
  end

  setup do
    Synapsis.DataCase.reset_memory_store()
    :ok
  end

  describe "show page" do
    test "mounts and renders memory details", %{conn: conn} do
      mem = create_semantic_memory(%{title: "Architecture Decision", kind: "decision"})
      {:ok, _view, html} = live(conn, ~p"/settings/memory/records/#{mem.id}")

      assert html =~ "Architecture Decision"
      # Kind, scope, source are rendered as badge text
      assert html =~ "decision" or html =~ "primary"
    end

    test "renders breadcrumb navigation", %{conn: conn} do
      mem = create_semantic_memory(%{title: "Breadcrumb Test"})
      {:ok, _view, html} = live(conn, ~p"/settings/memory/records/#{mem.id}")

      assert html =~ "Settings"
      assert html =~ "Memory"
      assert html =~ "Breadcrumb Test"
    end

    test "shows summary content", %{conn: conn} do
      mem = create_semantic_memory(%{summary: "This is the detailed summary"})
      {:ok, _view, html} = live(conn, ~p"/settings/memory/records/#{mem.id}")

      assert html =~ "This is the detailed summary"
    end

    test "shows tags", %{conn: conn} do
      mem = create_semantic_memory(%{tags: ["elixir", "architecture"]})
      {:ok, _view, html} = live(conn, ~p"/settings/memory/records/#{mem.id}")

      assert html =~ "elixir"
      assert html =~ "architecture"
    end

    test "shows metadata fields", %{conn: conn} do
      mem =
        create_semantic_memory(%{importance: 0.9, confidence: 0.85, contributed_by: "my_agent"})

      {:ok, _view, html} = live(conn, ~p"/settings/memory/records/#{mem.id}")

      assert html =~ "0.9"
      assert html =~ "0.85"
      assert html =~ "my_agent"
      assert html =~ "Importance"
      assert html =~ "Confidence"
    end

    test "redirects to index for invalid id", %{conn: conn} do
      fake_id = Ecto.UUID.generate()

      {:ok, conn} =
        live(conn, ~p"/settings/memory/records/#{fake_id}")
        |> follow_redirect(conn)

      assert html_response(conn, 200) =~ "Memory not found"
    end

    test "clicking edit enables edit mode", %{conn: conn} do
      mem = create_semantic_memory(%{})
      {:ok, view, _html} = live(conn, ~p"/settings/memory/records/#{mem.id}")

      refute has_element?(view, "#edit-memory-form")

      view |> element("[phx-click=\"edit\"]") |> render_click()

      assert has_element?(view, "#edit-memory-form")
    end

    test "cancel edit returns to view mode", %{conn: conn} do
      mem = create_semantic_memory(%{})
      {:ok, view, _html} = live(conn, ~p"/settings/memory/records/#{mem.id}")

      view |> element("[phx-click=\"edit\"]") |> render_click()
      assert has_element?(view, "#edit-memory-form")

      view |> element("[phx-click=\"cancel_edit\"]") |> render_click()
      refute has_element?(view, "#edit-memory-form")
    end

    test "external Save targets the React native form and reopening restores stored values", %{
      conn: conn
    } do
      mem = create_semantic_memory(%{title: "Saved title", summary: "Saved summary"})
      {:ok, view, _html} = live(conn, ~p"/settings/memory/records/#{mem.id}")
      render_hook(view, "edit", %{})

      assert has_element?(
               view,
               "button[type='submit'][form='edit-memory-form-controls']",
               "Save"
             )

      assert has_element?(view, "#edit-memory-form[phx-hook='DuskmoonReactForm']")

      render_hook(view, "cancel_edit", %{})
      render_hook(view, "edit", %{})

      [json] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#edit-memory-form")
        |> LazyHTML.attribute("data-initial-values")

      assert %{"title" => "Saved title", "summary" => "Saved summary"} =
               Formata.JSON.decode!(json)
    end

    test "saving edit updates memory", %{conn: conn} do
      mem = create_semantic_memory(%{title: "Original Title", summary: "Original summary"})
      {:ok, view, _html} = live(conn, ~p"/settings/memory/records/#{mem.id}")

      view |> element("[phx-click=\"edit\"]") |> render_click()

      view
      |> react_form_submit("edit-memory-form", %{
        "title" => "Updated Title",
        "summary" => "Updated summary",
        "kind" => "decision",
        "tags" => "tag1, tag2",
        "importance" => 0.7,
        "confidence" => 0.8
      })

      html = render(view)
      assert html =~ "Memory updated"
      assert html =~ "Updated Title"
      assert html =~ "Updated summary"
      assert {:ok, updated} = Synapsis.Memory.get_semantic(mem.id)
      assert updated.importance == 0.7
      assert updated.confidence == 0.8
      assert updated.tags == ["tag1", "tag2"]
    end

    test "archiving memory redirects to index", %{conn: conn} do
      mem = create_semantic_memory(%{title: "To Archive"})
      {:ok, view, _html} = live(conn, ~p"/settings/memory/records/#{mem.id}")

      {:ok, conn} =
        view
        |> element("[phx-click=\"archive\"]")
        |> render_click()
        |> follow_redirect(conn)

      assert html_response(conn, 200) =~ "Memory archived"
    end

    test "hides change history when no events", %{conn: conn} do
      mem = create_semantic_memory(%{})
      {:ok, _view, html} = live(conn, ~p"/settings/memory/records/#{mem.id}")

      refute html =~ "Change History"
    end

    test "shows evidence events when present", %{conn: conn} do
      mem = create_semantic_memory(%{evidence_event_ids: ["evt_abc12345", "evt_def67890"]})
      {:ok, _view, html} = live(conn, ~p"/settings/memory/records/#{mem.id}")

      assert html =~ "Evidence Events"
      assert html =~ "evt_abc1"
    end
  end
end
