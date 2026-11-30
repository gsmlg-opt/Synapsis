defmodule SynapsisWeb.ConnCase do
  @moduledoc "Test case for LiveView tests."
  use ExUnit.CaseTemplate
  import ExUnit.Assertions

  using do
    quote do
      @endpoint SynapsisServer.Endpoint

      use SynapsisWeb, :verified_routes

      import Plug.Conn
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest
      import SynapsisWeb.ConnCase
    end
  end

  setup tags do
    Synapsis.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  def assert_unique_form_ids(html) when is_binary(html) do
    form_ids =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("form[id]")
      |> LazyHTML.attribute("id")

    assert form_ids == Enum.uniq(form_ids),
           "expected rendered form ids to be unique, got: #{inspect(form_ids)}"
  end

  def grid_has_element?(view, id, selector, text \\ nil) do
    matches = view |> grid_markup(id) |> LazyHTML.query(selector)

    LazyHTML.to_tree(matches) != [] and
      (is_nil(text) or String.contains?(LazyHTML.text(matches), text))
  end

  def grid_click(view, id, selector) do
    matches = view |> grid_markup(id) |> LazyHTML.query(selector)
    assert [{_, attrs, _}] = LazyHTML.to_tree(matches)
    refute List.keymember?(attrs, "disabled", 0)
    assert {"phx-click", event} = List.keyfind(attrs, "phx-click", 0)
    params = for {"phx-value-" <> key, value} <- attrs, into: %{}, do: {key, value}
    Phoenix.LiveViewTest.render_click(view, event, params)
  end

  # LiveViewTest does not mount React. Reconstruct the same slot fragments the
  # grid hook hands to the cell renderer and query those fragments.
  defp grid_markup(view, id) do
    view
    |> Phoenix.LiveViewTest.render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("##{id} [data-grid-source]")
    |> LazyHTML.to_tree()
    |> Enum.map(fn {tag, attrs, children} ->
      {tag, attrs, Enum.map(children, &decode_grid_row/1)}
    end)
    |> LazyHTML.from_tree()
  end

  defp decode_grid_row({tag, attrs, cells}),
    do: {tag, attrs, Enum.map(cells, &decode_grid_cell/1)}

  defp decode_grid_row(text), do: text

  defp decode_grid_cell({tag, attrs, children}) do
    markup = children |> IO.iodata_to_binary() |> LazyHTML.from_fragment()
    {tag, attrs, LazyHTML.to_tree(markup)}
  end

  defp decode_grid_cell(text), do: text
end
