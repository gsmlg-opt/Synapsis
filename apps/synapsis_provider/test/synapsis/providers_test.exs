defmodule Synapsis.ProvidersTest do
  use Synapsis.DataCase, async: false

  alias Synapsis.{Providers, ProviderConfig}
  alias Synapsis.Provider.Registry, as: ProviderRegistry

  # ADR-006 C4: providers persist in the global Config.Store; isolate per test.
  setup do
    Synapsis.DataCase.clear_config_store(:provider)
    Synapsis.DataCase.clear_config_store(:backplane)

    assert {:ok, _connection} =
             Synapsis.Config.Store.put(:backplane, %{"id" => "source-1", "enabled" => true})

    :ok
  end

  @valid_attrs %{
    name: "test-provider",
    type: "anthropic",
    api_key_encrypted: "sk-ant-test",
    enabled: true
  }

  describe "create/1" do
    test "creates provider and syncs to registry" do
      assert {:ok, %ProviderConfig{} = provider} = Providers.create(@valid_attrs)
      assert provider.name == "test-provider"
      assert provider.type == "anthropic"
      assert provider.api_key_encrypted == "sk-ant-test"

      # Verify synced to ETS
      assert {:ok, config} = ProviderRegistry.get("test-provider")
      assert config.api_key == "sk-ant-test"
      assert config.type == "anthropic"
    end

    test "normalizes an empty api key to no credential" do
      assert {:ok, provider} =
               Providers.create(%{
                 name: "keyless-openai",
                 type: "openai",
                 base_url: "http://localhost:4220/v1",
                 api_key_encrypted: ""
               })

      assert is_nil(provider.api_key_encrypted)
      assert {:ok, %{api_key: nil}} = ProviderRegistry.get("keyless-openai")
      assert :ok = Synapsis.Config.Store.reload(:provider)
      assert {:ok, raw} = Synapsis.Config.Store.get(:provider, provider.id)
      refute Map.has_key?(raw, "api_key_encrypted")
      assert {:ok, persisted} = Providers.get(provider.id)
      assert is_nil(persisted.api_key_encrypted)
    end

    test "returns error for invalid attrs" do
      assert {:error, %Ecto.Changeset{}} = Providers.create(%{name: "", type: ""})
    end

    test "returns error for duplicate name" do
      {:ok, _} = Providers.create(@valid_attrs)
      assert {:error, %Ecto.Changeset{}} = Providers.create(@valid_attrs)
    end
  end

  describe "get/1" do
    test "returns provider by id" do
      {:ok, provider} = Providers.create(@valid_attrs)
      assert {:ok, fetched} = Providers.get(provider.id)
      assert fetched.name == "test-provider"
    end

    test "returns error for missing id" do
      assert {:error, :not_found} = Providers.get(Ecto.UUID.generate())
    end
  end

  describe "get_by_name/1" do
    test "returns provider by name" do
      {:ok, _} = Providers.create(@valid_attrs)
      assert {:ok, fetched} = Providers.get_by_name("test-provider")
      assert fetched.type == "anthropic"
    end

    test "returns error for missing name" do
      assert {:error, :not_found} = Providers.get_by_name("nonexistent")
    end
  end

  describe "fallback_configured?/2" do
    test "requires a known built-in, environment setting, or explicit local config" do
      assert Providers.fallback_configured?("anthropic")
      assert Providers.fallback_configured?("google")
      assert Providers.fallback_configured?("local")

      assert Providers.fallback_configured?("custom-local", %{
               "providers" => %{"custom-local" => %{"baseURL" => "http://localhost:11434"}}
             })

      refute Providers.fallback_configured?("backplane-deleted")
      refute Providers.fallback_configured?("backplane-malformed", %{"providers" => "bad"})
    end
  end

  describe "list/1" do
    test "lists all providers" do
      {:ok, initial} = Providers.list()
      initial_count = length(initial)

      {:ok, _} = Providers.create(@valid_attrs)
      {:ok, _} = Providers.create(%{@valid_attrs | name: "other-provider", type: "google"})

      {:ok, providers} = Providers.list()
      assert length(providers) == initial_count + 2
    end

    test "filters by enabled" do
      {:ok, initial_enabled} = Providers.list(enabled: true)
      {:ok, initial_disabled} = Providers.list(enabled: false)

      {:ok, _} = Providers.create(@valid_attrs)
      {:ok, _} = Providers.create(%{@valid_attrs | name: "disabled-one", enabled: false})

      {:ok, enabled} = Providers.list(enabled: true)
      assert length(enabled) == length(initial_enabled) + 1
      assert Enum.any?(enabled, &(&1.name == "test-provider"))

      {:ok, disabled} = Providers.list(enabled: false)
      assert length(disabled) == length(initial_disabled) + 1
      assert Enum.any?(disabled, &(&1.name == "disabled-one"))
    end

    test "returns providers as list" do
      {:ok, providers} = Providers.list()
      assert is_list(providers)
    end
  end

  describe "update/2" do
    test "updates provider and syncs registry" do
      {:ok, provider} = Providers.create(@valid_attrs)

      assert {:ok, updated} = Providers.update(provider.id, %{base_url: "https://custom.api.com"})
      assert updated.base_url == "https://custom.api.com"

      # Verify registry is updated
      {:ok, config} = ProviderRegistry.get("test-provider")
      assert config.base_url == "https://custom.api.com"
    end

    test "successful provider and managed-source renames remove stale registry keys" do
      assert {:ok, local} = Providers.create(@valid_attrs)
      assert {:ok, renamed_local} = Providers.update(local.id, %{name: "renamed-local"})

      assert renamed_local.name == "renamed-local"
      assert {:error, :not_found} = Providers.runtime_config(local.name)
      assert {:ok, %{provider_id: provider_id}} = Providers.runtime_config(renamed_local.name)
      assert provider_id == local.id

      assert {:ok, _connection} =
               Synapsis.Config.Store.put(:backplane, %{"id" => "source-2", "enabled" => true})

      assert {:ok, managed} =
               Providers.create(%{
                 name: "managed-old-name",
                 type: "openai",
                 config: %{
                   "managed_by" => "backplane",
                   "backplane_source_id" => "source-1",
                   "backplane_available" => true
                 }
               })

      renamed_config = Map.put(managed.config, "backplane_source_id", "source-2")

      assert {:ok, renamed_managed} =
               Providers.update(managed.id, %{
                 name: "managed-new-name",
                 config: renamed_config
               })

      assert {:error, :not_found} = Providers.runtime_config(managed.name)

      assert {:ok, %{provider_id: managed_id}} =
               Providers.runtime_config(renamed_managed.name)

      assert managed_id == managed.id
      assert renamed_managed.config["backplane_source_id"] == "source-2"
    end

    test "disabling provider unregisters from registry" do
      {:ok, provider} = Providers.create(@valid_attrs)
      assert {:ok, _} = ProviderRegistry.get("test-provider")

      {:ok, _} = Providers.update(provider.id, %{enabled: false})
      assert {:error, :not_found} = ProviderRegistry.get("test-provider")
    end

    test "Backplane availability controls runtime registration independently of local enabled" do
      {:ok, provider} =
        Providers.create(
          Map.merge(@valid_attrs, %{
            name: "managed-provider",
            config: %{
              "managed_by" => "backplane",
              "backplane_source_id" => "source-1",
              "backplane_available" => true
            }
          })
        )

      assert Providers.runtime_available?(provider)
      assert {:ok, _config} = ProviderRegistry.get(provider.name)

      assert {:ok, unavailable} =
               Providers.update(provider.id, %{
                 config: Map.put(provider.config, "backplane_available", false)
               })

      refute Providers.runtime_available?(unavailable)
      assert unavailable.enabled
      assert {:error, :not_found} = ProviderRegistry.get(provider.name)

      assert {:ok, restored} =
               Providers.update(provider.id, %{
                 config: Map.put(unavailable.config, "backplane_available", true)
               })

      assert Providers.runtime_available?(restored)
      assert {:ok, _config} = ProviderRegistry.get(provider.name)

      assert {:ok, local} =
               Providers.create(
                 Map.merge(@valid_attrs, %{
                   name: "local-provider",
                   config: %{"backplane_available" => false}
                 })
               )

      assert Providers.runtime_available?(local)
      assert {:ok, _config} = ProviderRegistry.get(local.name)
    end

    test "managed providers require an enabled persisted Backplane connection" do
      source_id = "source-runtime-connection"

      assert {:ok, _connection} =
               Synapsis.Config.Store.put(:backplane, %{"id" => source_id, "enabled" => true})

      assert {:ok, provider} =
               Providers.create(
                 Map.merge(@valid_attrs, %{
                   name: "connection-guarded-provider",
                   config: %{
                     "managed_by" => "backplane",
                     "backplane_source_id" => source_id,
                     "backplane_available" => true
                   }
                 })
               )

      assert Providers.runtime_available?(provider)

      assert {:ok, _connection} =
               Synapsis.Config.Store.put(:backplane, %{"id" => source_id, "enabled" => false})

      refute Providers.runtime_available?(provider)
      assert {:error, :provider_unavailable} = Providers.runtime_config(provider.name)
      assert {:error, :not_found} = ProviderRegistry.get(provider.name)

      assert :ok = Synapsis.Config.Store.delete(:backplane, source_id)
      refute Providers.runtime_available?(provider)
    end

    test "managed providers reject blocked or malformed model runtime surfaces" do
      source_id = "source-runtime-model-block"

      assert {:ok, _connection} =
               Synapsis.Config.Store.put(:backplane, %{
                 "id" => source_id,
                 "enabled" => true,
                 "metadata_json" =>
                   Formata.JSON.encode!(%{"runtime_blocked_surfaces" => ["models"]})
               })

      assert {:ok, provider} =
               Providers.create(
                 Map.merge(@valid_attrs, %{
                   name: "surface-guarded-provider",
                   config: %{
                     "managed_by" => "backplane",
                     "backplane_source_id" => source_id,
                     "backplane_available" => true
                   }
                 })
               )

      refute Providers.runtime_available?(provider)
      assert {:error, :provider_unavailable} = Providers.runtime_config(provider.name)

      assert {:ok, _connection} =
               Synapsis.Config.Store.put(:backplane, %{
                 "id" => source_id,
                 "enabled" => true,
                 "metadata_json" => "{not-json"
               })

      refute Providers.runtime_available?(provider)

      assert {:ok, _connection} =
               Synapsis.Config.Store.put(:backplane, %{
                 "id" => source_id,
                 "enabled" => true,
                 "metadata_json" => Formata.JSON.encode!(%{"runtime_blocked_surfaces" => [123]})
               })

      refute Providers.runtime_available?(provider)
    end

    test "managed providers fail closed for non-object source metadata JSON" do
      source_id = "source-non-object-metadata"

      assert {:ok, _connection} =
               Synapsis.Config.Store.put(:backplane, %{
                 "id" => source_id,
                 "enabled" => true,
                 "metadata_json" => "[]"
               })

      assert {:ok, provider} =
               Providers.create(
                 Map.merge(@valid_attrs, %{
                   name: "non-object-metadata-provider",
                   config: %{
                     "managed_by" => "backplane",
                     "backplane_source_id" => source_id,
                     "backplane_available" => true
                   }
                 })
               )

      for encoded <- ["[]", "null", "true", "1", ~s("metadata")] do
        assert {:ok, _connection} =
                 Synapsis.Config.Store.put(:backplane, %{
                   "id" => source_id,
                   "enabled" => true,
                   "metadata_json" => encoded
                 })

        refute Providers.runtime_available?(provider)
        assert {:error, :provider_unavailable} = Providers.runtime_config(provider.name)
      end
    end

    test "returns error for missing provider" do
      assert {:error, :not_found} = Providers.update(Ecto.UUID.generate(), %{enabled: false})
    end

    test "returns changeset error for invalid update" do
      {:ok, provider} = Providers.create(@valid_attrs)
      assert {:error, %Ecto.Changeset{}} = Providers.update(provider.id, %{type: "invalid"})
    end

    test "failed persisted rename preserves the old runtime registration" do
      assert {:ok, provider} = Providers.create(@valid_attrs)

      :provider
      |> Synapsis.Config.Store.file_path()
      |> File.chmod!(0o400)

      assert {:error, {:persist_failed, _reason}} =
               Providers.update(provider.id, %{name: "failed-rename"})

      assert {:ok, %{name: "test-provider"}} = Providers.get(provider.id)
      assert {:ok, _runtime_config} = Providers.runtime_config(provider.name)
      assert {:error, :not_found} = Providers.runtime_config("failed-rename")
    end
  end

  describe "model_runtime_available?/2" do
    test "rejects a source-disabled Backplane model while accepting its enabled sibling" do
      provider = %ProviderConfig{
        enabled: true,
        config: %{
          "managed_by" => "backplane",
          "backplane_source_id" => "source-1",
          "backplane_available" => true,
          "enabled_models" => [],
          "backplane_models" => [
            %{
              "external_id" => "disabled-model",
              "source_available" => false,
              "backplane_available" => false
            },
            %{
              "external_id" => "enabled-model",
              "source_available" => true,
              "backplane_available" => true
            }
          ]
        }
      }

      refute Providers.model_runtime_available?(provider, "disabled-model")
      assert Providers.model_runtime_available?(provider, "enabled-model")
      refute Providers.model_runtime_available?(provider, "missing-model")
    end

    test "preserves local empty-means-all semantics and honors explicit local model selection" do
      provider = %ProviderConfig{enabled: true, config: %{"enabled_models" => []}}

      assert Providers.model_runtime_available?(provider, "any-local-model")

      restricted = %{provider | config: %{"enabled_models" => ["allowed-model"]}}
      assert Providers.model_runtime_available?(restricted, "allowed-model")
      refute Providers.model_runtime_available?(restricted, "other-model")

      refute Providers.model_runtime_available?(%{provider | enabled: false}, "any-local-model")
    end

    test "treats malformed Backplane model markers as unavailable without raising" do
      provider = %ProviderConfig{
        enabled: true,
        config: %{
          "managed_by" => "backplane",
          "backplane_source_id" => "source-1",
          "backplane_available" => true,
          "backplane_models" => %{"external_id" => "model-a"}
        }
      }

      refute Providers.model_runtime_available?(provider, "model-a")

      malformed_entries = %{
        provider
        | config: %{
            "managed_by" => "backplane",
            "backplane_source_id" => "source-1",
            "backplane_available" => true,
            "backplane_models" => [nil, "model-a", %{}, %{"external_id" => "model-a"}]
          }
      }

      refute Providers.model_runtime_available?(malformed_entries, "model-a")
    end
  end

  describe "refresh_models/1" do
    test "loads compatible provider models and stores them in config" do
      bypass = Gaoxy.Test.open()

      Gaoxy.Test.expect_once(bypass, "GET", "/v1/models", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Formata.JSON.encode!(%{"data" => [%{"id" => "model-a"}]}))
      end)

      {:ok, provider} =
        Providers.create(%{
          name: "compatible-provider",
          type: "openai",
          base_url: String.trim_trailing(Gaoxy.Test.url(bypass), "/"),
          api_key_encrypted: "sk-test"
        })

      assert {:ok, updated} = Providers.refresh_models(provider.id)
      assert [%{"id" => "model-a", "name" => "model-a"}] = updated.config["available_models"]
      assert {:ok, [%{id: "model-a"}]} = Providers.models_by_id(provider.id)
    end
  end

  describe "delete/1" do
    test "deletes provider and unregisters from registry" do
      {:ok, provider} = Providers.create(@valid_attrs)
      assert {:ok, _} = ProviderRegistry.get("test-provider")

      assert {:ok, _} = Providers.delete(provider.id)
      assert {:error, :not_found} = Providers.get(provider.id)
      assert {:error, :not_found} = ProviderRegistry.get("test-provider")
    end

    test "returns error for missing provider" do
      assert {:error, :not_found} = Providers.delete(Ecto.UUID.generate())
    end

    test "keeps the persisted provider registered when deletion cannot be persisted" do
      {:ok, provider} = Providers.create(@valid_attrs)
      on_exit(fn -> ProviderRegistry.unregister(provider.name) end)

      :provider
      |> Synapsis.Config.Store.file_path()
      |> File.chmod!(0o400)

      assert {:error, {:persist_failed, _reason}} = Providers.delete(provider.id)
      assert {:ok, %{id: id}} = Providers.get(provider.id)
      assert id == provider.id
      assert {:ok, _runtime_config} = ProviderRegistry.get(provider.name)
    end
  end

  describe "authenticate/2" do
    test "updates api key" do
      {:ok, provider} = Providers.create(Map.delete(@valid_attrs, :api_key_encrypted))
      assert is_nil(provider.api_key_encrypted)

      {:ok, updated} = Providers.authenticate(provider.id, "new-api-key")
      assert updated.api_key_encrypted == "new-api-key"
    end

    test "returns error for missing provider" do
      assert {:error, :not_found} = Providers.authenticate(Ecto.UUID.generate(), "new-key")
    end
  end

  describe "clear_api_key/1" do
    test "clears a non-OAuth stored key in persistence and the runtime registry" do
      {:ok, provider} =
        Providers.create(%{
          name: "clear-key-provider",
          type: "openai",
          api_key_encrypted: "stored-api-key",
          config: %{"available_models" => [%{"id" => "cached-model"}]}
        })

      assert {:ok, updated} = Providers.clear_api_key(provider.id)
      assert is_nil(updated.api_key_encrypted)
      assert {:ok, persisted} = Providers.get(provider.id)
      assert is_nil(persisted.api_key_encrypted)
      assert {:ok, %{api_key: nil}} = ProviderRegistry.get(provider.name)
    end

    test "rejects OAuth providers without changing stored or runtime credentials" do
      {:ok, provider} =
        Providers.create(%{
          name: "oauth-clear-key-provider",
          type: "openai",
          api_key_encrypted: "stored-api-key",
          config: %{
            "auth_mode" => "oauth_device",
            "available_models" => [%{"id" => "cached-model"}],
            "oauth_tokens" => %{"access_token" => "oauth-token"}
          }
        })

      assert {:error, :oauth_provider} = Providers.clear_api_key(provider.id)
      assert {:ok, persisted} = Providers.get(provider.id)
      assert persisted.api_key_encrypted == "stored-api-key"
      assert {:ok, %{api_key: "oauth-token", oauth: true}} = ProviderRegistry.get(provider.name)
    end
  end

  describe "load_all_into_registry/0" do
    test "loads available providers and removes stale unavailable registrations" do
      {:ok, _} = Providers.create(@valid_attrs)
      {:ok, disabled} = Providers.create(%{@valid_attrs | name: "disabled-one", enabled: false})

      {:ok, unavailable} =
        Providers.create(
          Map.merge(@valid_attrs, %{
            name: "unavailable-one",
            config: %{
              "managed_by" => "backplane",
              "backplane_source_id" => "source-1",
              "backplane_available" => false
            }
          })
        )

      ProviderRegistry.unregister("test-provider")
      ProviderRegistry.register(disabled.name, %{type: "anthropic"})
      ProviderRegistry.register(unavailable.name, %{type: "anthropic"})

      Providers.load_all_into_registry()

      assert {:ok, _} = ProviderRegistry.get("test-provider")
      assert {:error, :not_found} = ProviderRegistry.get("disabled-one")
      assert {:error, :not_found} = ProviderRegistry.get("unavailable-one")
    end
  end

  describe "models/1" do
    test "filters discovered Backplane models through source and local availability" do
      bypass = Gaoxy.Test.open()

      Gaoxy.Test.stub(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(%{
            "models" => [%{"slug" => "disabled-model"}, %{"slug" => "enabled-model"}]
          })
        )
      end)

      assert {:ok, provider} =
               Providers.create(%{
                 name: "mixed-discovery-provider",
                 type: "openai",
                 base_url: String.trim_trailing(Gaoxy.Test.url(bypass), "/"),
                 enabled: true,
                 config: %{
                   "managed_by" => "backplane",
                   "backplane_source_id" => "source-1",
                   "backplane_available" => true,
                   "enabled_models" => ["disabled-model", "enabled-model"],
                   "available_models" => [
                     %{"id" => "disabled-model"},
                     %{"id" => "enabled-model"}
                   ],
                   "backplane_models" => [
                     %{
                       "external_id" => "disabled-model",
                       "source_available" => false,
                       "backplane_available" => false
                     },
                     %{
                       "external_id" => "enabled-model",
                       "source_available" => true,
                       "backplane_available" => true
                     }
                   ]
                 }
               })

      assert {:ok, [%{id: "enabled-model"}]} = Providers.models(provider.id)
      assert {:ok, [%{id: "enabled-model"}]} = Providers.fetch_models(provider)
      assert {:ok, [%{id: "enabled-model"}]} = Providers.models_for(provider.name)
      assert {:ok, [%{id: "enabled-model"}]} = Providers.models_by_id(provider.id)
    end

    test "keeps locally unchecked source models in the admin catalog and refreshed cache" do
      bypass = Gaoxy.Test.open()

      Gaoxy.Test.stub(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(%{
            "models" => [%{"slug" => "enabled-model"}, %{"slug" => "unchecked-model"}]
          })
        )
      end)

      assert {:ok, provider} =
               Providers.create(%{
                 name: "mixed-local-catalog-provider",
                 type: "openai",
                 base_url: String.trim_trailing(Gaoxy.Test.url(bypass), "/"),
                 enabled: true,
                 config: %{
                   "managed_by" => "backplane",
                   "backplane_source_id" => "source-1",
                   "backplane_available" => true,
                   "enabled_models" => ["enabled-model"],
                   "available_models" => [
                     %{"id" => "enabled-model"},
                     %{"id" => "unchecked-model"}
                   ],
                   "backplane_models" => [
                     %{
                       "external_id" => "enabled-model",
                       "source_available" => true,
                       "backplane_available" => true
                     },
                     %{
                       "external_id" => "unchecked-model",
                       "source_available" => true,
                       "backplane_available" => true
                     }
                   ]
                 }
               })

      assert {:ok, [%{id: "enabled-model"}, %{id: "unchecked-model"}]} =
               Providers.models_by_id(provider.id)

      assert {:ok, [%{id: "enabled-model"}]} = Providers.models_for(provider.name)

      assert {:ok, refreshed} = Providers.refresh_models(provider.id)

      assert [%{id: "enabled-model"}, %{id: "unchecked-model"}] =
               Providers.cached_models(refreshed)
    end

    test "rejects every model operation for an unavailable managed provider" do
      {:ok, provider} =
        Providers.create(%{
          name: "unavailable-model-provider",
          type: "anthropic",
          enabled: true,
          config: %{
            "managed_by" => "backplane",
            "backplane_source_id" => "source-1",
            "backplane_available" => false,
            "available_models" => [%{"id" => "cached-model"}]
          }
        })

      assert {:error, :provider_unavailable} = Providers.models(provider.id)
      assert {:error, :provider_unavailable} = Providers.models_for(provider.name)
      assert {:error, :provider_unavailable} = Providers.models_by_id(provider.id)
      assert {:error, :provider_unavailable} = Providers.fetch_models(provider)
      assert {:error, :provider_unavailable} = Providers.refresh_models(provider.id)
      assert {:error, :provider_unavailable} = Providers.test_connection(provider.id)
    end

    test "returns static models for anthropic provider" do
      {:ok, provider} = Providers.create(%{@valid_attrs | name: "models-test-provider"})
      assert {:ok, models} = Providers.models(provider.id)
      assert is_list(models)
      assert length(models) > 0
    end

    test "returns error for unknown provider id" do
      assert {:error, :not_found} = Providers.models(Ecto.UUID.generate())
    end

    test "loads keyless Backplane models without authorization" do
      bypass = Gaoxy.Test.open()

      Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
        headers = Map.new(conn.req_headers)
        refute Map.has_key?(headers, "authorization")

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(%{"models" => [%{"slug" => "backplane-model"}]})
        )
      end)

      preset = Enum.find(Providers.preset_providers(), &(&1.name == "backplane"))
      assert %{name: "backplane"} = preset

      attrs =
        preset
        |> Map.take([:name, :type])
        |> Map.put(:preset, "backplane")
        |> Map.put(:base_url, String.trim_trailing(Gaoxy.Test.url(bypass), "/"))

      assert {:ok, provider} = Providers.create(attrs)
      assert {:ok, [%{id: "backplane-model"}]} = Providers.models(provider.id)
    end
  end

  describe "test_connection/1" do
    test "returns ok status with models_count for anthropic provider" do
      {:ok, provider} = Providers.create(%{@valid_attrs | name: "tc-test-provider"})
      assert {:ok, %{status: :ok, models_count: count}} = Providers.test_connection(provider.id)
      assert count > 0
    end

    test "returns error for unknown provider id" do
      assert {:error, :not_found} = Providers.test_connection(Ecto.UUID.generate())
    end
  end

  describe "build_runtime_config/1 (via create + registry)" do
    test "preserves the explicit or legacy Backplane preset in the voice connection snapshot" do
      for {suffix, attrs} <- [
            {"saved", %{preset: "backplane"}},
            {"legacy", %{config: %{"preset" => "backplane"}}}
          ] do
        name = "live-gateway-" <> suffix

        {:ok, _} =
          Providers.create(
            Map.merge(
              %{
                name: name,
                type: "openai_responses",
                base_url: "https://gateway.example/v1",
                api_key_encrypted: "gateway-token"
              },
              attrs
            )
          )

        assert {:ok, %{preset: "backplane"} = runtime} = Providers.runtime_config(name)

        assert {:ok, %{websocket_url: "wss://gateway.example/v1/live/sessions"}} =
                 Synapsis.Provider.OpenAILive.connection(runtime, "voice/gpt-live-1.1")
      end
    end

    test "config with known atom keys are atomized safely" do
      # base_url is a known atom — should be present in runtime config as atom key
      {:ok, _provider} =
        Providers.create(%{
          @valid_attrs
          | name: "atom-test-provider"
        })

      {:ok, config} = ProviderRegistry.get("atom-test-provider")
      assert Map.has_key?(config, :api_key)
      assert Map.has_key?(config, :type)
      assert config.type == "anthropic"
    end

    test "uses correct default base_url for openai_compat type when none set" do
      {:ok, _} =
        Providers.create(%{
          name: "openai-compat-default-url-test",
          type: "openai_compat",
          api_key_encrypted: "sk-test",
          enabled: true
        })

      {:ok, config} = ProviderRegistry.get("openai-compat-default-url-test")
      assert config.base_url == "https://api.openai.com"
    end

    test "config with unknown string keys does not raise" do
      # Provider.config JSONB field with an unknown key — safe_to_atom uses to_existing_atom
      # so unknown atoms stay as strings rather than polluting the atom table
      {:ok, _provider} =
        Providers.create(%{
          name: "unknown-key-provider",
          type: "anthropic",
          api_key_encrypted: "sk-test",
          enabled: true,
          config: %{"unk_key_#{:rand.uniform(999_999_999)}" => "value"}
        })

      # The registry should be reachable and contain known atom keys
      {:ok, config} = ProviderRegistry.get("unknown-key-provider")
      assert is_map(config)
      assert Map.has_key?(config, :api_key)
      assert Map.has_key?(config, :type)
    end
  end

  describe "default_base_url/1" do
    test "returns correct URLs for all known providers" do
      assert Providers.default_base_url("anthropic") == "https://api.anthropic.com"
      assert Providers.default_base_url("openai") == "https://api.openai.com"
      assert Providers.default_base_url("openai_compat") == "https://api.openai.com"
      assert Providers.default_base_url("google") == "https://generativelanguage.googleapis.com"
      assert Providers.default_base_url("groq") == "https://api.groq.com/openai"
      assert Providers.default_base_url("deepseek") == "https://api.deepseek.com"
      assert Providers.default_base_url("openrouter") == "https://openrouter.ai/api"
      assert Providers.default_base_url("local") == "http://localhost:11434"
    end

    test "returns nil for unknown provider" do
      assert is_nil(Providers.default_base_url("unknown"))
      assert is_nil(Providers.default_base_url(""))
    end
  end

  describe "default_model/1" do
    test "returns correct models for known providers" do
      assert Providers.default_model("anthropic") == "claude-sonnet-4-6"
      assert Providers.default_model("openai") == "gpt-4.1"
      assert Providers.default_model("google") == "gemini-2.5-flash"
    end

    test "returns gpt-4.1 fallback for unknown provider" do
      assert Providers.default_model("unknown") == "gpt-4.1"
      assert Providers.default_model("local") == "gpt-4.1"
    end
  end

  describe "env_var_name/1" do
    test "returns correct env var names for known providers" do
      assert Providers.env_var_name("anthropic") == "ANTHROPIC_API_KEY"
      assert Providers.env_var_name("openai") == "OPENAI_API_KEY"
      assert Providers.env_var_name("google") == "GOOGLE_API_KEY"
    end

    test "returns nil for unknown provider" do
      assert is_nil(Providers.env_var_name("unknown"))
      assert is_nil(Providers.env_var_name("local"))
    end

    test "returns nil for empty string" do
      assert is_nil(Providers.env_var_name(""))
    end

    test "returns nil for providers without dedicated env vars" do
      assert is_nil(Providers.env_var_name("groq"))
      assert is_nil(Providers.env_var_name("deepseek"))
      assert is_nil(Providers.env_var_name("openai_compat"))
    end

    test "returns env var for openrouter" do
      assert Providers.env_var_name("openrouter") == "OPENROUTER_API_KEY"
    end
  end

  describe "environment provider helpers" do
    test "uses ANTHROPIC_AUTH_TOKEN when ANTHROPIC_API_KEY is absent" do
      preserve_env(~w(ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN))
      System.delete_env("ANTHROPIC_API_KEY")
      System.put_env("ANTHROPIC_AUTH_TOKEN", "auth-token-test")

      assert Providers.env_api_key("anthropic") == "auth-token-test"
      assert Providers.env_configured?("anthropic")
    end

    test "uses Anthropic-compatible base URL and model overrides" do
      preserve_env(~w(ANTHROPIC_BASE_URL ANTHROPIC_MODEL ANTHROPIC_DEFAULT_OPUS_MODEL))
      System.put_env("ANTHROPIC_BASE_URL", "https://example.test/anthropic")
      System.put_env("ANTHROPIC_MODEL", "model-default")
      System.put_env("ANTHROPIC_DEFAULT_OPUS_MODEL", "model-expert")

      assert Providers.env_base_url("anthropic") == "https://example.test/anthropic"
      assert Providers.env_default_model("anthropic") == "model-default"
      assert Providers.env_model_for_tier("anthropic", :expert) == "model-expert"
    end

    test "maps Anthropic-compatible named providers to anthropic transport type" do
      assert Providers.provider_type("zhipu-coding") == "anthropic"
      assert Providers.provider_type("anthropic") == "anthropic"
      assert Providers.provider_type("openrouter") == "openrouter"
    end
  end

  describe "list/1 ordering" do
    test "returns providers ordered by name ascending" do
      {:ok, _} = Providers.create(%{@valid_attrs | name: "zulu-provider"})
      {:ok, _} = Providers.create(%{@valid_attrs | name: "alpha-provider", type: "openai"})
      {:ok, _} = Providers.create(%{@valid_attrs | name: "mike-provider", type: "google"})

      {:ok, providers} = Providers.list()
      names = Enum.map(providers, & &1.name)
      assert names == Enum.sort(names)
    end
  end

  describe "create/1 with disabled provider" do
    test "disabled provider is not synced to registry" do
      {:ok, provider} =
        Providers.create(%{@valid_attrs | name: "disabled-at-create", enabled: false})

      assert provider.enabled == false
      assert {:error, :not_found} = ProviderRegistry.get("disabled-at-create")
    end
  end

  describe "create/1 with custom base_url" do
    test "custom base_url overrides default in registry config" do
      {:ok, _} =
        Providers.create(%{
          name: "custom-url-provider",
          type: "anthropic",
          api_key_encrypted: "sk-test",
          enabled: true,
          base_url: "https://custom.example.com"
        })

      {:ok, config} = ProviderRegistry.get("custom-url-provider")
      assert config.base_url == "https://custom.example.com"
    end

    test "nil base_url uses default for provider type" do
      {:ok, _} =
        Providers.create(%{
          name: "nil-url-provider",
          type: "google",
          api_key_encrypted: "key",
          enabled: true,
          base_url: nil
        })

      {:ok, config} = ProviderRegistry.get("nil-url-provider")
      assert config.base_url == "https://generativelanguage.googleapis.com"
    end
  end

  describe "update/2 re-enabling provider" do
    test "re-enabling provider syncs it back to registry" do
      {:ok, provider} =
        Providers.create(%{@valid_attrs | name: "reenable-provider", enabled: false})

      assert {:error, :not_found} = ProviderRegistry.get("reenable-provider")

      {:ok, _} = Providers.update(provider.id, %{enabled: true})
      assert {:ok, config} = ProviderRegistry.get("reenable-provider")
      assert config.type == "anthropic"
    end
  end

  describe "authenticate/2 registry sync" do
    test "updates api key in registry" do
      {:ok, provider} = Providers.create(%{@valid_attrs | name: "auth-sync-provider"})
      {:ok, config_before} = ProviderRegistry.get("auth-sync-provider")
      assert config_before.api_key == "sk-ant-test"

      {:ok, _} = Providers.authenticate(provider.id, "new-secret-key")
      {:ok, config_after} = ProviderRegistry.get("auth-sync-provider")
      assert config_after.api_key == "new-secret-key"
    end
  end

  describe "default_base_url/1 edge cases" do
    test "returns nil for nil input" do
      assert is_nil(Providers.default_base_url(nil))
    end

    test "returns nil for empty string" do
      assert is_nil(Providers.default_base_url(""))
    end

    test "is case-sensitive" do
      assert is_nil(Providers.default_base_url("Anthropic"))
      assert is_nil(Providers.default_base_url("OPENAI"))
    end
  end

  describe "model_for_tier/2" do
    test "default tier returns same as default_model" do
      for provider <- ~w(anthropic openai google openrouter moonshot-ai zhipu-ai minimax-io) do
        assert Providers.model_for_tier(provider, :default) == Providers.default_model(provider)
      end
    end

    test "fast tier returns cheaper models for known providers" do
      assert Providers.model_for_tier("anthropic", :fast) == "claude-haiku-3-5-20241022"
      assert Providers.model_for_tier("openai", :fast) == "gpt-4.1-mini"
      assert Providers.model_for_tier("openai-sub", :fast) == "gpt-4.1-mini"
      assert Providers.model_for_tier("google", :fast) == "gemini-2.0-flash"
      assert Providers.model_for_tier("moonshot-ai", :fast) == "kimi-k2-turbo-preview"
      assert Providers.model_for_tier("moonshot-cn", :fast) == "kimi-k2-turbo-preview"
      assert Providers.model_for_tier("zhipu-ai", :fast) == "glm-4-flash"
      assert Providers.model_for_tier("zhipu-cn", :fast) == "glm-4-flash"
      assert Providers.model_for_tier("zhipu-coding", :fast) == "codegeex-4"
      assert Providers.model_for_tier("minimax-io", :fast) == "MiniMax-M1"
      assert Providers.model_for_tier("minimax-cn", :fast) == "MiniMax-M1"
      assert Providers.model_for_tier("openrouter", :fast) == "openai/gpt-4.1-mini"
    end

    test "expert tier returns most capable models for known providers" do
      assert Providers.model_for_tier("anthropic", :expert) == "claude-opus-4-6"
      assert Providers.model_for_tier("openai", :expert) == "o3"
      assert Providers.model_for_tier("openai-sub", :expert) == "o3"
      assert Providers.model_for_tier("google", :expert) == "gemini-2.5-pro"
      assert Providers.model_for_tier("moonshot-ai", :expert) == "kimi-k2-thinking"
      assert Providers.model_for_tier("zhipu-ai", :expert) == "glm-5.1"
      assert Providers.model_for_tier("zhipu-coding", :expert) == "glm-5.1"
      assert Providers.model_for_tier("minimax-io", :expert) == "MiniMax-M2.7"
      assert Providers.model_for_tier("openrouter", :expert) == "anthropic/claude-opus-4-6"
    end

    test "unknown provider returns fallback for fast" do
      assert Providers.model_for_tier("unknown", :fast) == "gpt-4.1-mini"
    end

    test "unknown provider returns fallback for expert" do
      assert Providers.model_for_tier("unknown", :expert) == "o3"
    end

    test "default tier arg is :default when omitted" do
      assert Providers.model_for_tier("anthropic") == Providers.default_model("anthropic")
    end
  end

  describe "model_tiers/1" do
    test "returns map with all three tiers" do
      tiers = Providers.model_tiers("anthropic")
      assert tiers.default == "claude-sonnet-4-6"
      assert tiers.fast == "claude-haiku-3-5-20241022"
      assert tiers.expert == "claude-opus-4-6"
    end

    test "returns correct tiers for openai" do
      tiers = Providers.model_tiers("openai")
      assert tiers.default == "gpt-4.1"
      assert tiers.fast == "gpt-4.1-mini"
      assert tiers.expert == "o3"
    end

    test "returns correct tiers for google" do
      tiers = Providers.model_tiers("google")
      assert tiers.default == "gemini-2.5-flash"
      assert tiers.fast == "gemini-2.0-flash"
      assert tiers.expert == "gemini-2.5-pro"
    end
  end

  describe "preset_providers/0" do
    test "returns a list of preset provider maps" do
      presets = Providers.preset_providers()
      assert is_list(presets)
      assert length(presets) > 0

      assert Enum.all?(
               presets,
               &(is_map(&1) and Map.has_key?(&1, :name) and Map.has_key?(&1, :type) and
                   Map.has_key?(&1, :base_url))
             )
    end

    test "includes known providers" do
      names = Providers.preset_providers() |> Enum.map(& &1.name)
      assert "anthropic" in names
      assert "openai" in names
      assert "openrouter" in names
    end

    test "includes Backplane as an opt-in OpenAI provider preset" do
      assert %{
               name: "backplane",
               label: "Backplane",
               type: "openai_responses",
               base_url: "https://backplane.gsmlg.net/v1",
               base_url_editable: true,
               api_key_required: false,
               discover_models: true
             } = Enum.find(Providers.preset_providers(), &(&1.name == "backplane"))
    end

    test "does not seed Backplane before the user adds it" do
      assert :ok = Providers.seed_defaults()
      assert {:error, :not_found} = Providers.get_by_name("backplane")
    end
  end

  describe "default_model/1 edge cases" do
    test "returns fallback for nil input" do
      assert Providers.default_model(nil) == "gpt-4.1"
    end

    test "returns fallback for empty string" do
      assert Providers.default_model("") == "gpt-4.1"
    end

    test "returns fallback for providers without specific default" do
      assert Providers.default_model("groq") == "gpt-4.1"
      assert Providers.default_model("deepseek") == "gpt-4.1"
    end

    test "returns openrouter default model" do
      assert Providers.default_model("openrouter") == "openai/gpt-4.1"
    end

    test "returns openai_compat default model" do
      assert Providers.default_model("openai_compat") == "gpt-4.1"
    end
  end

  defp preserve_env(vars) do
    previous = Map.new(vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {var, nil} -> System.delete_env(var)
        {var, value} -> System.put_env(var, value)
      end)
    end)
  end
end
