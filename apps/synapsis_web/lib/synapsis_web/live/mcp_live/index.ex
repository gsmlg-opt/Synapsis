defmodule SynapsisWeb.MCPLive.Index do
  use SynapsisWeb, :live_view
  use SynapsisWeb.ReactFormEvents
  require Logger

  alias Synapsis.MCPConfigs

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Synapsis.PubSub, "tool_registry")
      Synapsis.Providers.subscribe()
      send(self(), :refresh_connected_catalog)
    end

    {:ok,
     assign(socket,
       servers: [],
       selected_ids: [],
       updating: false,
       tool_server: nil,
       page_title: "MCP Servers",
       custom_form: %{},
       show_form: false,
       show_import: false,
       modal_error: nil,
       source_providers: [],
       catalog_loading: false,
       catalog_errors: %{}
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, socket |> apply_action(socket.assigns.live_action, params) |> refresh_states()}
  end

  defp apply_action(socket, :new, _params) do
    socket
    |> reset_react_form("mcp-create-form")
    |> clear_flash(:error)
    |> assign(
      show_form: true,
      show_import: false,
      modal_error: nil,
      custom_form: %{"provider_id" => "", "transport" => "stdio"}
    )
  end

  defp apply_action(socket, :index, _params) do
    assign(socket, show_form: false)
  end

  @impl true
  def handle_event("refresh_catalog", _params, %{assigns: %{catalog_loading: true}} = socket),
    do: {:noreply, socket}

  def handle_event("refresh_catalog", _params, socket) do
    {:noreply,
     socket
     |> assign(catalog_loading: true, catalog_errors: %{})
     |> start_async(:mcp_catalog, fn -> Synapsis.MCPSelection.refresh() end)}
  end

  def handle_event("show_import", _params, socket) do
    socket =
      socket
      |> assign(show_import: true, show_form: false, modal_error: nil)
      |> clear_flash(:error)
      |> reset_react_form("mcp-import-form", %{"json" => ""})

    socket =
      if socket.assigns.live_action == :new,
        do: push_patch(socket, to: ~p"/settings/mcp"),
        else: socket

    {:noreply, socket}
  end

  def handle_event("hide_import", _params, socket) do
    {:noreply,
     socket
     |> reset_react_form("mcp-import-form")
     |> assign(show_import: false, modal_error: nil)
     |> clear_flash(:error)}
  end

  def handle_event("hide_create", _params, socket) do
    {:noreply,
     socket
     |> reset_react_form("mcp-create-form")
     |> assign(show_form: false, show_import: false, modal_error: nil)
     |> clear_flash(:error)
     |> push_patch(to: ~p"/settings/mcp")}
  end

  def handle_event("import_json", %{"json" => json}, socket) do
    case parse_mcp_json(json) do
      {:ok, servers} when map_size(servers) == 0 ->
        {:noreply, modal_error(socket, "No MCP servers found in JSON")}

      {:ok, servers} ->
        configured = MapSet.new(socket.assigns.servers, & &1.config.name)
        {imported, skipped} = import_mcp_servers(servers, configured)

        msg =
          case {imported, skipped} do
            {0, s} -> "No new servers imported (#{s} already configured)"
            {i, 0} -> "Imported #{i} MCP server(s)"
            {i, s} -> "Imported #{i} MCP server(s), skipped #{s} already configured"
          end

        {:noreply,
         socket
         |> refresh_states()
         |> assign(show_import: false, modal_error: nil)
         |> reset_react_form("mcp-import-form")
         |> put_flash(:info, msg)}

      {:error, reason} ->
        Logger.warning("mcp_import_invalid_json", reason: inspect(reason))
        {:noreply, modal_error(socket, "Invalid JSON format")}
    end
  end

  def handle_event("change_custom_config", params, socket) do
    form = Map.merge(socket.assigns.custom_form, Map.drop(params, ["_target"]))

    socket =
      if form_value(form, "provider_id") != form_value(socket.assigns.custom_form, "provider_id") do
        form = Map.put(form, "url", "")

        socket
        |> assign(custom_form: form, modal_error: nil)
        |> reset_react_form("mcp-create-form", form)
      else
        assign(socket, custom_form: form)
      end

    {:noreply, socket}
  end

  def handle_event("create_config", %{"provider_id" => provider_id} = params, socket)
      when is_binary(provider_id) and provider_id != "" do
    case Synapsis.Backplane.select_mcp_provider(provider_id, params["name"], params["url"]) do
      {:ok, config} ->
        {:noreply,
         socket
         |> refresh_renamed_server(config)
         |> refresh_states()
         |> assign(show_form: false, modal_error: nil)
         |> reset_react_form("mcp-create-form")
         |> put_flash(:info, "MCP server added")
         |> push_patch(to: ~p"/settings/mcp")}

      {:error, :invalid_mcp_name} ->
        {:noreply, modal_error(socket, "Enter an MCP name of up to 255 characters")}

      {:error, :mcp_name_taken} ->
        {:noreply, modal_error(socket, "Name already taken")}

      {:error, _} ->
        {:noreply, modal_error(socket, "Provider connection is unavailable")}
    end
  end

  def handle_event("create_config", params, socket) do
    transport = params["transport"] || "stdio"

    attrs = %{
      name: params["name"],
      transport: transport,
      command: command_for_transport(transport, params),
      url: url_for_transport(transport, params),
      args: args_for_transport(transport, params),
      env: env_for_transport(transport, params),
      headers: headers_for_transport(transport, params),
      enabled: params["enabled"] == "true"
    }

    case MCPConfigs.create(attrs) do
      {:ok, _config} ->
        {:noreply,
         socket
         |> assign(show_form: false, modal_error: nil)
         |> reset_react_form("mcp-create-form")
         |> put_flash(:info, "MCP server added")
         |> push_patch(to: ~p"/settings/mcp")}

      {:error, %Ecto.Changeset{errors: errors}} ->
        msg =
          cond do
            Keyword.has_key?(errors, :headers) ->
              "Invalid headers. Use Name: Value, one per line, without JSON braces."

            match?({"has already been taken", _}, Keyword.get(errors, :name)) ->
              "Name already taken"

            true ->
              "Failed to add MCP server"
          end

        {:noreply, modal_error(socket, msg)}

      {:error, _} ->
        {:noreply, modal_error(socket, "Failed to add MCP server")}
    end
  end

  def handle_event("select_servers", %{"ids" => ids}, socket) when is_list(ids) do
    {:noreply, assign(socket, selected_ids: known_ids(socket.assigns.servers, ids))}
  end

  def handle_event("set_enabled", %{"id" => id, "enabled" => value}, socket)
      when value in ["true", "false"] do
    {:noreply, change_enabled(socket, [id], value == "true")}
  end

  def handle_event("set_selected_enabled", %{"enabled" => value}, socket)
      when value in ["true", "false"] do
    {:noreply, change_enabled(socket, socket.assigns.selected_ids, value == "true")}
  end

  def handle_event("delete_config", %{"id" => id}, socket) do
    with %{} = config <- MCPConfigs.get(id),
         {:ok, _} <- MCPConfigs.delete(config) do
      Synapsis.MCP.stop(config.name)
      {:noreply, refresh_states(socket)}
    else
      nil -> {:noreply, refresh_states(socket)}
      {:error, _} -> {:noreply, put_flash(socket, :error, "Failed to delete MCP server")}
    end
  end

  def handle_event(event, %{"id" => id}, socket)
      when event in ["start_plugin", "restart_plugin", "stop_plugin"] do
    with %{name: label} <- Enum.find(socket.assigns.servers, &(&1.id == id)),
         %{} = config <- MCPConfigs.get(id) do
      {action, result, status} =
        case event do
          "start_plugin" -> {"start", Synapsis.MCP.start(config), "starting…"}
          "restart_plugin" -> {"restart", Synapsis.MCP.restart(config), "restarting…"}
          "stop_plugin" -> {"stop", Synapsis.MCP.stop(config.name), "stopped"}
        end

      case result do
        {:error, reason} ->
          Logger.warning("mcp_control_failed",
            action: action,
            name: config.name,
            reason: inspect(reason)
          )

          {:noreply,
           put_flash(
             socket,
             :error,
             "Failed to #{action} MCP server '#{label}': #{format_start_error(reason)}"
           )}

        _ok ->
          if event != "stop_plugin", do: Process.send_after(self(), :refresh_plugin_states, 3000)

          {:noreply,
           socket |> refresh_states() |> put_flash(:info, "MCP server '#{label}' #{status}")}
      end
    else
      nil -> {:noreply, put_flash(socket, :error, "Config not found")}
    end
  end

  def handle_event("show_tools", %{"id" => id}, socket) do
    {:noreply, assign(socket, tool_server: tool_server(socket.assigns.servers, id))}
  end

  def handle_event("hide_tools", _params, socket),
    do: {:noreply, assign(socket, tool_server: nil)}

  @impl true
  def handle_info(:refresh_connected_catalog, socket) do
    {:noreply,
     socket
     |> assign(catalog_loading: true)
     |> start_async(:mcp_catalog, fn -> Synapsis.MCPSelection.refresh() end)}
  end

  def handle_info(:refresh_plugin_states, socket) do
    {:noreply, refresh_states(socket)}
  end

  def handle_info({:tool_registry_changed, _payload}, socket) do
    {:noreply, refresh_states(socket)}
  end

  def handle_info({:mcp_source_catalog_changed, _payload}, socket) do
    {:noreply, refresh_states(socket)}
  end

  def handle_info({:provider_catalog_changed}, socket), do: {:noreply, refresh_states(socket)}

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:mcp_catalog, {:ok, outcomes}, socket) when is_map(outcomes) do
    errors = Map.reject(outcomes, fn {_id, outcome} -> outcome == :ok end)

    {:noreply,
     socket |> assign(catalog_loading: false, catalog_errors: errors) |> refresh_states()}
  end

  def handle_async(:mcp_catalog, _failure, socket) do
    {:noreply,
     assign(socket, catalog_loading: false, catalog_errors: %{"catalog" => "Refresh failed"})}
  end

  def handle_async(:change_enabled, {:ok, failures}, socket) do
    socket = socket |> assign(updating: false, selected_ids: []) |> refresh_states()

    case failures do
      [] -> {:noreply, socket}
      errors -> {:noreply, put_flash(socket, :error, Enum.join(errors, ". "))}
    end
  end

  def handle_async(:change_enabled, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(updating: false, selected_ids: [])
     |> refresh_states()
     |> put_flash(:error, "Could not finish updating MCP servers. Check their current status.")}
  end

  defp refresh_states(socket) do
    servers = list_servers()
    selected = socket.assigns.tool_server

    assign(socket,
      servers: servers,
      selected_ids: known_ids(servers, socket.assigns.selected_ids),
      tool_server: selected && tool_server(servers, selected.id),
      source_providers: Synapsis.Backplane.ProviderSource.available()
    )
  end

  defp refresh_renamed_server(socket, %{enabled: true, id: id, name: name}) do
    case Enum.find(socket.assigns.servers, &(&1.id == id)) do
      %{config: %{name: previous}} when previous != name ->
        socket
        |> assign(catalog_loading: true, catalog_errors: %{})
        |> start_async(:mcp_catalog, fn -> %{id => Synapsis.MCP.refresh(id)} end)

      _ ->
        socket
    end
  end

  defp refresh_renamed_server(socket, _config), do: socket

  defp known_ids(servers, ids) do
    selected = MapSet.new(ids)
    for server <- servers, MapSet.member?(selected, server.id), do: server.id
  end

  defp change_enabled(%{assigns: %{updating: true}} = socket, _, _), do: socket

  defp change_enabled(socket, ids, enabled) do
    targets =
      for server <- socket.assigns.servers,
          server.id in ids,
          server.config.enabled != enabled,
          do: Map.take(server, [:id, :name, :plugin])

    if targets == [] do
      socket
    else
      socket
      |> assign(updating: true)
      |> start_async(:change_enabled, fn ->
        for target <- targets, {:error, message} <- [set_enabled(target, enabled)], do: message
      end)
    end
  end

  defp set_enabled(server, enabled) do
    case persist_enabled(server, enabled) do
      {:ok, _name} when enabled -> :ok
      {:ok, name} -> stop_disabled_server(name, server_label(server))
      {:error, _reason} -> {:error, "Failed to update #{server_label(server)}"}
    end
  end

  defp persist_enabled(%{plugin: nil, id: id}, enabled) do
    with {:ok, config} <- MCPConfigs.set_enabled(id, enabled), do: {:ok, config.name}
  end

  defp persist_enabled(%{id: id}, enabled) do
    with {:ok, component} <- Synapsis.PluginMarketplace.set_mcp_enabled(id, enabled),
         do: {:ok, component["name"]}
  end

  defp stop_disabled_server(name, label) do
    case Synapsis.MCP.stop(name) do
      :ok ->
        :ok

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        Logger.warning("mcp_disable_stop_failed", name: name, reason: inspect(reason))
        {:error, "#{label} was disabled but could not be stopped"}
    end
  end

  defp server_label(%{name: name, plugin: nil}), do: name
  defp server_label(%{name: name, plugin: %{plugin_name: name}}), do: name
  defp server_label(%{name: name, plugin: plugin}), do: "#{name} (#{plugin.plugin_name})"

  defp tool_server(servers, id), do: Enum.find(servers, &(&1.id == id && &1.tools != []))

  defp list_servers do
    plugins = Synapsis.PluginInventory.mcp_sources()
    tools_by_source = Enum.group_by(Synapsis.MCP.source_catalog(), & &1.mcp_config_id)
    running_names = MapSet.new(Synapsis.MCP.list())

    MCPConfigs.list()
    |> Enum.map(fn config ->
      plugin = plugins[config.id]
      running = MapSet.member?(running_names, config.name)

      %{
        id: config.id,
        name: if(plugin, do: plugin.name, else: config.name),
        plugin: plugin,
        config: config,
        running: running,
        tools: if(running, do: Map.get(tools_by_source, config.id, []), else: [])
      }
    end)
    |> Enum.sort_by(&{String.downcase(&1.name), &1.config.name})
  end

  defp parse_mcp_json(json) do
    case Formata.JSON.decode(json) do
      {:ok, %{"mcpServers" => servers}} when is_map(servers) ->
        {:ok, servers}

      {:ok, data} when is_map(data) ->
        # Support bare format without mcpServers wrapper if all values look like server configs
        if Enum.all?(data, fn {_k, v} -> is_map(v) and is_binary(Map.get(v, "command", nil)) end) do
          {:ok, data}
        else
          {:error, "expected {\"mcpServers\": {...}} format"}
        end

      {:ok, _} ->
        {:error, "expected a JSON object"}

      {:error, [%Formata.Error{} = err | _]} ->
        {:error, Exception.message(err)}
    end
  end

  defp import_mcp_servers(servers, configured) do
    Enum.reduce(servers, {0, 0}, fn {name, config}, {imported, skipped} ->
      if MapSet.member?(configured, name) do
        {imported, skipped + 1}
      else
        attrs = %{
          name: name,
          transport: Map.get(config, "transport", "stdio"),
          command: Map.get(config, "command", ""),
          url: Map.get(config, "url"),
          args: Map.get(config, "args", []),
          env: Map.get(config, "env", %{}),
          enabled: Map.get(config, "enabled", false)
        }

        case MCPConfigs.create(attrs) do
          {:ok, _} -> {imported + 1, skipped}
          {:error, _} -> {imported, skipped + 1}
        end
      end
    end)
  end

  defp parse_args(nil), do: []
  defp parse_args(""), do: []

  defp parse_args(str) when is_binary(str) do
    str |> String.split("\n", trim: true) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  defp parse_env(nil), do: %{}
  defp parse_env(""), do: %{}

  defp parse_env(str) when is_binary(str) do
    str
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, "=", parts: 2) do
        [key, value] -> Map.put(acc, String.trim(key), String.trim(value))
        _ -> acc
      end
    end)
  end

  defp parse_headers(nil), do: %{}
  defp parse_headers(""), do: %{}

  defp parse_headers(str) when is_binary(str) do
    str
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, ":", parts: 2) do
        [name, value] ->
          name = String.trim(name)

          if name == "" do
            acc
          else
            Map.put(acc, name, String.trim(value))
          end

        _ ->
          acc
      end
    end)
  end

  defp command_for_transport("stdio", params), do: params["command"]
  defp command_for_transport(_transport, _params), do: ""

  defp url_for_transport(transport, params) when transport in ["streamable_http", "sse"],
    do: params["url"]

  defp url_for_transport(_transport, _params), do: nil

  defp args_for_transport("stdio", params), do: parse_args(params["args"])
  defp args_for_transport(_transport, _params), do: []

  defp env_for_transport("stdio", params), do: parse_env(params["env"])
  defp env_for_transport(_transport, _params), do: %{}

  defp headers_for_transport(transport, params) when transport in ["streamable_http", "sse"],
    do: parse_headers(params["headers"])

  defp headers_for_transport(_transport, _params), do: %{}

  @impl true
  def render(assigns) do
    selected = Enum.filter(assigns.servers, &(&1.id in assigns.selected_ids))
    enabled_count = Enum.count(selected, & &1.config.enabled)

    assigns =
      assign(assigns,
        enabled_count: enabled_count,
        disabled_count: length(selected) - enabled_count,
        custom_form: Map.get(assigns, :custom_form, %{}),
        custom_provider: form_value(Map.get(assigns, :custom_form, %{}), "provider_id"),
        custom_transport: form_value(Map.get(assigns, :custom_form, %{}), "transport", "stdio")
      )

    ~H"""
    <SynapsisWeb.ToolSettingsLive.Components.tool_settings_layout section={:mcp}>
      <.dm_actionbar
        id="mcp-server-actions"
        toolbar_label="MCP server actions"
        class="mb-4 min-h-0 flex-wrap gap-2 bg-transparent px-0 shadow-none"
      >
        <:left class="flex items-center gap-3">
          <h2 class="text-xl font-bold">MCP Servers</h2>
          <span id="mcp-selection-count" class="text-sm text-on-surface-variant" aria-live="polite">
            {if @updating, do: "Updating…", else: "#{length(@selected_ids)} selected"}
          </span>
        </:left>
        <:right class="flex items-center gap-1">
          <.enabled_action enabled={true} count={@disabled_count} updating={@updating} />
          <.enabled_action enabled={false} count={@enabled_count} updating={@updating} />
          <span aria-hidden="true" class="mx-1 h-5 border-l border-outline-variant"></span>
          <.icon_action
            id="mcp-refresh"
            label={if @catalog_loading, do: "Refreshing tools…", else: "Refresh live tools"}
            icon="ui:refresh"
            phx-click="refresh_catalog"
            disabled={@catalog_loading}
            aria-busy={to_string(@catalog_loading)}
            icon_class={@catalog_loading && "motion-safe:animate-spin"}
          />
          <.icon_action
            id="mcp-import"
            label="Import JSON"
            icon="ui:code"
            phx-click="show_import"
            aria-haspopup="dialog"
          />
          <.icon_action
            id="mcp-add"
            label="Add MCP Server"
            icon="ui:add"
            variant="primary"
            patch={~p"/settings/mcp/new"}
            aria-haspopup="dialog"
          />
        </:right>
      </.dm_actionbar>

      <p :if={@catalog_errors["catalog"]} role="alert" class="mb-4 text-error text-sm">
        Tool discovery failed. Refresh live tools to try again.
      </p>

      <%!-- Import JSON form --%>
      <.dm_modal
        :if={@show_import}
        id="mcp-import-modal"
        size="lg"
        class="synapsis-mcp-modal"
        phx-hook="MCPFormModal"
        data-close-event="hide_import"
      >
        <:title>Import MCP Servers from JSON</:title>
        <:body>
          <div
            :if={@modal_error}
            role="alert"
            aria-live="polite"
            class="mb-4 rounded-lg border border-error bg-error-container p-3 text-sm text-on-error-container"
          >
            {@modal_error}
          </div>
          <p class="text-sm text-on-surface-variant mb-3">
            Paste JSON in Claude Code
            <code class="text-xs bg-surface-container px-1 rounded">mcp.json</code>
            format.
            Supports both <code class="text-xs bg-surface-container px-1 rounded">mcpServers</code>
            wrapper and bare server objects.
          </p>
          <details class="mb-3">
            <summary class="text-xs text-on-surface-variant cursor-pointer hover:text-on-surface-variant">
              Example format
            </summary>
            <pre class="text-xs bg-surface-container p-3 rounded mt-1 overflow-x-auto"><code>{mcp_import_example()}</code></pre>
          </details>
          <.react_form
            for={%{}}
            id="mcp-import-form"
            class="space-y-4"
            draft={react_form_draft(assigns, "mcp-import-form")}
            phx-submit="import_json"
          >
            <%!-- # WORKAROUND(upstream): duskmoon-dev/phoenix-duskmoon-ui#191 - preserve placeholder and textarea layout attributes. --%>
            <.dm_textarea
              id="mcp-import-json"
              autofocus
              name="json"
              value=""
              rows={10}
              placeholder={mcp_import_placeholder()}
              label="JSON"
            />
            <div class="flex gap-2 mt-3">
              <.dm_btn type="submit" variant="primary">Import</.dm_btn>
              <.dm_btn type="button" variant="ghost" phx-click="hide_import">Cancel</.dm_btn>
            </div>
          </.react_form>
        </:body>
      </.dm_modal>

      <.dm_modal
        :if={@show_form}
        id="mcp-create-modal"
        size="lg"
        class="synapsis-mcp-modal"
        phx-hook="MCPFormModal"
        data-close-event="hide_create"
      >
        <:title>New MCP Server</:title>
        <:body>
          <div
            :if={@modal_error}
            role="alert"
            aria-live="polite"
            class="mb-4 rounded-lg border border-error bg-error-container p-3 text-sm text-on-error-container"
          >
            {@modal_error}
          </div>
          <.react_form
            for={%{}}
            id="mcp-create-form"
            class="space-y-4"
            values={@custom_form}
            draft={react_form_draft(assigns, "mcp-create-form")}
            structure={
              {@custom_provider, @custom_transport,
               Enum.map(@source_providers, &{&1.id, &1.name, &1.enabled})}
            }
            phx-submit="create_config"
            phx-change="change_custom_config"
          >
            <.dm_react_field
              type="select"
              name="provider_id"
              label="Provider"
              options={[
                %{value: "", label: "Custom configuration"}
                | Enum.map(@source_providers, &%{value: &1.id, label: &1.name})
              ]}
            />
            <.dm_input
              type="text"
              id="mcp-create-name"
              autofocus
              name="name"
              value={form_value(@custom_form, "name")}
              placeholder="Server name"
              required
              label="Name"
            />
            <div :if={@custom_provider != ""} class="space-y-4">
              <p class="text-sm text-on-surface-variant">
                Uses the selected provider's MCP endpoint and credentials.
                Leave the URL blank to use its default MCP endpoint.
              </p>
              <.dm_input
                type="text"
                id="mcp-create-provider-url"
                name="url"
                value={form_value(@custom_form, "url")}
                placeholder="Optional custom MCP endpoint"
                label="MCP URL override (optional)"
              />
            </div>
            <div :if={@custom_provider == ""} class="space-y-4">
              <%!-- # WORKAROUND(upstream): duskmoon-dev/phoenix-duskmoon-ui#191 - preserve required, placeholders and textarea layout attributes. --%>
              <.dm_react_field
                type="select"
                name="transport"
                label="Transport"
                options={[
                  %{value: "stdio", label: "stdio"},
                  %{value: "streamable_http", label: "Streamable HTTP"},
                  %{value: "sse", label: "SSE"}
                ]}
              />
              <div :if={@custom_transport in ["streamable_http", "sse"]} class="space-y-4">
                <.dm_input
                  type="text"
                  id="mcp-create-url"
                  name="url"
                  required
                  value={form_value(@custom_form, "url")}
                  placeholder="http://localhost:7331/mcp"
                  label="URL"
                />
                <.dm_textarea
                  id="mcp-create-headers"
                  name="headers"
                  value={form_value(@custom_form, "headers")}
                  rows={4}
                  placeholder="Authorization: Bearer token"
                  label="Headers (Name: Value, one per line)"
                />
              </div>
              <div :if={@custom_transport == "stdio"} class="space-y-4">
                <.dm_input
                  type="text"
                  id="mcp-create-command"
                  name="command"
                  required
                  value={form_value(@custom_form, "command")}
                  placeholder="e.g. npx"
                  label="Command"
                />
                <.dm_textarea
                  id="mcp-create-args"
                  name="args"
                  value={form_value(@custom_form, "args")}
                  rows={3}
                  placeholder="One argument per line"
                  label="Arguments (one per line)"
                />
                <.dm_textarea
                  id="mcp-create-env"
                  name="env"
                  rows={3}
                  placeholder="KEY=VALUE"
                  label="Environment Variables (KEY=VALUE, one per line)"
                  value={form_value(@custom_form, "env")}
                />
              </div>
              <div>
                <input type="hidden" name="enabled" value="false" />
                <.dm_checkbox
                  id="mcp-create-enabled"
                  name="enabled"
                  value="true"
                  label="Enabled"
                />
              </div>
            </div>
            <:actions>
              <.dm_btn type="button" variant="ghost" phx-click="hide_create">Cancel</.dm_btn>
              <.dm_btn type="submit" variant="primary">
                Add MCP Server
              </.dm_btn>
            </:actions>
          </.react_form>
        </:body>
      </.dm_modal>

      <.data_grid
        :if={@servers != []}
        id="mcp-servers-grid"
        label="MCP servers"
        data={@servers}
        row_id={& &1.id}
        page_size={10}
        selection_event="select_servers"
        selected_ids={@selected_ids}
      >
        <:col :let={server} label="Name" width={170}>
          <.dm_link navigate={~p"/settings/mcp/#{server.id}"} class="font-medium">
            {server.name}
          </.dm_link>
        </:col>
        <:col :let={server} label="Source" width={155}>
          <div :if={server.plugin} class="flex flex-wrap items-center gap-1">
            <.dm_badge variant="secondary" size="xs">Plugin</.dm_badge>
            <.dm_link navigate={~p"/settings/plugins"} class="text-xs">
              {server.plugin.plugin_name}
            </.dm_link>
          </div>
          <span :if={!server.plugin}>{if server.config.provider_id, do: "Provider", else: "Custom"}</span>
        </:col>
        <:col :let={server} label="Connection" width={240} class="min-w-0 text-xs">
          <div>{server.config.transport}</div>
          <div class="truncate text-on-surface-variant" title={connection_target(server.config)}>
            {connection_target(server.config)}
          </div>
          <span :if={map_size(server.config.env || %{}) > 0} class="text-on-surface-variant">
            {map_size(server.config.env)} env var(s)
          </span>
        </:col>
        <:col
          :let={server}
          label="Enabled"
          value_type="boolean"
          filter_options={["true", "false"]}
          search_value={&to_string(&1.config.enabled)}
          width={95}
        >
          <.dm_badge variant={if server.config.enabled, do: "success", else: "ghost"} size="xs">
            {if server.config.enabled, do: "Enabled", else: "Disabled"}
          </.dm_badge>
        </:col>
        <:col
          :let={server}
          label="Status"
          value_type="enum"
          filter_options={["Running", "Stopped"]}
          width={105}
        >
          <.dm_badge variant={if server.running, do: "info", else: "ghost"} size="xs">
            {if server.running, do: "Running", else: "Stopped"}
          </.dm_badge>
        </:col>
        <:col :let={server} label="Tools" width={135}>
          <%= cond do %>
            <% Map.has_key?(@catalog_errors, server.id) -> %>
              <span class="text-error" title="Tools are unavailable until a successful refresh.">Discovery failed</span>
            <% server.tools != [] -> %>
              <.dm_btn
                variant="ghost"
                size="xs"
                phx-click="show_tools"
                phx-value-id={server.id}
                aria-haspopup="dialog"
              >
                {length(server.tools)} tool(s)
              </.dm_btn>
            <% server.running -> %>
              0
            <% true -> %>
              —
          <% end %>
        </:col>
        <:col :let={server} label="Actions" searchable={false} width={160}>
          <div class="flex items-center gap-1">
            <.enabled_action server={server} enabled={!server.config.enabled} updating={@updating} />
            <.icon_action
              :if={!server.running && server.config.enabled}
              id={"mcp-start-#{server.id}"}
              label={"Start #{server_label(server)}"}
              icon="ui:play"
              phx-click="start_plugin"
              phx-value-id={server.id}
            />
            <.icon_action
              :if={server.running && server.config.enabled}
              id={"mcp-restart-#{server.id}"}
              label={"Restart #{server_label(server)}"}
              icon="ui:refresh"
              phx-click="restart_plugin"
              phx-value-id={server.id}
            />
            <.icon_action
              :if={server.running}
              id={"mcp-stop-#{server.id}"}
              label={"Stop #{server_label(server)}"}
              icon="ui:stop"
              phx-click="stop_plugin"
              phx-value-id={server.id}
            />
            <.icon_action
              :if={!server.plugin}
              id={"mcp-delete-#{server.id}"}
              label={"Delete #{server.name}"}
              icon="ui:trash"
              class="text-error"
              confirm={"Delete #{server.name}?"}
              confirm_title="Delete MCP server"
              confirm_text="Delete"
              phx-click="delete_config"
              phx-value-id={server.id}
            />
          </div>
        </:col>
      </.data_grid>

      <.dm_modal
        :if={@tool_server}
        id={"tools-modal-#{@tool_server.id}"}
        size="lg"
        class="synapsis-mcp-modal"
        phx-hook="MCPFormModal"
        data-close-event="hide_tools"
      >
        <:title>Tools — {@tool_server.name}</:title>
        <:body>
          <div class="w-full overflow-y-auto max-h-96">
            <div
              :for={tool <- @tool_server.tools}
              class="border-b border-outline-variant last:border-b-0 py-3"
            >
              <div class="font-mono text-sm font-semibold text-primary">{tool.name}</div>
              <div :if={tool.description} class="text-sm text-on-surface-variant mt-1">
                {tool.description}
              </div>
            </div>
          </div>
        </:body>
      </.dm_modal>

      <div :if={@servers == []} class="text-center text-on-surface-variant py-12">
        No MCP servers configured. Use the plus button to add one.
      </div>
    </SynapsisWeb.ToolSettingsLive.Components.tool_settings_layout>
    """
  end

  attr :server, :map, default: nil
  attr :count, :integer, default: 1
  attr :enabled, :boolean, required: true
  attr :updating, :boolean, required: true

  defp enabled_action(assigns) do
    action = if assigns.enabled, do: "Enable", else: "Disable"

    {label, target} =
      if assigns.server do
        name = server_label(assigns.server)
        {"#{action} #{name}", name}
      else
        noun = if assigns.count == 1, do: "server", else: "servers"
        {"#{action} selected MCP servers", "#{assigns.count} selected MCP #{noun}"}
      end

    message =
      cond do
        assigns.enabled -> "Enable #{target}?"
        assigns.server -> "Disable #{target}? This will stop the server if it’s running."
        true -> "Disable #{target}? Running servers in this selection will stop."
      end

    assigns = assign(assigns, action: action, label: label, message: message)

    ~H"""
    <.icon_action
      id={"mcp-#{String.downcase(@action)}-#{if @server, do: @server.id, else: "selected"}"}
      label={@label}
      icon={if @enabled, do: "ui:enable", else: "ui:disable"}
      disabled={@updating || @count == 0}
      confirm_title={@action <> if(@server, do: " MCP server", else: " MCP servers")}
      confirm={@message}
      confirm_text={@action}
      phx-click={if @server, do: "set_enabled", else: "set_selected_enabled"}
      phx-value-id={@server && @server.id}
      phx-value-enabled={to_string(@enabled)}
    />
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :icon, :string, required: true
  attr :icon_class, :any, default: nil
  attr :variant, :string, default: "ghost"
  attr :disabled, :boolean, default: false
  attr :patch, :string, default: nil
  attr :confirm, :string, default: ""
  attr :confirm_title, :string, default: ""
  attr :confirm_text, :string, default: "Yes"
  attr :rest, :global

  defp icon_action(assigns) do
    ~H"""
    <.dm_tooltip :let={attrs} id={@id} content={@label}>
      <.dm_btn
        {attrs}
        id={@id}
        variant={@variant}
        size="sm"
        shape="circle"
        aria-label={@label}
        disabled={@disabled}
        patch={@patch}
        confirm={@confirm}
        confirm_title={@confirm_title}
        confirm_text={@confirm_text}
        {@rest}
      >
        <.dm_icon name={@icon} class={["size-4", @icon_class]} />
      </.dm_btn>
    </.dm_tooltip>
    """
  end

  defp connection_target(%{transport: "stdio"} = config),
    do: Enum.join([config.command | config.args || []], " ")

  defp connection_target(config), do: config.url

  # Turn a plugin start failure into a concise, actionable flash message. The
  # raw reason (full body, stacktrace) is still logged via mcp_start_failed.
  defp format_start_error({:http_error, status, body}),
    do: "server returned HTTP #{status} — #{first_line(body)}"

  defp format_start_error({:no_binary, command}), do: "executable not found: #{command}"
  defp format_start_error({:missing_url, _name}), do: "no URL configured for HTTP transport"

  defp format_start_error({:unsupported_transport, transport}),
    do: "unsupported transport: #{transport}"

  defp format_start_error({:already_started, _pid}), do: "already running"
  defp format_start_error(reason) when is_binary(reason), do: first_line(reason)
  defp format_start_error(reason), do: first_line(inspect(reason))

  defp first_line(value) do
    value
    |> to_string()
    |> String.split("\n", trim: true)
    |> List.first("")
    |> String.slice(0, 200)
  end

  defp modal_error(socket, message) do
    socket |> assign(modal_error: message) |> put_flash(:error, message)
  end

  defp form_value(form, key, default \\ "") when is_map(form) do
    Map.get(form, key, default) || default
  end

  defp mcp_import_example do
    Formata.JSON.encode!(
      %{
        "mcpServers" => %{
          "filesystem" => %{
            "command" => "npx",
            "args" => ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"],
            "env" => %{}
          }
        }
      },
      pretty: true
    )
  end

  defp mcp_import_placeholder do
    ~s|{"mcpServers": {"server-name": {"command": "npx", "args": [...]}}}|
  end
end
