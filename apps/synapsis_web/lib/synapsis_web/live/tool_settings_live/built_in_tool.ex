defmodule SynapsisWeb.ToolSettingsLive.BuiltInTool do
  use SynapsisWeb, :live_component

  alias Synapsis.{BuiltInTools, Credentials}

  @fetch_backends [{"elixir", "Elixir"}, {"lightpanda", "Lightpanda"}, {"firecrawl", "Firecrawl"}]
  @search_backends [
    {"", "Disabled"},
    {"ollama", "Ollama Cloud"},
    {"exa", "Exa"},
    {"tavily", "Tavily"}
  ]
  @search_urls %{
    "ollama" => "https://ollama.com",
    "exa" => "https://api.exa.ai",
    "tavily" => "https://api.tavily.com"
  }
  @dedicated_backends %{
    "tavily_search" => [{"tavily", "Tavily"}],
    "firecrawl_search" => [
      {"firecrawl", "Firecrawl"},
      {"firecrawl-free", "Firecrawl without a credential"}
    ]
  }

  @impl true
  def update(assigns, %{assigns: %{tool: _}} = socket), do: {:ok, assign(socket, assigns)}

  def update(%{tool: tool} = assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign(
        section: tool.section,
        form_error: nil,
        shared_settings: shared_settings(tool.name)
      )

    {:ok, if(tool.section, do: load_editor(socket), else: socket)}
  end

  defp load_editor(socket) do
    {:ok, credentials} = Credentials.list()

    socket
    |> assign(
      fetch_backends: @fetch_backends,
      search_urls: @search_urls,
      dedicated_backends: @dedicated_backends,
      credentials: Enum.map(credentials, &{&1.id, &1.name})
    )
    |> load_settings(BuiltInTools.get())
  end

  defp load_settings(socket, settings) do
    assign(socket,
      settings: settings,
      draft: form_values(socket.assigns.section, settings),
      search_backends: search_backends(settings["web_search"]["provider"])
    )
  end

  @impl true
  def handle_event("change", %{"settings" => params}, %{assigns: %{section: section}} = socket)
      when is_binary(section) do
    {:noreply, assign(socket, draft: merge_draft(socket, params), form_error: nil)}
  end

  def handle_event("save", %{"settings" => params}, %{assigns: %{section: section}} = socket)
      when is_binary(section) do
    draft = merge_draft(socket, params)
    submitted = %{section => submitted_fields(section, draft)}

    case BuiltInTools.save(submitted, socket.assigns.settings) do
      {:ok, _settings} ->
        {:noreply,
         socket
         |> put_flash(:info, "#{socket.assigns.tool.label} settings saved")
         |> push_patch(to: socket.assigns.return_path, replace: true)}

      {:error, message} ->
        {:noreply, assign(socket, draft: draft, form_error: message)}
    end
  end

  def handle_event(event, _, socket) when event in ["change", "save"], do: {:noreply, socket}

  # Scope search credentials and endpoint drafts to their provider when the selector changes.
  defp form_values("web_search", settings) do
    search = settings["web_search"]
    provider = search["provider"] || ""

    draft = %{"web_search" => %{"provider" => provider}}

    if Map.has_key?(@search_urls, provider),
      do: Map.put(draft, provider, Map.take(search, ~w(credential_id base_url))),
      else: draft
  end

  defp form_values(section, settings) when is_map_key(@dedicated_backends, section) do
    values =
      case settings[section] do
        nil ->
          %{"provider" => ""}

        configured ->
          Map.put_new(configured, "provider", String.trim_trailing(section, "_search"))
      end

    %{section => Map.take(values, ~w(provider credential_id base_url))}
  end

  defp form_values(section, settings), do: Map.take(settings, [section])

  defp submitted_fields("web_search", draft) do
    provider = draft["web_search"]["provider"]

    Map.get(draft, provider, %{})
    |> Map.take(~w(credential_id base_url))
    |> Map.put("provider", provider)
  end

  defp submitted_fields(section, draft), do: Map.fetch!(draft, section)

  defp search_backends(provider) do
    if is_binary(provider) and not List.keymember?(@search_backends, provider, 0),
      do: @search_backends ++ [{provider, provider}],
      else: @search_backends
  end

  defp merge_draft(socket, params) do
    section = socket.assigns.section
    keys = if section == "web_search", do: [section | Map.keys(@search_urls)], else: [section]

    Enum.reduce(Map.take(params, keys), socket.assigns.draft, fn
      {key, values}, acc when is_map(values) ->
        Map.update(acc, key, values, &Map.merge(&1, values))

      _, acc ->
        acc
    end)
  end

  defp shared_settings("memory::" <> _), do: {"Configure host memory", ~p"/settings/memory"}

  defp shared_settings("synapsis::memory_source_search"),
    do: {"Configure host memory", ~p"/settings/memory"}

  defp shared_settings(name)
       when name in ~w(list_mcp_resources list_mcp_resource_templates read_mcp_resource),
       do: {"Manage MCP servers", ~p"/settings/mcp"}

  defp shared_settings(name)
       when name in ~w(synapsis::skills_create synapsis::skills_read synapsis::skills_search synapsis::skill),
       do: {"Manage skills and sources", ~p"/settings/skills"}

  defp shared_settings(_), do: nil

  defp credential_options(credentials, selected) do
    if selected not in [nil, ""] and not List.keymember?(credentials, selected, 0),
      do: credentials ++ [{selected, "Credential unavailable"}],
      else: credentials
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div
      id={@id}
      phx-remove={
        JS.dispatch("click", to: {:inner, "dialog[open] .dialog-close"})
        |> JS.focus(to: "[data-tool-name='#{@tool.name}']")
      }
    >
      <.dm_modal
        id="built-in-tool-modal"
        size="md"
        class="synapsis-mcp-modal"
        phx-hook="MCPFormModal"
        data-close-event="close_tool"
        aria-describedby="built-in-tool-description"
      >
        <:title class="break-all">
          {if @section, do: "Configure #{@tool.label}", else: @tool.label}
        </:title>
        <:body>
          <code :if={@tool.label != @tool.name} class="text-xs text-on-surface-variant">{@tool.name}</code>
          <p id="built-in-tool-description" class="mt-2 text-sm text-on-surface-variant">
            {@tool.description}
          </p>

          <div :if={is_nil(@section)} class="mt-5 border-t border-outline-variant pt-4 text-sm">
            <.dm_link :if={@shared_settings} navigate={elem(@shared_settings, 1)} class="text-primary">
              {elem(@shared_settings, 0)}
            </.dm_link>
            <p :if={is_nil(@shared_settings)}>This tool uses the host defaults.</p>
          </div>

          <p :if={@form_error} id="built-in-tool-error" role="alert" class="mt-3 text-sm text-error">
            {@form_error}
          </p>
          <.dm_form
            :if={@section}
            for={%{}}
            id="built-in-tool-settings"
            aria-labelledby="built-in-tool-modal-title"
            class="mt-5 space-y-5 border-t border-outline-variant pt-5"
            phx-change="change"
            phx-submit="save"
            phx-target={@myself}
          >
            <div :if={@section == "web_fetch"} class="min-w-0 space-y-3">
              <.dm_select
                id="built-in-fetch-backend"
                autofocus
                name="settings[web_fetch][backend]"
                label="Fetch backend"
                options={@fetch_backends}
                value={@draft["web_fetch"]["backend"]}
              />
              <.dm_input
                :if={@draft["web_fetch"]["backend"] == "lightpanda"}
                id="built-in-lightpanda-executable"
                name="settings[web_fetch][lightpanda_executable]"
                label="Lightpanda executable"
                value={@draft["web_fetch"]["lightpanda_executable"]}
                placeholder="lightpanda"
              />
              <div
                :if={@draft["web_fetch"]["backend"] == "firecrawl"}
                class="grid gap-3 md:grid-cols-2"
              >
                <.dm_select
                  id="built-in-firecrawl-credential"
                  name="settings[web_fetch][credential_id]"
                  label="Firecrawl credential"
                  prompt="Select a credential"
                  options={credential_options(@credentials, @draft["web_fetch"]["credential_id"])}
                  value={@draft["web_fetch"]["credential_id"]}
                />
                <.dm_input
                  id="built-in-firecrawl-url"
                  type="url"
                  name="settings[web_fetch][base_url]"
                  label="Firecrawl base URL"
                  value={@draft["web_fetch"]["base_url"]}
                  placeholder="https://api.firecrawl.dev"
                />
              </div>
            </div>

            <div :if={@section == "web_search"} class="min-w-0 space-y-3">
              <.dm_select
                id="built-in-search-provider"
                autofocus
                name="settings[web_search][provider]"
                label="Search backend"
                options={@search_backends}
                value={@draft["web_search"]["provider"]}
              />
              <div
                :if={Map.has_key?(@search_urls, @draft["web_search"]["provider"])}
                class="grid gap-3 md:grid-cols-2"
              >
                <% provider = @draft["web_search"]["provider"] %>
                <.dm_select
                  id={"built-in-search-credential-#{provider}"}
                  name={"settings[#{provider}][credential_id]"}
                  label="Search credential"
                  prompt="Select a credential"
                  options={credential_options(@credentials, @draft[provider]["credential_id"])}
                  value={@draft[provider]["credential_id"]}
                />
                <.dm_input
                  id={"built-in-search-url-#{provider}"}
                  type="url"
                  name={"settings[#{provider}][base_url]"}
                  label="Search base URL"
                  value={@draft[provider]["base_url"]}
                  placeholder={@search_urls[provider]}
                />
              </div>
            </div>

            <div :if={Map.has_key?(@dedicated_backends, @section)} class="min-w-0 space-y-3">
              <% values = @draft[@section] %>
              <.dm_select
                id={"built-in-#{@section}-provider"}
                autofocus
                name={"settings[#{@section}][provider]"}
                label="Connection"
                options={[{"", "Use matching Web Search settings"} | @dedicated_backends[@section]]}
                value={values["provider"]}
              />
              <div :if={values["provider"] != ""} class="grid gap-3 md:grid-cols-2">
                <.dm_select
                  :if={values["provider"] != "firecrawl-free"}
                  id={"built-in-#{@section}-credential"}
                  name={"settings[#{@section}][credential_id]"}
                  label="Search credential"
                  prompt="Select a credential"
                  options={credential_options(@credentials, values["credential_id"])}
                  value={values["credential_id"]}
                />
                <.dm_input
                  id={"built-in-#{@section}-url"}
                  type="url"
                  name={"settings[#{@section}][base_url]"}
                  label="Search base URL"
                  value={values["base_url"]}
                  placeholder={
                    if @section == "tavily_search",
                      do: @search_urls["tavily"],
                      else: "https://api.firecrawl.dev"
                  }
                />
              </div>
            </div>

            <.dm_link
              :if={
                @draft["web_fetch"]["backend"] == "firecrawl" or
                  Map.has_key?(@search_urls, @draft["web_search"]["provider"]) or
                  (@section in ["tavily_search", "firecrawl_search"] and
                     @draft[@section]["provider"] in ["tavily", "firecrawl"])
              }
              navigate={~p"/settings/credentials"}
              class="inline-block text-sm"
            >
              Manage credentials
            </.dm_link>

            <div :if={@section == "browser"} class="min-w-0 space-y-3">
              <div class="grid gap-3 md:grid-cols-2">
                <.dm_input
                  id="built-in-browser-port"
                  autofocus
                  type="number"
                  name="settings[browser][port]"
                  label="Local CDP port"
                  min="1"
                  max="65535"
                  required
                  value={@draft["browser"]["port"]}
                />
                <.dm_input
                  id="built-in-browser-idle"
                  type="number"
                  name="settings[browser][idle_timeout_seconds]"
                  label="Idle shutdown (seconds)"
                  helper="Applies to browsers started by this host. Set to 0 for manual shutdown."
                  min="0"
                  max="4294967"
                  required
                  value={@draft["browser"]["idle_timeout_seconds"]}
                />
              </div>
              <.dm_input
                id="built-in-browser-startup"
                name="settings[browser][startup_command]"
                label="Startup command"
                placeholder={"chromium --headless --remote-debugging-port=#{@draft["browser"]["port"]} --user-data-dir=.local/share/synapsis/chromium"}
                helper="Runs on demand when the local CDP port is unavailable. Leave blank to use an existing browser."
                value={@draft["browser"]["startup_command"]}
              />
            </div>
          </.dm_form>
        </:body>
        <:footer>
          <.dm_btn type="button" variant="ghost" command="close" commandfor="built-in-tool-modal">
            {if @section, do: "Cancel", else: "Close"}
          </.dm_btn>
          <.dm_btn
            :if={@section}
            type="submit"
            form="built-in-tool-settings"
            variant="primary"
            phx-disable-with="Saving…"
          >
            Save changes
          </.dm_btn>
        </:footer>
      </.dm_modal>
    </div>
    """
  end
end
