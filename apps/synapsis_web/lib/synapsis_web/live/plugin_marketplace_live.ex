defmodule SynapsisWeb.PluginMarketplaceLive do
  use SynapsisWeb, :live_view
  alias Synapsis.{Credentials, PluginInventory, PluginMarketplace}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, credentials} = Credentials.list()
    settings = PluginMarketplace.settings()

    socket =
      assign(socket,
        page_title: "Plugins",
        active_tab: if(settings["url"] == "", do: "marketplace", else: "plugins"),
        settings: settings,
        credentials: credentials,
        endpoint_form: to_form(settings, as: :marketplace),
        catalog: [],
        busy: nil,
        error: nil,
        editing_installation: nil,
        binding_error: nil,
        installed: PluginMarketplace.installed()
      )

    {:ok, if(connected?(socket) and settings["url"] != "", do: refresh(socket), else: socket)}
  end

  @impl true
  def handle_event("select_tab", %{"tab" => tab}, socket) when tab in ["marketplace", "plugins"],
    do: {:noreply, assign(socket, :active_tab, tab)}

  def handle_event(_, _, %{assigns: %{busy: busy}} = socket) when not is_nil(busy),
    do: {:noreply, socket}

  def handle_event("configure", %{"marketplace" => attrs}, socket) do
    case PluginMarketplace.configure(attrs["url"], attrs["credential_id"] || "") do
      {:ok, settings} ->
        {:noreply,
         socket
         |> assign(
           settings: settings,
           active_tab: "plugins",
           endpoint_form: to_form(settings, as: :marketplace),
           catalog: []
         )
         |> refresh()}

      {:error, reason} ->
        {:noreply,
         assign(socket, endpoint_form: to_form(attrs, as: :marketplace), error: message(reason))}
    end
  end

  def handle_event("refresh", _, socket), do: {:noreply, refresh(socket)}

  def handle_event("edit_mcp_credentials", %{"id" => id}, socket) do
    installed = PluginMarketplace.installed()
    {:ok, credentials} = Credentials.list()

    {:noreply,
     assign(socket,
       installed: installed,
       editing_installation: Enum.find(installed, &(&1["id"] == id)),
       credentials: credentials,
       binding_error: nil
     )}
  end

  def handle_event("close_mcp_credentials", _, socket),
    do: {:noreply, assign(socket, editing_installation: nil, binding_error: nil)}

  def handle_event(
        "bind_mcp_credential",
        %{
          "component_id" => component_id,
          "expected_url" => url,
          "credential_id" => credential_id
        },
        %{assigns: %{editing_installation: %{"id" => installation_id}}} = socket
      ) do
    case PluginMarketplace.bind_mcp_credential(installation_id, component_id, url, credential_id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(installed: PluginMarketplace.installed(), editing_installation: nil)
         |> put_flash(:info, "MCP credential saved.")}

      {:error, reason} ->
        {:noreply, assign(socket, binding_error: message(reason))}
    end
  end

  def handle_event(action, %{"id" => id}, socket)
      when action in ["enable", "disable", "update"] do
    case Enum.find(plugin_rows(socket.assigns), &(&1.id == id)) do
      nil ->
        {:noreply, assign(socket, error: "Refresh the marketplace and try again.")}

      row ->
        {:noreply,
         socket
         |> assign(busy: :plugin, error: nil)
         |> start_async(:plugin, fn -> change_plugin(row, action) end)}
    end
  end

  defp change_plugin(%{installation: %{"id" => id}}, "disable"),
    do: PluginMarketplace.set_enabled(id, false)

  defp change_plugin(
         %{
           installation: %{"id" => id, "release_id" => release_id, "artifact_digest" => digest},
           release: %{"release_id" => release_id, "artifact_digest" => digest}
         },
         "enable"
       ),
       do: PluginMarketplace.set_enabled(id, true)

  defp change_plugin(%{release: release, url: url}, action)
       when is_map(release) and action in ["enable", "update"] do
    PluginMarketplace.install(
      url,
      release["plugin_id"],
      release["release_id"],
      release["artifact_digest"]
    )
  end

  defp change_plugin(%{installation: %{"id" => id}}, "enable"),
    do: PluginMarketplace.set_enabled(id, true)

  defp change_plugin(_, _), do: {:error, :not_found}

  defp plugin_rows(%{catalog: catalog, installed: installed, settings: %{"url" => url}}) do
    releases =
      Map.new(catalog, fn release ->
        {PluginInventory.component_id([url, release["plugin_id"]]), release}
      end)

    installed = Map.new(installed, &{&1["id"], &1})

    (Map.keys(releases) ++ Map.keys(installed))
    |> Enum.uniq()
    |> Enum.map(fn id ->
      release = releases[id]
      installation = installed[id]
      name = (release || installation)["name"]
      enabled = installation != nil and PluginInventory.enabled?(installation)

      %{
        id: id,
        name: name,
        url: if(release, do: url, else: installation["url"]),
        release: release,
        installation: installation,
        enabled: enabled,
        update: enabled and release != nil and installation["release_id"] != release["release_id"]
      }
    end)
    |> Enum.sort_by(&{String.downcase(&1.name), &1.id})
  end

  defp http_components(nil), do: []

  defp http_components(installation),
    do: Enum.filter(installation["mcp"], &(&1["transport"] == "streamable_http"))

  defp refresh(socket) do
    socket
    |> assign(busy: :catalog, error: nil)
    |> start_async(:catalog, &PluginMarketplace.catalog/0)
  end

  @impl true
  def handle_async(:catalog, {:ok, {:ok, catalog}}, socket),
    do: {:noreply, assign(socket, catalog: catalog, busy: nil, error: nil)}

  def handle_async(:plugin, {:ok, {:ok, _}}, socket),
    do: {:noreply, assign(socket, installed: PluginMarketplace.installed(), busy: nil)}

  def handle_async(event, {:ok, {:error, reason}}, socket),
    do: failed(socket, event, message(reason))

  def handle_async(event, {:exit, _}, socket),
    do: failed(socket, event, "Marketplace operation failed.")

  defp failed(socket, event, error) do
    socket = if event == :catalog, do: assign(socket, :catalog, []), else: socket
    {:noreply, assign(socket, error: error, busy: nil)}
  end

  defp message({:http_status, status}) when status in [401, 403],
    do: "Marketplace access denied. Check the credential and its plugin::read scope."

  defp message({:http_status, status}), do: "The marketplace returned HTTP #{status}."
  defp message(:invalid_marketplace_url), do: "Enter a valid HTTP or HTTPS marketplace URL."
  defp message(:credential_unavailable), do: "The selected credential is unavailable."

  defp message(reason) when reason in [:digest_mismatch, :installed_content_changed],
    do: "Plugin integrity verification failed."

  defp message(:component_changed),
    do: "The endpoint changed. Reopen the dialog to review its URL."

  defp message(:marketplace_unreachable), do: "The marketplace could not be reached."
  defp message(:release_changed), do: "The selected release changed. Refresh the marketplace."
  defp message(_), do: "The marketplace operation could not be completed."

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :plugin_rows, plugin_rows(assigns))

    ~H"""
    <.settings_layout current_path="/settings/plugins">
      <div class="min-w-0 space-y-4">
        <h1 class="text-3xl font-bold">Plugins</h1>
        <p :if={@error} role="alert" class="text-error">{@error}</p>

        <.dm_tab
          id="plugin-tabs"
          active_tab_name={@active_tab}
          variant="bordered"
          content_class="min-w-0 pt-4"
        >
          <:tab name="marketplace" phx_click={JS.push("select_tab", value: %{tab: "marketplace"})}>
            Marketplace
          </:tab>
          <:tab name="plugins" phx_click={JS.push("select_tab", value: %{tab: "plugins"})}>
            Plugins
          </:tab>
          <:tab_content name="marketplace">
            <.form
              for={@endpoint_form}
              id="plugin-marketplace-settings"
              phx-submit="configure"
              class="max-w-3xl space-y-3"
            >
              <.dm_input
                field={@endpoint_form[:url]}
                type="url"
                label="Marketplace URL"
                placeholder="https://backplane.example/marketplaces/backplane/synapsis"
                required
              />
              <.dm_select
                field={@endpoint_form[:credential_id]}
                label="Credential"
                options={[{"", "None"} | Enum.map(@credentials, &{&1.id, &1.name})]}
              />
              <.dm_btn type="submit" variant="primary" disabled={@busy != nil}>
                {if @settings["url"] == "", do: "Add marketplace", else: "Save marketplace"}
              </.dm_btn>
            </.form>
          </:tab_content>
          <:tab_content name="plugins">
            <div class="space-y-3">
              <div :if={@settings["url"] != ""} class="flex justify-end">
                <.dm_tooltip :let={attrs} id="plugins-refresh" content="Refresh plugins">
                  <.dm_btn
                    {attrs}
                    type="button"
                    shape="circle"
                    variant="outline"
                    aria-label="Refresh plugins"
                    phx-click="refresh"
                    disabled={@busy != nil}
                  >
                    <.dm_mdi name="refresh" class="size-4" />
                  </.dm_btn>
                </.dm_tooltip>
              </div>
              <p :if={@busy == :catalog} role="status">Loading plugins…</p>
              <p :if={@busy == :plugin} role="status">Updating plugin…</p>
              <p :if={@plugin_rows == [] and @busy == nil and @error == nil}>
                {if @settings["url"] == "",
                  do: "Add a marketplace to discover plugins.",
                  else: "This marketplace has no published plugins."}
              </p>
              <.data_grid
                :if={@plugin_rows != []}
                id="plugins-grid"
                label="Plugins"
                data={@plugin_rows}
                row_id={& &1.id}
              >
                <:col :let={row} label="Plugin">
                  <strong>{row.name}</strong>
                  <p :if={row.release} class="text-sm">{row.release["manifest"]["description"]}</p>
                </:col>
                <:col :let={row} label="Version">
                  {plugin_version(row)}
                  <details :if={row.installation}>
                    <summary>Package details</summary>
                    <code class="break-all">SHA-256 {row.installation["artifact_digest"]}</code>
                    <p>
                      {Enum.map_join(
                        row.installation["skill"] ++ row.installation["mcp"],
                        ", ",
                        & &1["name"]
                      )}
                    </p>
                    <p :for={diagnostic <- row.installation["diagnostics"]}>{diagnostic}</p>
                  </details>
                </:col>
                <:col :let={row} label="Marketplace" class="break-all">{row.url}</:col>
                <:col :let={row} label="Status">
                  <.dm_badge size="sm" variant={if row.enabled, do: "success", else: "neutral"}>
                    {if row.enabled, do: "Enabled", else: "Disabled"}
                  </.dm_badge>
                </:col>
                <:col :let={row} label="Actions" searchable={false}>
                  <div class="flex gap-1">
                    <% {action, label, icon} =
                      if row.enabled,
                        do: {"disable", "Disable", "pause"},
                        else: {"enable", "Enable", "play"} %>
                    <.dm_tooltip :let={attrs} id={"plugin-#{row.id}-#{action}"} content={label}>
                      <.dm_btn
                        {attrs}
                        type="button"
                        size="sm"
                        variant="outline"
                        shape="circle"
                        phx-click={action}
                        phx-value-id={row.id}
                        aria-label={"#{label} #{row.name}"}
                        disabled={@busy != nil}
                      >
                        <.dm_mdi name={icon} />
                      </.dm_btn>
                    </.dm_tooltip>
                    <.dm_tooltip
                      :let={attrs}
                      :if={http_components(row.installation) != []}
                      id={"plugin-#{row.id}-mcp-credentials"}
                      content="Configure MCP credentials"
                    >
                      <.dm_btn
                        {attrs}
                        type="button"
                        size="sm"
                        variant="outline"
                        shape="circle"
                        phx-click="edit_mcp_credentials"
                        phx-value-id={row.id}
                        aria-label={"Configure MCP credentials for #{row.name}"}
                        disabled={@busy != nil}
                      >
                        <.dm_mdi name="key" />
                      </.dm_btn>
                    </.dm_tooltip>
                    <.dm_tooltip
                      :let={attrs}
                      :if={row.update}
                      id={"plugin-#{row.id}-update"}
                      content="Update"
                    >
                      <.dm_btn
                        {attrs}
                        type="button"
                        size="sm"
                        variant="outline"
                        shape="circle"
                        phx-click="update"
                        phx-value-id={row.id}
                        aria-label={"Update #{row.name}"}
                        disabled={@busy != nil}
                      >
                        <.dm_mdi name="update" />
                      </.dm_btn>
                    </.dm_tooltip>
                  </div>
                </:col>
              </.data_grid>
            </div>
          </:tab_content>
        </.dm_tab>

        <.dm_modal
          :if={@editing_installation}
          id="plugin-mcp-credentials"
          size="md"
          class="synapsis-mcp-modal"
          phx-hook="MCPFormModal"
          data-close-event="close_mcp_credentials"
        >
          <:title>MCP credentials for {@editing_installation["name"]}</:title>
          <:body>
            <p :if={@binding_error} role="alert" class="text-error">{@binding_error}</p>
            <.form
              :for={component <- http_components(@editing_installation)}
              for={%{}}
              id={"plugin-mcp-binding-#{component["id"]}"}
              class="mb-4 space-y-2"
              phx-submit="bind_mcp_credential"
            >
              <h3 class="font-semibold">{component["name"]}</h3>
              <p class="break-all text-sm">{component["url"]}</p>
              <input type="hidden" name="component_id" value={component["id"]} />
              <input type="hidden" name="expected_url" value={component["url"]} />
              <.dm_select
                id={"plugin-mcp-credential-#{component["id"]}"}
                name="credential_id"
                label={"Credential for #{component["name"]}"}
                value={get_in(component, ["config", "plugin_credential_id"]) || ""}
                options={[{"", "None"} | Enum.map(@credentials, &{&1.id, &1.name})]}
              />
              <.dm_btn type="submit" variant="primary">Save</.dm_btn>
            </.form>
          </:body>
          <:footer>
            <.dm_btn type="button" variant="ghost" phx-click="close_mcp_credentials">Close</.dm_btn>
          </:footer>
        </.dm_modal>
      </div>
    </.settings_layout>
    """
  end

  defp plugin_version(%{installation: %{"version" => version}}), do: version

  defp plugin_version(%{release: release}),
    do: release["upstream_version"] || String.slice(release["artifact_digest"], 0, 12)
end
