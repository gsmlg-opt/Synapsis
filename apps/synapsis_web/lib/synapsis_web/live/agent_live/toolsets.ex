defmodule SynapsisWeb.AgentLive.Toolsets do
  @moduledoc "Manages named toolsets from the Agent and Settings pages."
  use SynapsisWeb, :live_view
  use SynapsisWeb.ReactFormEvents

  import SynapsisWeb.AgentLive.Components

  alias Synapsis.{Toolset, Toolsets}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Synapsis.PubSub, "tool_registry")
    end

    {:ok,
     assign(socket,
       page_title: "Toolsets",
       toolset: nil,
       toolsets: [],
       selected_tool_names: [],
       available_tools: [],
       mcp_sources: [],
       selected_source: "built-in",
       selection_revision: 0
     )}
  end

  @impl true
  def handle_info({:tool_registry_changed, _payload}, socket) do
    {:noreply, socket}
  end

  def handle_info({:mcp_source_catalog_changed, _payload}, socket) do
    {:noreply, assign_tool_catalog(socket)}
  end

  @impl true
  def handle_params(params, uri, socket) do
    settings? = String.starts_with?(URI.parse(uri).path, "/settings/tools")

    socket =
      socket
      |> assign(:settings?, settings?)
      |> assign_common()
      |> apply_action(socket.assigns.live_action, params)
      |> assign_tool_catalog()

    {:noreply, socket}
  end

  @impl true
  def handle_event("refresh_mcp_tools", _params, socket),
    do: {:noreply, assign_tool_catalog(socket)}

  def handle_event("save_toolset", %{"toolset" => attrs} = params, socket) do
    tool_names =
      selected_tool_names(
        params,
        socket.assigns.selected_tool_names,
        socket.assigns.toolset.tool_contract_version
      )

    attrs =
      attrs
      |> Map.put("tool_names", tool_names)
      |> Map.put("tool_contract_version", socket.assigns.toolset.tool_contract_version)

    result =
      case socket.assigns.live_action do
        :new -> Toolsets.create(attrs)
        :edit -> Toolsets.update(socket.assigns.toolset, attrs)
        _ -> {:error, :unsupported_action}
      end

    case result do
      {:ok, %Toolset{}} ->
        {:noreply,
         socket
         |> put_flash(:info, "Toolset saved")
         |> push_navigate(to: toolsets_path(socket.assigns.settings?))}

      {:error, :protected} ->
        {:noreply, put_flash(socket, :error, "Built-in toolsets cannot be changed")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to save toolset")}
    end
  end

  def handle_event("change_toolset_form", params, socket) do
    toolset_attrs = Map.get(params, "toolset", %{})

    selected_tool_names =
      selected_tool_names(
        params,
        socket.assigns.selected_tool_names,
        socket.assigns.toolset.tool_contract_version
      )

    {:noreply,
     assign(socket,
       toolset: preview_toolset(socket.assigns.toolset, toolset_attrs),
       selected_tool_names: selected_tool_names
     )}
  end

  def handle_event("select_tool_source", %{"source" => source}, socket) do
    source =
      socket.assigns.mcp_sources
      |> tool_source_options()
      |> Enum.find_value("built-in", fn {value, _label} ->
        if value == source, do: value
      end)

    {:noreply, assign(socket, :selected_source, source)}
  end

  def handle_event(
        event,
        _params,
        %{assigns: %{toolset: %Toolset{tool_contract_version: 0}}} = socket
      )
      when event in ["select_all_tools", "select_tool_group"],
      do: {:noreply, socket}

  def handle_event("select_all_tools", _params, socket) do
    tool_names =
      socket.assigns.available_tools
      |> tools_for_source(socket.assigns.selected_source)
      |> Enum.map(& &1.name)

    {:noreply, toggle_tool_selection(socket, tool_names)}
  end

  def handle_event("select_tool_group", %{"category" => category}, socket) do
    tool_names =
      socket.assigns.available_tools
      |> tools_for_source(socket.assigns.selected_source)
      |> Enum.filter(&(to_string(&1.category) == category))
      |> Enum.map(& &1.name)

    {:noreply, toggle_tool_selection(socket, tool_names)}
  end

  def handle_event("delete_toolset", %{"id" => id}, socket) do
    with %Toolset{} = toolset <- Toolsets.get(id),
         {:ok, _} <- Toolsets.delete(toolset) do
      {:noreply, socket |> assign_common() |> put_flash(:info, "Toolset removed")}
    else
      {:error, :protected} ->
        {:noreply, put_flash(socket, :error, "Built-in toolsets cannot be removed")}

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.toolsets_layout settings?={@settings?}>
      <div>
        <div class="flex items-center justify-between mb-6">
          <div>
            <h1 :if={!@settings?} class="text-2xl font-bold">Toolsets</h1>
            <h2 :if={@settings?} class="text-xl font-bold">Toolsets</h2>
            <p class="text-sm text-on-surface-variant">
              Combine predefined and MCP tools for agents.
            </p>
          </div>
          <.dm_link :if={@live_action == :index} navigate={new_toolset_path(@settings?)}>
            <.dm_btn variant="primary" size="sm">
              <.dm_icon name="ui:add" class="w-4 h-4" /> New Toolset
            </.dm_btn>
          </.dm_link>
        </div>

        <div :if={@live_action in [:new, :edit]} class="mb-4 flex flex-wrap items-center gap-3">
          <.dm_btn type="button" phx-click="refresh_mcp_tools" size="sm">
            Refresh local MCP catalog
          </.dm_btn>
          <.dm_link navigate={~p"/settings/mcp"}>Configure MCP servers in Settings</.dm_link>
        </div>

        <.toolset_form
          :if={@live_action in [:new, :edit]}
          toolset={@toolset}
          available_tools={@available_tools}
          selected_tool_names={@selected_tool_names}
          mcp_sources={@mcp_sources}
          mcp_source_names={@mcp_source_names}
          selected_source={@selected_source}
          selection_revision={@selection_revision}
          settings?={@settings?}
          draft={react_form_draft(assigns, "toolset-form")}
        />

        <div :if={@live_action == :index && @toolsets != []} class="overflow-x-auto">
          <.data_grid id="toolsets-table" label="Toolsets" data={@toolsets} row_id={& &1.id}>
            <:col :let={toolset} label="Name">
              <span class="font-semibold break-words">{toolset.name}</span>
              <.dm_badge :if={toolset.is_builtin} variant="primary" size="sm">built-in</.dm_badge>
              <p
                :if={toolset.description not in [nil, ""]}
                class="text-xs text-on-surface-variant break-words"
              >
                {toolset.description}
              </p>
            </:col>
            <:col :let={toolset} label="Version" class="whitespace-nowrap">
              {if toolset.tool_contract_version == 1, do: "Native v1", else: "Legacy v0"}
            </:col>
            <:col :let={toolset} label="Tools" class="tabular-nums">
              {length(Enum.uniq(toolset.tool_names || []))}
            </:col>
            <:col :let={toolset} label="Actions" searchable={false}>
              <div class="flex items-center gap-1">
                <.dm_tooltip
                  :let={attrs}
                  id={"edit-toolset-#{toolset.id}"}
                  content="Edit"
                  position="bottom"
                >
                  <.dm_btn
                    {attrs}
                    id={"edit-toolset-action-#{toolset.id}"}
                    navigate={edit_toolset_path(@settings?, toolset.id)}
                    variant="ghost"
                    shape="circle"
                    size="sm"
                    aria-label={"Edit toolset #{toolset.name}"}
                  >
                    <.dm_icon name="ui:edit" class="w-4 h-4" />
                  </.dm_btn>
                </.dm_tooltip>
                <.dm_tooltip
                  :let={attrs}
                  id={"remove-toolset-#{toolset.id}"}
                  content="Remove"
                  position="bottom"
                >
                  <.dm_btn
                    {attrs}
                    id={"remove-toolset-action-#{toolset.id}"}
                    type="button"
                    variant="ghost"
                    shape="circle"
                    size="sm"
                    class="text-error"
                    aria-label={"Remove toolset #{toolset.name}"}
                    phx-click="delete_toolset"
                    phx-value-id={toolset.id}
                    confirm={"Remove toolset #{toolset.name}?"}
                  >
                    <.dm_icon name="ui:trash" class="w-4 h-4" />
                  </.dm_btn>
                </.dm_tooltip>
              </div>
            </:col>
          </.data_grid>
        </div>

        <.empty_state
          :if={@live_action == :index && @toolsets == []}
          icon="ui:tool"
          title="No toolsets"
          description="Create a toolset to assign tools to agents."
        />
      </div>
    </.toolsets_layout>
    """
  end

  attr :settings?, :boolean, required: true
  slot :inner_block, required: true

  defp toolsets_layout(%{settings?: true} = assigns) do
    ~H"""
    <SynapsisWeb.ToolSettingsLive.Components.tool_settings_layout section={:toolsets}>
      {render_slot(@inner_block)}
    </SynapsisWeb.ToolSettingsLive.Components.tool_settings_layout>
    """
  end

  defp toolsets_layout(assigns) do
    ~H"""
    <.agent_shell>{render_slot(@inner_block)}</.agent_shell>
    """
  end

  defp toolsets_path(true), do: ~p"/settings/tools"
  defp toolsets_path(false), do: ~p"/agent/toolsets"
  defp new_toolset_path(true), do: ~p"/settings/tools/new"
  defp new_toolset_path(false), do: ~p"/agent/toolsets/new"
  defp edit_toolset_path(true, id), do: ~p"/settings/tools/#{id}/edit"
  defp edit_toolset_path(false, id), do: ~p"/agent/toolsets/#{id}/edit"

  attr :toolset, :map, required: true
  attr :available_tools, :list, required: true
  attr :selected_tool_names, :list, required: true
  attr :mcp_sources, :list, required: true
  attr :mcp_source_names, :map, required: true
  attr :selected_source, :string, required: true
  attr :selection_revision, :integer, required: true
  attr :settings?, :boolean, required: true
  attr :draft, :map, default: nil

  defp toolset_form(assigns) do
    selected_names = Enum.uniq(assigns.selected_tool_names)
    selected_set = MapSet.new(selected_names)
    available_names = Enum.map(assigns.available_tools, & &1.name)
    legacy? = assigns.toolset.tool_contract_version == 0

    unavailable_names =
      if legacy?, do: [], else: Enum.reject(selected_names, &(&1 in available_names))

    source_options = tool_source_options(assigns.mcp_sources)
    source_tools = tools_for_source(assigns.available_tools, assigns.selected_source)
    source_names = Enum.map(source_tools, & &1.name)
    tool_groups = SynapsisWeb.ToolSettingsLive.Components.tool_groups(source_tools)
    selected_source_label = source_label(assigns.selected_source, assigns.mcp_sources)

    selected_groups =
      for {category, _label, tools} <- tool_groups,
          all_tools_selected?(Enum.map(tools, & &1.name), selected_set),
          do: category

    assigns =
      assigns
      |> assign(:legacy?, legacy?)
      |> assign(:legacy_names, if(legacy?, do: selected_names, else: []))
      |> assign(
        :draft,
        if(assigns.draft, do: Map.put(assigns.draft, "tool_names", assigns.selected_tool_names))
      )
      |> assign(:unavailable_names, unavailable_names)
      |> assign(:source_options, source_options)
      |> assign(:source_tools, source_tools)
      |> assign(
        :off_source_names,
        if(legacy?,
          do: [],
          else: Enum.reject(selected_names, &(&1 in source_names or &1 in unavailable_names))
        )
      )
      |> assign(:tool_groups, tool_groups)
      |> assign(:selected_groups, selected_groups)
      |> assign(:source_all_selected?, all_tools_selected?(source_names, selected_set))
      |> assign(:selected_source_label, selected_source_label)

    ~H"""
    <.dm_card variant="bordered" class="mb-6">
      <:title>{if @toolset.id, do: "Edit Toolset", else: "New Toolset"}</:title>
      <p :if={@toolset.tool_contract_version == 0} class="mb-4 text-sm text-warning">
        Legacy selection · contract v0. Explicit migration required before native runtime use.
        Saving metadata keeps the saved selection and version. Native tools below are a read-only
        preview; create a new native Toolset to select them explicitly.
        <.dm_link navigate={new_toolset_path(@settings?)}>New native Toolset</.dm_link>
      </p>
      <p :if={@toolset.tool_contract_version == 1} class="mb-4 text-sm text-on-surface-variant">
        Native contract v1. This catalog describes supported tools; it does not establish runtime
        readiness or grant permission. Saved unavailable selections remain removable.
      </p>

      <.react_form
        for={%{}}
        as={:toolset}
        id="toolset-form"
        values={toolset_form_values(@toolset, @selected_tool_names)}
        draft={@draft}
        structure={[
          @selected_source,
          @available_tools,
          Enum.map(@mcp_sources, &Map.take(&1, [:id, :name, :enabled, :status, :tool_count])),
          @source_all_selected?,
          @selected_groups,
          @selection_revision
        ]}
        phx-submit="save_toolset"
        phx-change="change_toolset_form"
        class="space-y-4"
      >
        <%!-- # WORKAROUND(upstream): duskmoon-dev/phoenix-duskmoon-ui#191 - preserve required and textarea layout attributes. --%>
        <.dm_input type="text" name="toolset[name]" value={@toolset.name} required label="Name" />
        <.dm_textarea
          name="toolset[description]"
          value={@toolset.description}
          rows={2}
          label="Description"
          resize="none"
        />

        <input
          :for={name <- @off_source_names}
          type="checkbox"
          name="tool_names[]"
          value={name}
          hidden
          checked
        />
        <section
          :if={@legacy?}
          data-tool-category="legacy-selection"
          class="rounded-lg border border-warning/50 bg-surface-container-high p-3"
        >
          <h3 class="text-sm font-semibold mb-2">Saved legacy selection</h3>
          <p class="text-xs text-on-surface-variant mb-3">
            Uncheck a saved name to remove all its occurrences. Other saved names keep their order
            and duplicates, including names also shown in the native preview.
          </p>
          <div class="grid grid-cols-1 md:grid-cols-2 gap-2">
            <label
              :for={name <- @legacy_names}
              class="flex items-start gap-2 rounded border border-warning/50 bg-surface p-2 text-sm"
            >
              <input type="checkbox" name="tool_names[]" value={name} checked />
              <span class="font-mono text-xs break-all">{tool_label(name, @mcp_source_names)}</span>
            </label>
          </div>
          <p :if={@legacy_names == []} class="text-xs text-on-surface-variant">
            No saved legacy names.
          </p>
        </section>
        <div data-testid={if @legacy?, do: "native-catalog-preview", else: "native-catalog"}>
          <p :if={@legacy?} class="text-sm font-medium mb-3">Native catalog · read-only preview</p>
          <div class="mb-3">
            <div class="mb-2 text-sm font-medium">Tool source</div>
            <div class="flex flex-wrap gap-2" data-testid="tool-source-selector">
              <.dm_btn
                :for={{source, label} <- @source_options}
                type="button"
                variant={if(@selected_source == source, do: "primary", else: "ghost")}
                size="sm"
                phx-click="select_tool_source"
                phx-value-source={source}
              >
                {label}
              </.dm_btn>
            </div>
          </div>

          <div class="mb-2 flex items-center justify-between gap-3">
            <div>
              <div class="text-sm font-medium">Tools</div>
              <div class="text-xs text-on-surface-variant">{@selected_source_label}</div>
            </div>
            <.dm_btn
              :if={!@legacy?}
              type="button"
              variant="ghost"
              size="xs"
              disabled={@source_tools == []}
              phx-click="select_all_tools"
            >
              {if @source_all_selected?,
                do: "Deselect all from source",
                else: "Select all from source"}
            </.dm_btn>
          </div>
          <div class="space-y-4">
            <div
              :if={@source_tools == []}
              class="rounded-lg border border-outline-variant bg-surface-container-high p-4 text-sm text-on-surface-variant"
            >
              No tools are present in the local MCP snapshot.
            </div>

            <section
              :for={{category, label, tools} <- @tool_groups}
              data-tool-category={category}
              class="rounded-lg border border-outline-variant bg-surface-container-high p-3"
            >
              <div class="mb-3 flex items-center justify-between gap-3">
                <div>
                  <h3 class="text-sm font-semibold">{label}</h3>
                  <span class="text-xs text-on-surface-variant">{length(tools)} tools</span>
                </div>
                <.dm_btn
                  :if={!@legacy?}
                  type="button"
                  variant="ghost"
                  size="xs"
                  phx-click="select_tool_group"
                  phx-value-category={category}
                >
                  {if category in @selected_groups, do: "Deselect all", else: "Select all"}
                </.dm_btn>
              </div>
              <div class="grid grid-cols-1 md:grid-cols-2 gap-2">
                <label
                  :for={tool <- tools}
                  class="flex items-start gap-2 rounded border border-outline-variant bg-surface p-2 text-sm"
                >
                  <input
                    :if={!@legacy?}
                    type="checkbox"
                    name="tool_names[]"
                    value={tool.name}
                    checked={tool.name in @selected_tool_names}
                  />
                  <span class="min-w-0">
                    <span class="font-mono text-xs break-all">
                      {tool_label(tool.name, @mcp_source_names)}
                    </span>
                    <span class="block text-xs text-on-surface-variant truncate">
                      {tool.description}
                    </span>
                  </span>
                </label>
              </div>
            </section>

            <section
              :if={@unavailable_names != []}
              data-tool-category="unavailable"
              class="rounded-lg border border-warning/50 bg-surface-container-high p-3"
            >
              <div class="mb-3 flex items-center justify-between gap-3">
                <h3 class="text-sm font-semibold">Unavailable</h3>
                <span class="text-xs text-warning">{length(@unavailable_names)} tools</span>
              </div>
              <div class="grid grid-cols-1 md:grid-cols-2 gap-2">
                <label
                  :for={name <- @unavailable_names}
                  class="flex items-start gap-2 rounded border border-warning/50 bg-surface p-2 text-sm"
                >
                  <input type="checkbox" name="tool_names[]" value={name} checked />
                  <span class="min-w-0">
                    <span class="font-mono text-xs">{tool_label(name, @mcp_source_names)}</span>
                    <span class="block text-xs text-warning">Unavailable</span>
                  </span>
                </label>
              </div>
            </section>
          </div>
        </div>

        <:actions>
          <.dm_link navigate={toolsets_path(@settings?)}>
            <.dm_btn type="button" variant="ghost">Cancel</.dm_btn>
          </.dm_link>
          <.dm_btn type="submit" variant="primary">Save Toolset</.dm_btn>
        </:actions>
      </.react_form>
    </.dm_card>
    """
  end

  defp assign_common(socket) do
    assign(socket,
      toolsets: Toolsets.list()
    )
  end

  defp assign_tool_catalog(socket) do
    {mcp_tools, sources} = native_mcp_catalog()
    tools = Synapsis.Agent.Tools.DisplayCatalog.list() ++ mcp_tools
    known_sources = ["built-in" | Enum.map(sources, & &1.id)]

    selected_source =
      if socket.assigns.selected_source in known_sources,
        do: socket.assigns.selected_source,
        else: initial_tool_source(socket.assigns.selected_tool_names, known_sources)

    assign(socket,
      available_tools: tools,
      mcp_sources: sources,
      mcp_source_names: Map.new(sources, &{&1.id, &1.name}),
      selected_source: selected_source
    )
  end

  defp native_mcp_catalog do
    Toolsets.list_mcp_sources()
    |> Enum.map(fn source ->
      snapshot =
        if Synapsis.MCPConfigs.runtime_available?(source),
          do: Synapsis.MCP.runtime_snapshot(source.id),
          else: {:error, :disabled}

      {tools, status} =
        case snapshot do
          {:ok, %{source_id: id, tools: tools}} when id == source.id ->
            {Enum.map(tools, fn tool ->
               %{
                 name: "mcp::#{source.id}::#{tool.raw_name}",
                 description: tool.description || "",
                 category: mcp_tool_category(tool.raw_name),
                 source: source.id
               }
             end), :available}

          _ ->
            {[], if(source.enabled, do: :unavailable, else: :disabled)}
        end

      {tools, source |> Map.put(:status, status) |> Map.put(:tool_count, length(tools))}
    end)
    |> Enum.unzip()
    |> then(fn {tools, sources} -> {List.flatten(tools), sources} end)
  end

  defp apply_action(socket, :index, _params) do
    assign(socket,
      page_title: "Toolsets",
      toolset: nil,
      selected_tool_names: [],
      selected_source: "built-in"
    )
  end

  defp apply_action(socket, :new, _params) do
    assign(socket,
      page_title: "New Toolset",
      toolset: %Toolset{tool_names: [], tool_contract_version: 1},
      selected_tool_names: [],
      selected_source: "built-in"
    )
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    case Toolsets.get(id) do
      %Toolset{} = toolset ->
        assign(socket,
          page_title: "Edit Toolset",
          toolset: toolset,
          selected_tool_names: toolset.tool_names || [],
          selected_source: nil
        )

      nil ->
        socket
        |> put_flash(:error, "Toolset not found")
        |> push_navigate(to: toolsets_path(socket.assigns.settings?))
    end
  end

  defp toolset_form_values(toolset, tool_names) do
    %{
      "toolset" => %{"name" => toolset.name || "", "description" => toolset.description || ""},
      "tool_names" => tool_names
    }
  end

  defp selected_tool_names(params, existing, version) do
    submitted =
      params
      |> Map.get("tool_names", [])
      |> List.wrap()
      |> active_tool_names()

    # Native checkboxes submit DOM order and coalesce duplicates. Selection is
    # per name, so retain the saved order and every occurrence still selected.
    retained = Enum.filter(existing, &(&1 in submitted))
    additions = Enum.reject(submitted, &(&1 in existing))
    if version == 0, do: retained, else: retained ++ additions
  end

  defp preview_toolset(%Toolset{} = toolset, attrs) do
    %{
      toolset
      | name: Map.get(attrs, "name", toolset.name),
        description: Map.get(attrs, "description", toolset.description)
    }
  end

  defp toggle_tool_selection(socket, []), do: socket

  defp toggle_tool_selection(socket, tool_names) do
    existing = active_tool_names(socket.assigns.selected_tool_names)
    selected_set = MapSet.new(existing)

    selected_tool_names =
      if all_tools_selected?(tool_names, selected_set) do
        target_set = MapSet.new(tool_names)
        Enum.reject(existing, &MapSet.member?(target_set, &1))
      else
        existing ++ Enum.reject(Enum.uniq(tool_names), &MapSet.member?(selected_set, &1))
      end

    socket
    |> assign(
      selected_tool_names: selected_tool_names,
      selection_revision: socket.assigns.selection_revision + 1
    )
    |> reset_react_form(
      "toolset-form",
      toolset_form_values(socket.assigns.toolset, selected_tool_names)
    )
  end

  defp all_tools_selected?(tool_names, selected_set),
    do: tool_names != [] and Enum.all?(tool_names, &MapSet.member?(selected_set, &1))

  defp active_tool_names(tool_names) do
    Enum.reject(tool_names, &(&1 in [nil, ""]))
  end

  defp tools_for_source(tools, source) do
    Enum.filter(tools, &(&1.source == source))
  end

  defp tool_source_options(mcp_sources) do
    configured =
      Enum.map(mcp_sources, fn source ->
        {source.id, "MCP: #{source.name} · #{source.tool_count} tools · #{source.status}"}
      end)

    [{"built-in", "Built in"} | Enum.sort_by(configured, &elem(&1, 1))]
  end

  defp source_label("built-in", _mcp_sources), do: "Built-in tools"

  defp source_label(source, mcp_sources) do
    case Enum.find(mcp_sources, &(&1.id == source)) do
      nil -> "MCP source: #{source}"
      mcp -> "MCP source: #{mcp.name}"
    end
  end

  defp tool_label("mcp::" <> qualified = name, source_names) do
    case String.split(qualified, "::", parts: 2) do
      [id, raw_name] when id != "" and raw_name != "" ->
        case Map.fetch(source_names, id) do
          {:ok, source_name} -> "mcp::#{source_name}::#{raw_name}"
          :error -> raw_name
        end

      _ ->
        name
    end
  end

  defp tool_label(name, _source_names), do: name

  defp initial_tool_source(tool_names, known_sources) do
    Enum.find_value(tool_names, "built-in", fn
      "mcp::" <> rest ->
        source = rest |> String.split("::", parts: 2) |> List.first()
        if source in known_sources, do: source

      _ ->
        nil
    end)
  end

  defp mcp_tool_category(raw_name) do
    case String.split(raw_name, "::", parts: 2) do
      [namespace, name] when namespace != "" and name != "" -> "mcp:#{namespace}"
      _ -> :uncategorized
    end
  end
end
