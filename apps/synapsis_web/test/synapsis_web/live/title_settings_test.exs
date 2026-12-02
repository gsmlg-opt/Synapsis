defmodule SynapsisWeb.TitleSettingsTest do
  use SynapsisWeb.ConnCase
  alias Synapsis.Provider.TitleClient

  test "session titles has its own Settings menu entry", %{conn: conn} do
    {:ok, appearance, _} = live(conn, ~p"/settings")
    refute has_element?(appearance, "#session-title-settings")

    {:ok, titles, _} =
      appearance
      |> element("[data-testid='general-settings-nav'] a[href='/settings/session-titles']")
      |> render_click()
      |> follow_redirect(conn, ~p"/settings/session-titles")

    assert has_element?(titles, "h1", "Session titles")
    assert page_title(titles) =~ "Session titles"
    assert has_element?(titles, "#session-title-settings")

    assert has_element?(
             titles,
             "[data-testid='general-settings-nav'] a[href='/settings/session-titles'][aria-current='page']",
             "Session titles"
           )

    refute has_element?(titles, "#appearance-theme")
  end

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

    {:ok, view, _} = live(conn, ~p"/settings/session-titles")

    assert view
           |> form("#session-title-settings", %{
             "enabled" => "true",
             "provider_id" => provider.id,
             "endpoint" => "agent"
           })
           |> render_submit() =~ "Session title settings saved"

    assert %{"enabled" => true, "provider_id" => selected, "endpoint" => "agent"} =
             TitleClient.settings()

    assert selected == provider.id
    assert {:ok, settings} = Synapsis.Config.Store.get(:title_service, "session-titles")
    assert settings["provider_id"] == provider.id

    assert view
           |> form("#session-title-settings", %{
             "enabled" => "false",
             "provider_id" => provider.id,
             "endpoint" => "agent"
           })
           |> render_submit() =~ "Session title settings saved"

    assert TitleClient.settings()["enabled"] == false
  end
end
