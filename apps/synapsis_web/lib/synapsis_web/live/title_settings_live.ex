defmodule SynapsisWeb.TitleSettingsLive do
  @moduledoc "Settings for automatic session title generation."
  use SynapsisWeb, :live_view

  alias Synapsis.Provider.TitleClient

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Session titles",
       title_settings: TitleClient.settings(),
       title_connections: TitleClient.connections(),
       title_error: nil
     )}
  end

  @impl true
  def handle_event("save_title_settings", params, socket) do
    case TitleClient.configure(params) do
      :ok ->
        {:noreply,
         socket
         |> assign(title_settings: TitleClient.settings(), title_error: nil)
         |> put_flash(:info, "Session title settings saved")}

      {:error, _} ->
        {:noreply,
         assign(socket, title_error: "Choose a Backplane connection and a valid endpoint slug.")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.settings_layout current_path="/settings/session-titles">
      <h1 class="text-3xl font-bold mb-6">Session titles</h1>
      <.dm_form
        for={%{}}
        id="session-title-settings"
        phx-submit="save_title_settings"
        class="max-w-xl space-y-4"
      >
        <.dm_input
          type="checkbox"
          id="title-enabled"
          name="enabled"
          label="Generate titles automatically"
          value={@title_settings["enabled"]}
        />
        <.dm_input
          type="select"
          id="title-provider"
          name="provider_id"
          label="Backplane connection"
          value={@title_settings["provider_id"]}
          options={[{"Select a connection", ""}] ++ Enum.map(@title_connections, &{&1.name, &1.id})}
        />
        <.dm_input
          id="title-endpoint"
          name="endpoint"
          label="Named endpoint (optional)"
          value={@title_settings["endpoint"] || ""}
        />
        <p :if={@title_error} role="alert" class="text-error">{@title_error}</p>
        <.dm_btn type="submit" variant="primary">Save title settings</.dm_btn>
      </.dm_form>
    </.settings_layout>
    """
  end
end
