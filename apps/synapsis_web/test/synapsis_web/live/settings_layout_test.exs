defmodule SynapsisWeb.SettingsLayoutTest do
  use SynapsisWeb.ConnCase

  alias Synapsis.{Providers, Skills}

  setup do
    Synapsis.DataCase.reset_memory_store()
    :ok
  end

  @static_settings_paths [
    "/settings",
    "/settings/credentials",
    "/settings/providers",
    "/settings/providers/new",
    "/settings/models",
    "/settings/memory",
    "/settings/memory/records",
    "/settings/skills"
  ]

  test "general settings pages use the full content area and shared navigation", %{
    conn: conn
  } do
    dynamic_paths = create_dynamic_settings_paths()

    for path <- @static_settings_paths ++ dynamic_paths do
      {:ok, view, _html} = live(conn, path)

      assert has_element?(view, "[data-testid='settings-sidebar']"),
             "expected settings sidebar on #{path}"

      assert has_element?(view, "nav[data-testid='settings-sidebar'].h-full.bg-secondary"),
             "expected settings sidebar to use the full-height left rail on #{path}"

      assert has_element?(
               view,
               "[data-testid='settings-sidebar'] a[href='/settings/tools']",
               "Tools"
             ),
             "expected Tools menu item on #{path}"

      assert has_element?(
               view,
               "[data-testid='settings-layout'].h-full > main.flex-1.min-w-0.overflow-y-auto"
             ),
             "expected a flexible content area on #{path}"

      refute has_element?(view, "[data-testid='settings-layout'] > main > .mx-auto"),
             "expected no centered width cap on #{path}"

      for navigation <- ["settings-sidebar", "settings-mobile-nav"] do
        assert has_element?(
                 view,
                 "[data-testid='#{navigation}'] a[href='/settings/skills']",
                 "Skills"
               ),
               "expected Skills menu item in #{navigation} on #{path}"
      end
    end
  end

  test "desktop settings navigation exposes the DuskMoon collapse control", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    assert has_element?(
             view,
             "#settings-sidebar[phx-hook='DuskmoonLeftMenu'][data-storage-key='synapsis:settings-sidebar-collapsed'] button[data-left-menu-toggle][aria-expanded='true'][aria-controls='settings-sidebar-scroll']"
           )

    assert has_element?(
             view,
             "#settings-sidebar-scroll a[aria-current='page'] [data-left-menu-label]",
             "General"
           )

    refute has_element?(view, "[data-testid='settings-mobile-nav'] [data-left-menu-toggle]")
  end

  test "old Agent links redirect to the current pages", %{conn: conn} do
    id = Ecto.UUID.generate()

    for {old, new} <- [
          {"/agent/tools", "/agent/toolsets"},
          {"/agent/tools/new", "/agent/toolsets/new"},
          {"/agent/tools/#{id}/edit", "/agent/toolsets/#{id}/edit"},
          {"/agent/skills", "/settings/skills"},
          {"/agent/skills/#{id}/edit", "/settings/skills/#{id}"},
          {"/agent/memory", "/settings/memory/records"},
          {"/agent/memory/new", "/settings/memory/records/new"},
          {"/agent/memory/#{id}", "/settings/memory/records/#{id}"}
        ] do
      assert conn |> get(old) |> redirected_to(302) == new
    end
  end

  test "credentials activates General and its inner menu entry", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings/credentials")

    for navigation <- ["settings-sidebar", "settings-mobile-nav"] do
      assert has_element?(
               view,
               "[data-testid='#{navigation}'] a[href='/settings'][aria-current='page']",
               "General"
             )

      refute has_element?(view, "[data-testid='#{navigation}'] a[href='/settings/credentials']")
    end

    assert has_element?(
             view,
             "[data-testid='general-settings-nav'] a[href='/settings/credentials'][aria-current='page']",
             "Credentials"
           )
  end

  test "settings appearance is active on the root settings page", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")

    assert has_element?(
             view,
             "[data-testid='general-settings-nav'] a[href='/settings'][aria-current='page']",
             "Appearance"
           )
  end

  test "nested settings pages activate their specific menu item", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings/providers/new")

    assert has_element?(
             view,
             "[data-testid='general-settings-nav'] a[href='/settings/providers'][aria-current='page']",
             "Providers"
           )

    refute has_element?(
             view,
             "[data-testid='general-settings-nav'] a[href='/settings'][aria-current='page']",
             "Appearance"
           )
  end

  test "skills activates its menu entry instead of appearance", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings/skills")

    for navigation <- ["settings-sidebar", "settings-mobile-nav"] do
      assert has_element?(
               view,
               "[data-testid='#{navigation}'] a[href='/settings/skills'][aria-current='page']",
               "Skills"
             )
    end

    refute has_element?(view, "[data-testid='general-settings-nav']")

    refute has_element?(
             view,
             "[data-testid='settings-sidebar'] a[href='/settings'][aria-current='page']"
           )
  end

  defp create_dynamic_settings_paths do
    {:ok, provider} =
      Providers.create(%{
        name: "layout-provider-#{System.unique_integer([:positive])}",
        type: "anthropic",
        api_key_encrypted: "test-key"
      })

    {:ok, skill} =
      Skills.create(%{
        name: "layout-skill-#{System.unique_integer([:positive])}",
        scope: "global",
        description: "Used by the settings layout test",
        system_prompt_fragment: "Keep layout tests focused."
      })

    [
      "/settings/providers/#{provider.id}",
      "/settings/skills/#{skill.id}"
    ]
  end
end
