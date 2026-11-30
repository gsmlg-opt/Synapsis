defmodule SynapsisWeb.ToolSettingsLive.BuiltIn do
  use SynapsisWeb, :live_view

  import SynapsisWeb.ToolSettingsLive.Components

  alias Synapsis.Agent.Tools.DisplayCatalog
  alias SynapsisWeb.ToolSettingsLive.BuiltInTool

  @impl true
  def mount(_params, _session, socket) do
    tools = Enum.map(DisplayCatalog.list(), &built_in_entry/1)
    groups = tool_groups(tools, &{&1.section in ~w(tavily_search firecrawl_search), &1.label})
    {web, other} = Enum.split_with(groups, fn {key, _, _} -> key == :web end)

    {:ok,
     assign(socket,
       tools: Map.new(tools, &{&1.name, &1}),
       groups: web ++ other,
       total: length(tools)
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    query = if is_binary(params["q"]), do: params["q"], else: ""
    needle = query |> String.trim() |> String.downcase()

    visible =
      for {key, label, tools} <- socket.assigns.groups,
          matches = filter_tools(tools, key, label, needle),
          matches != [],
          do: {key, label, matches}

    count = Enum.sum(for {_, _, tools} <- visible, do: length(tools))
    tool = socket.assigns.tools[params["name"]]
    title = if tool, do: "#{tool.label} · Built-in tools", else: "Built-in tools"

    socket =
      assign(socket, query: query, visible: visible, count: count, tool: tool, page_title: title)

    if params["name"] && is_nil(tool) do
      {:noreply,
       socket
       |> put_flash(:error, "Built-in tool not found")
       |> push_navigate(to: built_in_index_path(query), replace: true)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("filter", %{"q" => query}, socket) when is_binary(query) do
    path =
      case socket.assigns.tool do
        nil -> built_in_index_path(query)
        tool -> built_in_tool_path(tool.name, query)
      end

    {:noreply, push_patch(socket, to: path, replace: true)}
  end

  def handle_event("open_tool", %{"name" => name}, socket) do
    case socket.assigns.tools[name] do
      nil ->
        {:noreply, put_flash(socket, :error, "Built-in tool not found")}

      tool ->
        {:noreply, push_patch(socket, to: built_in_tool_path(tool.name, socket.assigns.query))}
    end
  end

  def handle_event("close_tool", _, %{assigns: %{tool: nil}} = socket), do: {:noreply, socket}

  def handle_event("close_tool", _, socket) do
    {:noreply, push_patch(socket, to: built_in_index_path(socket.assigns.query), replace: true)}
  end

  defp filter_tools(tools, key, label, needle) do
    if matches?([to_string(key), label], needle) do
      tools
    else
      Enum.filter(tools, &matches?([&1.name, &1.label, &1.description], needle))
    end
  end

  defp matches?(values, needle),
    do: Enum.any?(values, &String.contains?(String.downcase(&1), needle))

  @impl true
  def render(assigns) do
    ~H"""
    <.tool_settings_layout section={:built_in}>
      <div class="flex flex-wrap items-baseline justify-between gap-2">
        <h2 class="text-xl font-bold">Built-in tools</h2>
        <span aria-live="polite" class="text-sm text-on-surface-variant">
          {if @query == "", do: "#{@total} tools", else: "#{@count} of #{@total} tools"}
        </span>
      </div>
      <p class="mt-1 text-sm text-on-surface-variant">Settings apply to every agent on this host.</p>

      <.dm_form
        for={%{}}
        id="built-in-tool-filter"
        role="search"
        class="mt-3"
        phx-change="filter"
        phx-submit="filter"
      >
        <.dm_input
          type="search"
          id="built-in-tool-query"
          name="q"
          label="Search built-in tools"
          label_class="sr-only"
          placeholder="Name, category, or description"
          autocomplete="off"
          phx-debounce="150"
          value={@query}
        />
      </.dm_form>

      <div :if={@visible == []} class="py-8 text-center">
        <p class="font-medium">No matching tools</p>
        <.dm_link patch={built_in_index_path()} replace class="mt-2 inline-block text-sm text-primary">
          Clear search
        </.dm_link>
      </div>
      <section
        :for={{category, label, tools} <- @visible}
        aria-labelledby={"built-in-group-#{category}"}
        class="mt-5"
      >
        <h3 id={"built-in-group-#{category}"} class="mb-1 text-sm font-semibold">{label}</h3>
        <ul class="divide-y divide-outline-variant border-y border-outline-variant">
          <li :for={tool <- tools}>
            <button
              type="button"
              phx-click="open_tool"
              phx-value-name={tool.name}
              aria-haspopup="dialog"
              aria-label={
                if tool.section,
                  do: "Configure #{tool.label}",
                  else: "View information for #{tool.name}"
              }
              data-tool-name={tool.name}
              class="group flex w-full cursor-pointer items-center gap-3 rounded-sm px-2 py-2 text-left hover:bg-surface-container-high focus-visible:outline-2 focus-visible:outline-primary"
            >
              <span class="grid min-w-0 flex-1 gap-1 sm:grid-cols-[minmax(0,0.9fr)_minmax(0,1.35fr)] sm:items-center sm:gap-4">
                <span class="min-w-0">
                  <span class={[
                    "block break-all text-sm font-medium",
                    tool.label == tool.name && "font-mono"
                  ]}>
                    {tool.label}
                  </span>
                  <code
                    :if={tool.label != tool.name}
                    class="block break-all text-xs text-on-surface-variant"
                  >
                    {tool.name}
                  </code>
                </span>
                <span class="line-clamp-2 text-sm text-on-surface-variant">{tool.description}</span>
              </span>
              <.dm_mdi
                name={if tool.section, do: "cog-outline", else: "information-outline"}
                class="size-4 shrink-0 text-on-surface-variant group-hover:text-primary"
                aria-hidden="true"
              />
            </button>
          </li>
        </ul>
      </section>
      <.live_component
        :if={@tool}
        module={BuiltInTool}
        id={"built-in-editor-#{@tool.name}"}
        tool={@tool}
        return_path={built_in_index_path(@query)}
      />
    </.tool_settings_layout>
    """
  end
end
