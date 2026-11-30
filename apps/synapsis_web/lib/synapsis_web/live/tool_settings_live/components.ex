defmodule SynapsisWeb.ToolSettingsLive.Components do
  @moduledoc false
  use SynapsisWeb, :html

  @editors %{
    "web::fetch" => {"web_fetch", "Web Fetch"},
    "synapsis::web_search" => {"web_search", "Web Search"},
    "synapsis::browser" => {"browser", "Browser"},
    "synapsis::tavily_search" => {"tavily_search", "Tavily Search"},
    "synapsis::firecrawl_search" => {"firecrawl_search", "Firecrawl Search"}
  }

  def built_in_entry(tool) do
    {section, label} = Map.get(@editors, tool.name, {nil, tool.name})
    Map.merge(tool, %{section: section, label: label})
  end

  def built_in_settings_path(section) do
    name = Enum.find_value(@editors, fn {name, {key, _}} -> if key == section, do: name end)
    if name, do: built_in_tool_path(name), else: built_in_index_path()
  end

  def built_in_index_path(query \\ ""), do: ~p"/settings/tools/built-in?#{filter_params(query)}"

  def built_in_tool_path(name, query \\ ""),
    do: ~p"/settings/tools/built-in/#{name}?#{filter_params(query)}"

  defp filter_params(query) when is_binary(query) and query != "", do: %{q: query}
  defp filter_params(_), do: %{}

  @tool_categories [
    {:filesystem, "Files"},
    {:search, "Search"},
    {:execution, "Runtime"},
    {:web, "Web"},
    {:media, "Media"},
    {:planning, "Planning"},
    {:orchestration, "Orchestration"},
    {:interaction, "Interaction"},
    {:session, "Sessions"},
    {:memory, "Memory"},
    {:communication, "Communication"},
    {:workflow, "Workflow"},
    {:swarm, "Swarm"},
    {:uncategorized, "Other"}
  ]

  def tool_groups(tools, sort_by \\ & &1.name) do
    grouped = Enum.group_by(tools, & &1.category)

    namespace_categories =
      for "mcp:" <> namespace = category <- Enum.sort(Map.keys(grouped)),
          do: {category, namespace}

    for {category, label} <- namespace_categories ++ @tool_categories,
        category_tools = Map.get(grouped, category, []),
        category_tools != [] do
      {category, label, Enum.sort_by(category_tools, sort_by)}
    end
  end

  attr :section, :atom, required: true
  slot :inner_block, required: true

  def tool_settings_layout(assigns) do
    assigns =
      assign(assigns, :sections, [
        {:toolsets, "Toolset", ~p"/settings/tools"},
        {:built_in, "Built in", ~p"/settings/tools/built-in"},
        {:mcp, "MCP", ~p"/settings/mcp"}
      ])

    ~H"""
    <.settings_layout current_path={~p"/settings/tools"}>
      <div data-testid="tool-settings-layout">
        <.breadcrumb class="mb-3">
          <:crumb to={~p"/settings"}>Settings</:crumb>
          <:crumb>Tools</:crumb>
        </.breadcrumb>
        <h1 class="mb-6 text-2xl font-bold">Tools</h1>

        <div class="grid min-w-0 items-start gap-4 lg:grid-cols-[11rem_minmax(0,1fr)] lg:gap-6">
          <nav
            aria-label="Tool settings"
            class="grid grid-cols-3 overflow-hidden rounded-xl border border-outline-variant bg-surface-container divide-x divide-outline-variant lg:grid-cols-1 lg:divide-x-0 lg:divide-y"
          >
            <.dm_link
              :for={{section, label, path} <- @sections}
              navigate={path}
              aria-current={if(section == @section, do: "page")}
              class={[
                "block px-3 py-3 text-center text-sm font-medium hover:bg-surface-container-high lg:px-4 lg:text-left",
                section == @section &&
                  "bg-primary-container text-on-primary-container hover:bg-primary-container"
              ]}
            >
              {label}
            </.dm_link>
          </nav>

          <section class="min-w-0 rounded-xl border border-outline-variant bg-surface-container p-4 sm:p-6">
            {render_slot(@inner_block)}
          </section>
        </div>
      </div>
    </.settings_layout>
    """
  end
end
