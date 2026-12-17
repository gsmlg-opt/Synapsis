defmodule SynapsisWeb.DataGrid do
  @moduledoc false
  use Phoenix.Component

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :data, :list, required: true
  attr :row_id, :any, required: true
  attr :page_size, :integer, default: 25
  attr :selection_event, :string, default: nil

  attr :selected_ids, :list,
    default: nil,
    doc: "LiveView-controlled selection for the current query"

  slot :col, required: true do
    attr :label, :string, required: true
    attr :class, :string
    attr :searchable, :boolean
    attr :search_value, :any
    attr :value_type, :string
    attr :filter_options, :list
    attr :width, :integer
  end

  def data_grid(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook="SynapsisDataGrid"
      data-grid-label={@label}
      data-grid-page-size={@page_size}
      data-grid-selection-event={@selection_event}
      data-grid-selected-ids={@selected_ids && JSON.encode!(@selected_ids)}
      class="w-full min-w-0"
    >
      <div id={@id <> "-mount"} data-grid-mount phx-update="ignore"></div>
      <div hidden inert data-grid-source>
        <div data-grid-columns>
          <span
            :for={col <- @col}
            data-label={col.label}
            data-searchable={to_string(Map.get(col, :searchable, true))}
            data-value-type={col[:value_type]}
            data-filter-options={col[:filter_options] && JSON.encode!(col.filter_options)}
            data-width={col[:width]}
            data-class={col[:class]}
          />
        </div>
        <div :for={row <- @data} :key={@row_id.(row)} data-grid-row={@row_id.(row)}>
          <span
            :for={col <- @col}
            data-label={col.label}
            data-search-value={col[:search_value] && col.search_value.(row)}
          >
            {cell_markup(render_slot(col, row))}
          </span>
        </div>
      </div>
    </div>
    """
  end

  # Put escaped HEEx markup in text nodes so LiveView can diff the source without
  # mounting a second set of controls or hooks outside the grid.
  defp cell_markup(rendered) do
    rendered |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()
  end
end
