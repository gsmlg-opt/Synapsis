defmodule SynapsisWeb.ProviderLive.IndexTest do
  use SynapsisWeb.ConnCase
  import SynapsisWeb.ReactFormHelpers

  test "an open provider list refreshes after another page adds and deletes a provider", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/settings/providers")
    {:ok, provider} = Synapsis.Providers.create(%{name: "live-provider", type: "openai"})
    Phoenix.PubSub.broadcast(Synapsis.PubSub, "providers:catalog", {:provider_catalog_changed})
    assert has_element?(view, "a[href='/settings/providers/#{provider.id}']", provider.name)
    assert {:ok, _} = Synapsis.Providers.delete(provider.id)
    Phoenix.PubSub.broadcast(Synapsis.PubSub, "providers:catalog", {:provider_catalog_changed})
    refute has_element?(view, "a[href='/settings/providers/#{provider.id}']")
  end

  test "credential choices refresh while preserving a provider draft", %{conn: conn} do
    {:ok, credential} =
      Synapsis.Credentials.create(%{name: "Selected credential", key: "draft-secret-1234"})

    on_exit(fn -> Synapsis.Credentials.delete(credential.id) end)
    {:ok, view, _} = live(conn, ~p"/settings/providers/new")
    render_hook(view, "select_custom", %{"type" => "openai_responses"})
    assert has_element?(view, "select[name='credential_id'] option[value='']", "No credential")

    assert has_element?(
             view,
             "select[name='credential_id'] option[value='#{credential.id}']",
             credential.name
           )

    assert has_element?(view, "a[href='/settings/credentials']", "Manage Credentials")
    refute has_element?(view, "input[name='api_key']")

    react_form_change(view, "create-provider-form", %{
      "name" => "Unsaved provider",
      "base_url" => "https://draft.example/v1",
      "credential_id" => credential.id
    })

    {:ok, added} =
      Synapsis.Credentials.create(%{name: "Added elsewhere", key: "second-secret-5678"})

    on_exit(fn -> Synapsis.Credentials.delete(added.id) end)
    send(view.pid, {:provider_catalog_changed})

    assert has_element?(
             view,
             "select[name='credential_id'] option[value='#{added.id}']",
             added.name
           )

    [json] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-form-id='create-provider-form']")
      |> LazyHTML.attribute("data-initial-values")

    assert %{
             "name" => "Unsaved provider",
             "base_url" => "https://draft.example/v1",
             "credential_id" => id
           } = Formata.JSON.decode!(json)

    assert id == credential.id
    assert has_element?(view, "input[name='name'][value='Unsaved provider']")
    assert has_element?(view, "input[name='base_url'][value='https://draft.example/v1']")

    assert has_element?(
             view,
             "select[name='credential_id'] option[value='#{credential.id}'][selected]"
           )
  end

  setup do
    clear_providers()
    :ok
  end

  describe "provider index page" do
    test "mounts and renders heading", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/settings/providers")
      assert html =~ "Providers"
      assert has_element?(view, "h1", "Providers")
    end

    test "renders settings breadcrumb", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/providers")
      assert html =~ "Settings"
    end

    test "renders add provider link", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/providers")
      assert html =~ "+ Add Provider"
    end

    test "lists existing providers as grid cards", %{conn: conn} do
      create_provider(%{
        name: "test_provider_#{:rand.uniform(100_000)}",
        type: "anthropic",
        api_key_encrypted: "sk-test-key"
      })

      {:ok, _view, html} = live(conn, ~p"/settings/providers")
      assert html =~ "test_provider_"
      assert html =~ "anthropic"
    end

    test "new action shows preset grid", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/providers/new")
      assert html =~ "Select a Provider"
      assert html =~ "anthropic"
      assert html =~ "openai"
      assert html =~ "openrouter"
    end

    test "new action shows custom options", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/providers/new")
      assert html =~ "Custom"
      assert html =~ "OpenAI Responses"
      assert html =~ "Anthropic Compatible"
    end

    test "selecting a preset shows form with editable name", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/providers/new")

      html =
        view
        |> element(~s(button[phx-click="select_preset"][phx-value-name="anthropic"]))
        |> render_click()

      assert html =~ "Add anthropic"
      assert html =~ "Credential"
      assert html =~ ~s(value="anthropic")
      assert has_element?(view, ~s(select[name="credential_id"]))
    end

    test "selecting Backplane shows the provider form with an editable URL and optional credential",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/providers/new")

      html =
        view
        |> element(~s(button[phx-click="select_preset"][phx-value-name="backplane"]))
        |> render_click()

      assert html =~ "Add Backplane"
      assert html =~ "No credential"
      assert html =~ "http://localhost:4220/v1"
      assert has_element?(view, ~s(input[name="name"][value="backplane"]))

      assert has_element?(
               view,
               ~s(input[name="base_url"][value="https://backplane.gsmlg.net/v1"])
             )

      assert has_element?(view, ~s(select[name="credential_id"]))
      refute has_element?(view, ~s(input[name="api_key"]))
      assert {:ok, []} = Synapsis.Providers.list()
    end

    test "switching presets replaces the React mount and clears a rejected draft", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/providers/new")
      render_hook(view, "select_preset", %{"name" => "anthropic"})

      mount_id =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-form-id='create-provider-form']")
        |> LazyHTML.attribute("id")
        |> hd()

      react_form_submit(view, "create-provider-form", %{
        "name" => "",
        "credential_id" => ""
      })

      assert render(view) =~ "Failed to create provider"

      render_hook(view, "back_to_presets", %{})
      render_hook(view, "select_preset", %{"name" => "backplane"})

      form =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-form-id='create-provider-form']")

      refute LazyHTML.attribute(form, "id") == [mount_id]
      [json] = LazyHTML.attribute(form, "data-initial-values")
      assert %{"name" => "backplane", "credential_id" => ""} = Formata.JSON.decode!(json)
      refute has_element?(view, "input[name='api_key']")
    end

    test "creates a keyless Backplane provider and discovers models without authorization",
         %{conn: conn} do
      bypass = Gaoxy.Test.open()

      Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == []

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(%{"models" => [%{"slug" => "backplane-model"}]})
        )
      end)

      {:ok, view, _html} = live(conn, ~p"/settings/providers/new")

      view
      |> element(~s(button[phx-click="select_preset"][phx-value-name="backplane"]))
      |> render_click()

      view
      |> react_form_submit("create-provider-form", %{
        "name" => "backplane-dev",
        "base_url" => Gaoxy.Test.url(bypass, "/v1"),
        "credential_id" => ""
      })

      flash = assert_redirected(view, ~p"/settings/providers")

      assert flash["info"] ==
               "Provider created; model suggestions loaded. Import models in Manage Models."

      assert {:ok, provider} = Synapsis.Providers.get_by_name("backplane-dev")
      assert provider.type == "openai_responses"
      assert provider.preset == "backplane"
      assert provider.base_url == Gaoxy.Test.url(bypass, "/v1")
      assert is_nil(provider.api_key_encrypted)
      assert [%{"id" => "backplane-model"}] = provider.config["available_models"]
    end

    test "selecting custom shows form with editable base_url", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/providers/new")

      html =
        view
        |> element(~s(button[phx-click="select_custom"][phx-value-type="openai_responses"]))
        |> render_click()

      assert html =~ "New OpenAI Responses"
      assert html =~ ~s(name="base_url")
    end

    test "back button returns to preset grid", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/providers/new")

      view
      |> element(~s(button[phx-click="select_preset"][phx-value-name="anthropic"]))
      |> render_click()

      html =
        view
        |> element(~s(button[phx-click="back_to_presets"]))
        |> render_click()

      assert html =~ "Select a Provider"
    end

    test "preset can be created with custom name", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/providers/new")

      view
      |> element(~s(button[phx-click="select_preset"][phx-value-name="anthropic"]))
      |> render_click()

      view
      |> react_form_submit("create-provider-form", %{
        "name" => "my-anthropic",
        "credential_id" => credential_id!("sk-test-123")
      })

      flash = assert_redirected(view, ~p"/settings/providers")
      assert flash["info"] == "Provider created"
      assert {:ok, provider} = Synapsis.Providers.get_by_name("my-anthropic")
      assert is_binary(provider.credential_id)
      assert provider.api_key_encrypted == "sk-test-123"
    end

    test "created provider survives a fresh page load from the config file", %{conn: conn} do
      name = "persisted-provider-#{:rand.uniform(100_000)}"
      {:ok, view, _html} = live(conn, ~p"/settings/providers/new")

      view
      |> element(~s(button[phx-click="select_preset"][phx-value-name="anthropic"]))
      |> render_click()

      view
      |> react_form_submit("create-provider-form", %{
        "name" => name,
        "credential_id" => credential_id!("sk-test-123")
      })

      assert_redirected(view, ~p"/settings/providers")
      :ok = Synapsis.Config.Store.reload(:provider)

      {:ok, _view, html} = live(conn, ~p"/settings/providers")
      assert html =~ name
    end

    test "same preset can be added twice with different names", %{conn: conn} do
      # Create first
      {:ok, view, _html} = live(conn, ~p"/settings/providers/new")

      view
      |> element(~s(button[phx-click="select_preset"][phx-value-name="anthropic"]))
      |> render_click()

      view
      |> react_form_submit("create-provider-form", %{
        "name" => "anthropic-work",
        "credential_id" => credential_id!("sk-work")
      })

      # Create second
      {:ok, view2, _html} = live(conn, ~p"/settings/providers/new")

      view2
      |> element(~s(button[phx-click="select_preset"][phx-value-name="anthropic"]))
      |> render_click()

      view2
      |> react_form_submit("create-provider-form", %{
        "name" => "anthropic-personal",
        "credential_id" => credential_id!("sk-personal")
      })

      flash = assert_redirected(view2, ~p"/settings/providers")
      assert flash["info"] == "Provider created"
    end

    test "duplicate name shows error", %{conn: conn} do
      {:ok, _} =
        Synapsis.Providers.create(%{
          name: "taken-name",
          type: "anthropic",
          api_key_encrypted: "sk-key"
        })

      {:ok, view, _html} = live(conn, ~p"/settings/providers/new")

      view
      |> element(~s(button[phx-click="select_preset"][phx-value-name="anthropic"]))
      |> render_click()

      html =
        view
        |> react_form_submit("create-provider-form", %{
          "name" => "taken-name",
          "credential_id" => credential_id!("sk-other")
        })

      assert html =~ "Name already taken"
    end

    test "custom provider creation with base_url", %{conn: conn} do
      bypass = Gaoxy.Test.open()
      Gaoxy.Test.verify_and_close!(bypass)

      {:ok, view, _html} = live(conn, ~p"/settings/providers/new")

      view
      |> element(~s(button[phx-click="select_custom"][phx-value-type="openai_responses"]))
      |> render_click()

      view
      |> react_form_submit("create-provider-form", %{
        "name" => "my-local-llm",
        "base_url" => String.trim_trailing(Gaoxy.Test.url(bypass), "/"),
        "credential_id" => credential_id!("none")
      })

      flash = assert_redirected(view, ~p"/settings/providers")
      assert flash["info"] == "Provider created; model loading failed"

      assert {:ok, provider} = Synapsis.Providers.get_by_name("my-local-llm")
      assert provider.base_url == String.trim_trailing(Gaoxy.Test.url(bypass), "/")
      assert provider.type == "openai_responses"
      refute Map.has_key?(provider.config, "available_models")
      assert {:ok, _config} = Synapsis.Provider.Registry.get("my-local-llm")
    end

    test "custom compatible provider creation loads models", %{conn: conn} do
      bypass = Gaoxy.Test.open()

      Gaoxy.Test.expect_once(bypass, "GET", "/v1/models", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Formata.JSON.encode!(%{"data" => [%{"id" => "model-a"}]}))
      end)

      {:ok, view, _html} = live(conn, ~p"/settings/providers/new")

      view
      |> element(~s(button[phx-click="select_custom"][phx-value-type="openai_responses"]))
      |> render_click()

      view
      |> react_form_submit("create-provider-form", %{
        "name" => "my-compatible-llm",
        "base_url" => Gaoxy.Test.url(bypass, "/v1"),
        "credential_id" => credential_id!("sk-test")
      })

      flash = assert_redirected(view, ~p"/settings/providers")

      assert flash["info"] ==
               "Provider created; model suggestions loaded. Import models in Manage Models."

      {:ok, provider} = Synapsis.Providers.get_by_name("my-compatible-llm")
      assert [%{"id" => "model-a"}] = provider.config["available_models"]
    end

    test "delete_provider event removes provider from grid", %{conn: conn} do
      name = "prov_del_#{:rand.uniform(100_000)}"

      provider =
        create_provider(%{
          name: name,
          type: "anthropic",
          api_key_encrypted: "sk-test-key"
        })

      {:ok, view, html} = live(conn, ~p"/settings/providers")
      assert html =~ name

      # dm_btn with confirm= generates two buttons with phx-click, use render_hook instead
      render_hook(view, "delete_provider", %{"id" => provider.id})

      refute render(view) =~ name
    end

    test "shows enabled badge for enabled provider", %{conn: conn} do
      create_provider(%{
        name: "enabled_prov_#{:rand.uniform(100_000)}",
        type: "anthropic",
        api_key_encrypted: "sk-key",
        enabled: true
      })

      {:ok, view, _html} = live(conn, ~p"/settings/providers")
      assert has_element?(view, ".badge.badge-success", "Enabled")
    end

    test "shows disabled badge for disabled provider", %{conn: conn} do
      create_provider(%{
        name: "disabled_prov_#{:rand.uniform(100_000)}",
        type: "openai_compat",
        api_key_encrypted: "sk-key",
        enabled: false
      })

      {:ok, view, _html} = live(conn, ~p"/settings/providers")
      assert has_element?(view, ".badge.badge-error", "Disabled")
    end

    test "shows base_url when set", %{conn: conn} do
      create_provider(%{
        name: "url_prov_#{:rand.uniform(100_000)}",
        type: "openai_compat",
        api_key_encrypted: "sk-key",
        base_url: "https://custom.api.example.com"
      })

      {:ok, _view, html} = live(conn, ~p"/settings/providers")
      assert html =~ "https://custom.api.example.com"
    end

    test "form is hidden on index action", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/providers")
      refute html =~ "Select a Provider"
    end

    test "delete_provider with nonexistent id shows error flash", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/providers")
      html = render_hook(view, "delete_provider", %{"id" => Ecto.UUID.generate()})
      assert html =~ "Failed to delete provider"
    end

    test "empty state message shown when no providers", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/providers")
      assert html =~ "No providers configured"
    end
  end

  # ADR-006 C4: providers live in the file-backed Config.Store, not Ecto.
  defp create_provider(attrs) do
    {:ok, provider} = Synapsis.Providers.create(attrs)
    provider
  end

  defp clear_providers do
    {:ok, providers} = Synapsis.Providers.list()
    Enum.each(providers, fn p -> Synapsis.Providers.delete(p.id) end)
  end

  defp credential_id!(key) do
    {:ok, credential} =
      Synapsis.Credentials.create(%{name: "Test credential #{Ecto.UUID.generate()}", key: key})

    on_exit(fn -> Synapsis.Credentials.delete(credential.id) end)
    credential.id
  end
end
