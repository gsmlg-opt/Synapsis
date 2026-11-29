defmodule SynapsisWeb.TitleSettingsTest do
  use SynapsisWeb.ConnCase
  alias Synapsis.Provider.TitleClient

  test "settings persist explicit Backplane connection and named endpoint", %{conn: conn} do
    {:ok, provider} =
      Synapsis.Providers.create(%{
        name: "title-settings-provider",
        type: "openai",
        preset: "backplane",
        base_url: "http://127.0.0.1:1/backplane/v1"
      })

    on_exit(fn ->
      Synapsis.Config.Store.delete(:title_service, "session-titles")
      Synapsis.Providers.delete(provider.id)
    end)

    {:ok, view, _} = live(conn, "/settings")
    assert has_element?(view, "#session-title-settings")

    assert render_submit(view, "save_title_settings", %{
             "enabled" => "true",
             "provider_id" => provider.id,
             "endpoint" => "agent"
           }) =~ "Session title settings saved"

    assert %{"enabled" => true, "provider_id" => selected, "endpoint" => "agent"} =
             TitleClient.settings()

    assert selected == provider.id
    assert {:ok, settings} = Synapsis.Config.Store.get(:title_service, "session-titles")
    assert settings["provider_id"] == provider.id

    assert render_submit(view, "save_title_settings", %{
             "enabled" => "false",
             "provider_id" => provider.id,
             "endpoint" => "agent"
           }) =~ "Session title settings saved"

    assert TitleClient.settings()["enabled"] == false
  end
end
