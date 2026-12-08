defmodule Synapsis.Providers do
  @moduledoc "Public API for provider configuration management."

  # ADR-006 C4: provider configs persist in the file-backed Config.Store
  # (TOML), keyed by id. Records round-trip as `%ProviderConfig{}` structs
  # (the Config.Store struct-mapping pattern); the in-memory Provider.Registry
  # remains the runtime authority.
  alias Synapsis.{Config.Store, Credentials, Models, ProviderConfig}
  alias Synapsis.Encrypted.Binary, as: EncryptedBinary
  alias Synapsis.Provider.Registry, as: ProviderRegistry
  require Logger

  @store_type :provider
  @catalog_topic "providers:catalog"

  def subscribe, do: Phoenix.PubSub.subscribe(Synapsis.PubSub, @catalog_topic)

  def notify_changed do
    if Process.whereis(Synapsis.PubSub),
      do: Phoenix.PubSub.broadcast(Synapsis.PubSub, @catalog_topic, {:provider_catalog_changed})

    :ok
  end

  def create(attrs) do
    Store.with_write_lock(fn ->
      %ProviderConfig{}
      |> ProviderConfig.changeset(normalize_credential_attrs(attrs))
      |> check_unique_name(nil)
      |> persist()
    end)
  end

  def get(id) do
    case Store.get(@store_type, id) do
      {:ok, map} -> {:ok, to_struct(map)}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  def get_by_name(name) do
    case Enum.find(all(), &(&1.name == name)) do
      nil -> {:error, :not_found}
      provider -> {:ok, provider}
    end
  end

  @doc "Whether a persisted provider may participate in runtime operations."
  def runtime_available?(provider) when is_map(provider) do
    enabled = Map.get(provider, :enabled, Map.get(provider, "enabled", false))
    config = Map.get(provider, :config, Map.get(provider, "config", %{})) || %{}

    enabled and credential_available?(provider) and
      (not backplane_managed?(config) or
         (Map.get(config, "backplane_available", Map.get(config, :backplane_available)) !=
            false and
            backplane_connection_available?(config)))
  end

  def runtime_available?(_provider), do: false

  @doc "Whether an explicit credential reference can currently be resolved."
  def credential_available?(provider) do
    case Map.get(provider, :credential_id, Map.get(provider, "credential_id")) do
      nil -> true
      id -> match?({:ok, _}, Credentials.resolve(id))
    end
  end

  @doc false
  def authentication_generation(provider) do
    {provider.id, provider.updated_at, provider.enabled, provider.base_url,
     provider.credential_id,
     if(provider.credential_id, do: Credentials.version(provider.credential_id))}
  end

  @doc "Refresh authentication for a new request while preserving the caller's request settings."
  def refresh_runtime_auth(config) do
    case Map.get(config, :provider_id, Map.get(config, "provider_id")) do
      nil ->
        {:ok, config}

      id ->
        with {:ok, provider} <- get(id),
             :ok <- ensure_runtime_available(provider) do
          current = build_runtime_config(provider)

          {:ok,
           config
           |> Map.drop([:api_key, "api_key", :oauth, "oauth", :provider_name, "provider_name"])
           |> Map.put(:api_key, current.api_key)
           |> Map.put(:provider_name, provider.name)
           |> Map.put(:oauth, current[:oauth] == true)}
        else
          _ -> {:error, :provider_unavailable}
        end
    end
  end

  @doc false
  def credentials_changed(ids) do
    Store.list(@store_type)
    |> Enum.filter(&(&1["credential_id"] in ids))
    |> Enum.each(&(&1 |> to_struct() |> sync_to_registry()))

    notify_changed()

    case Application.get_env(:synapsis_provider, :credential_invalidation) do
      callback when is_function(callback, 1) -> callback.(ids)
      _ -> :ok
    end

    :ok
  end

  @doc "Whether a model may participate in runtime operations for a persisted provider."
  def model_runtime_available?(provider, model)
      when is_map(provider) and is_binary(model) and model != "" do
    # Callers may hold a provider struct from before a catalog edit or disable.
    # Resolve its stable identity again so stale state never revives a choice.
    current =
      case Map.get(provider, :id, Map.get(provider, "id")) do
        nil -> {:ok, provider}
        id -> get(id)
      end

    with {:ok, provider} <- current do
      config = Map.get(provider, :config, Map.get(provider, "config", %{})) || %{}

      runtime_available?(provider) and
        catalog_model_enabled?(provider, model) and
        source_model_available?(config, model)
    else
      {:error, :not_found} -> false
    end
  end

  def model_runtime_available?(_provider, _model), do: false

  defp catalog_model_enabled?(provider, model) do
    id = Map.get(provider, :id, Map.get(provider, "id"))
    config = Map.get(provider, :config, Map.get(provider, "config", %{})) || %{}
    {:ok, catalog} = Models.list(provider_id: id)

    if Map.get(config, "model_catalog_migrated", false) or catalog != [] do
      Enum.any?(catalog, &(&1.model == model and &1.enabled))
    else
      enabled = Map.get(config, "enabled_models", Map.get(config, :enabled_models, []))
      not is_list(enabled) or enabled == [] or model in enabled
    end
  end

  @doc "Available configured models, shared by settings, agent/session pickers and runtime."
  def configured_models do
    migrate_model_catalog()
    providers = Map.new(all(), &{&1.id, &1})
    {:ok, models} = Models.list(enabled: true)

    models
    |> Enum.flat_map(fn model ->
      case Map.get(providers, model.provider_id) do
        nil ->
          []

        provider ->
          if model_runtime_available?(provider, model.model) do
            [
              %{
                id: model.id,
                provider_id: provider.id,
                provider: provider.name,
                model: model.model,
                name: model.name || model.model,
                context_window: model.context_window
              }
            ]
          else
            []
          end
      end
    end)
    |> Enum.sort_by(&{&1.provider, &1.name, &1.model})
  end

  @doc """
  Read-only document selection projection. Unlike configured_models/0 this never
  migrates, imports or enables a model. Every saved provider UUID stays distinct.
  All rows, including ineligible rows, participate in the selection generation.
  """
  def document_model_snapshot do
    {:ok, providers} = list()
    {:ok, models} = Models.ordered()

    entries =
      Enum.map(providers, fn provider ->
        rows =
          models
          |> Enum.filter(&(&1.provider_id == provider.id))
          |> Enum.map(fn model ->
            %{
              record: model,
              available: model.enabled and model_runtime_available?(provider, model.model)
            }
          end)

        %{
          provider: provider,
          metadata: Synapsis.Provider.DocumentModels.metadata(provider),
          available: runtime_available?(provider),
          authentication_generation: authentication_generation(provider),
          models: rows
        }
      end)

    {:ok,
     %{revision: Synapsis.Provider.DocumentModels.revision(), providers: entries, models: models}}
  end

  @doc "Configured token context, with static metadata retained for legacy model pairs."
  def model_context_window(provider_name, model) do
    with {:ok, provider} <- get_by_name(provider_name),
         {:ok, configured} <- Models.get_by_identity(provider.id, model) do
      configured.context_window
    else
      _ -> static_context_window(model)
    end
  end

  @doc "Idempotently import legacy model choices without changing agent defaults."
  def migrate_model_catalog do
    providers = Enum.reject(all(), & &1.config["model_catalog_migrated"])

    with {:ok, sessions} <- legacy_sessions(providers) do
      Enum.reduce_while(providers, :ok, fn provider, :ok ->
        with {:ok, _} <- Models.import(provider.id, legacy_model_candidates(provider, sessions)),
             {:ok, _} <-
               update(provider.id, %{
                 config: Map.put(provider.config, "model_catalog_migrated", true)
               }) do
          {:cont, :ok}
        else
          error -> {:halt, error}
        end
      end)
    end
  end

  defp legacy_sessions([]), do: {:ok, []}
  defp legacy_sessions(_providers), do: Synapsis.Session.Store.list_metas()

  defp legacy_model_candidates(provider, sessions) do
    enabled = enabled_models(provider)
    cached = cached_models(provider)

    agent_models =
      Store.list(:agent)
      |> Enum.filter(&(&1["provider"] == provider.name))
      |> Enum.map(& &1["model"])
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    source_models =
      (provider.config["backplane_models"] || [])
      |> Enum.flat_map(fn
        %{"external_id" => id} -> [%{id: id}]
        _ -> []
      end)

    explicit_models =
      case provider.config["models"] do
        models when is_list(models) ->
          Enum.flat_map(models, fn
            id when is_binary(id) and id != "" -> [%{id: id}]
            %{id: id} = model when is_binary(id) -> [model]
            %{"id" => id} = model when is_binary(id) -> [normalize_model(model)]
            _ -> []
          end)

        _ ->
          []
      end

    environment_models =
      [:default, :fast, :expert]
      |> Enum.map(&env_model_for_tier(provider.name, &1))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    session_models =
      sessions
      |> Enum.filter(&(legacy_value(&1, :provider) == provider.name))
      |> Enum.flat_map(fn session ->
        case legacy_value(session, :model) do
          model when is_binary(model) and model != "" ->
            config = legacy_value(session, :config) || %{}

            context =
              legacy_value(config, :model_context_window) || legacy_value(config, :context_window)

            [%{id: model, context_window: positive_context(context, model)}]

          _ ->
            []
        end
      end)

    candidates =
      cached ++
        explicit_models ++
        source_models ++
        session_models ++ Enum.map(enabled ++ agent_models ++ environment_models, &%{id: &1})

    candidates =
      if candidates == [] and not backplane_managed?(provider.config) do
        model_suggestions(provider)
      else
        candidates
      end

    candidates
    |> Enum.uniq_by(& &1.id)
    |> Enum.map(fn candidate ->
      candidate
      |> Map.put(:context_window, positive_context(candidate[:context_window], candidate.id))
      |> Map.put(:enabled, enabled == [] or candidate.id in enabled)
    end)
  end

  defp legacy_value(map, key), do: Map.get(map, key, Map.get(map, to_string(key)))

  defp positive_context(value, _model) when is_integer(value) and value > 0, do: value
  defp positive_context(_value, model), do: static_context_window(model)

  defp static_context_window(model) do
    case Synapsis.Provider.ModelRegistry.get(model) do
      {:ok, metadata} -> metadata.context_window
      {:error, :unknown} -> 256_000
    end
  end

  @doc "Fetch a persisted provider only when it is available to runtime callers."
  def get_runtime_by_name(name) do
    case get_by_name(name) do
      {:ok, provider} ->
        if runtime_available?(provider),
          do: {:ok, provider},
          else: {:error, :provider_unavailable}

      {:error, :not_found} = error ->
        error
    end
  end

  @doc "Resolve the effective runtime config without reviving unavailable persisted records."
  def runtime_config(name) do
    case get_by_name(name) do
      {:ok, provider} ->
        if runtime_available?(provider) do
          {:ok, build_runtime_config(provider)}
        else
          ProviderRegistry.unregister(name)
          {:error, :provider_unavailable}
        end

      {:error, :not_found} ->
        ProviderRegistry.get(name)
    end
  end

  @doc "Validate a model against the persisted identity carried by a runtime config."
  def ensure_model_runtime_available(config, model) when is_map(config) do
    ensure_persisted_model_available(config, model)
  end

  defp ensure_persisted_model_available(config, model) do
    case Map.get(config, :provider_id, Map.get(config, "provider_id")) do
      nil ->
        :ok

      id ->
        case get(id) do
          {:ok, provider} ->
            if model_runtime_available?(provider, model),
              do: :ok,
              else: {:error, :model_unavailable}

          {:error, :not_found} ->
            {:error, :provider_unavailable}
        end
    end
  end

  def list(opts \\ []) do
    providers =
      all()
      |> Enum.sort_by(&(&1.name || ""))
      |> filter_enabled(Keyword.get(opts, :enabled))

    {:ok, providers}
  end

  defp all, do: @store_type |> Store.list() |> Enum.map(&to_struct/1)

  defp filter_enabled(providers, nil), do: providers

  defp filter_enabled(providers, enabled) when is_boolean(enabled),
    do: Enum.filter(providers, &(&1.enabled == enabled))

  def update(id, attrs) do
    Store.with_write_lock(fn ->
      with {:ok, provider} <- get(id),
           {:ok, updated} <-
             provider
             |> ProviderConfig.changeset(normalize_credential_attrs(Map.drop(attrs, [:id, "id"])))
             |> check_unique_name(id)
             |> persist(id) do
        if provider.name != updated.name, do: ProviderRegistry.unregister(provider.name)
        {:ok, updated}
      end
    end)
  end

  def delete(id) do
    Store.with_write_lock(fn ->
      with {:ok, provider} <- get(id),
           {:ok, dependencies} <- Store.provider_dependencies(id) do
        result = Store.delete_provider(id)
        runtime_result = cleanup_runtime(dependencies)
        if match?({:ok, _}, result), do: ProviderRegistry.unregister(provider.name)
        notify_changed()

        case {result, runtime_result} do
          {{:ok, _}, :ok} ->
            {:ok, provider}

          {{:error, {:provider_cleanup_failed, :provider, ^id, reason}}, _} ->
            {:error, reason}

          {{:error, _} = error, _} ->
            error

          {{:ok, _}, {:error, reason}} ->
            {:error, {:provider_runtime_cleanup_failed, reason}}
        end
      end
    end)
  end

  defp cleanup_runtime(removed) do
    case Application.get_env(:synapsis_provider, :provider_cleanup) do
      nil -> :ok
      cleanup when is_function(cleanup, 1) -> cleanup.(removed)
    end
  end

  def models(id) do
    with {:ok, provider} <- get(id),
         :ok <- ensure_runtime_available(provider),
         {:ok, mod} <- ProviderRegistry.module_for(provider.type) do
      config = build_runtime_config(provider)

      with {:ok, models} <- mod.models(config) do
        {:ok, filter_catalog_models(provider, models)}
      end
    end
  end

  @doc "Fetch available models for a provider by name."
  def models_for(provider_name) do
    with {:ok, provider} <- get_by_name(provider_name),
         :ok <- ensure_runtime_available(provider) do
      case cached_models(provider) do
        [] ->
          config = build_runtime_config(provider)

          with {:ok, models} <- Synapsis.Provider.Adapter.models(config) do
            {:ok, filter_runtime_models(provider, models)}
          end

        models ->
          {:ok, filter_runtime_models(provider, models)}
      end
    end
  end

  @doc "Fetch all available models for a provider by id."
  def models_by_id(id) do
    with {:ok, provider} <- get(id) do
      case cached_catalog(provider) do
        :miss ->
          config = build_runtime_config(provider)

          with {:ok, models} <- Synapsis.Provider.Adapter.models(config) do
            {:ok, filter_catalog_models(provider, models)}
          end

        result ->
          result
      end
    end
  end

  @doc "Read discoverable cached models without contacting the provider."
  def cached_catalog(provider) do
    with :ok <- ensure_runtime_available(provider) do
      case cached_models(provider) do
        [] -> :miss
        models -> {:ok, filter_catalog_models(provider, models)}
      end
    end
  end

  @doc "Refresh provider models from the provider's /models endpoint and cache them in config."
  def refresh_models(id) do
    with {:ok, provider} <- get(id),
         generation = authentication_generation(provider),
         :ok <- ensure_runtime_available(provider),
         {:ok, models} <- fetch_models(provider) do
      config =
        (provider.config || %{})
        |> Map.merge(%{
          "available_models" => Enum.map(models, &stringify_model/1),
          "models_refreshed_at" => DateTime.utc_now() |> DateTime.to_iso8601()
        })

      Store.with_write_lock(fn ->
        with :ok <- ensure_current_generation(provider, generation),
             do: update(id, %{config: config})
      end)
    end
  end

  @doc "Fetch provider models from the remote endpoint, bypassing any cached config."
  def fetch_models(provider) when is_map(provider) do
    generation = authentication_generation(provider)

    with :ok <- ensure_runtime_available(provider),
         {:ok, models} <-
           provider
           |> build_runtime_config()
           |> Map.put(:discover_models, true)
           |> Synapsis.Provider.Adapter.models(),
         :ok <- ensure_current_generation(provider, generation) do
      {:ok, filter_catalog_models(provider, models)}
    end
  end

  defp ensure_current_generation(provider, generation) do
    with {:ok, current} <- get(provider.id) do
      if runtime_available?(current) and
           authentication_generation(current) == generation,
         do: :ok,
         else: {:error, :provider_changed}
    end
  end

  @doc "Discovered or static provider metadata offered for explicit catalog import."
  def model_suggestions(%ProviderConfig{config: %{"available_models" => models}} = provider)
      when is_list(models),
      do: cached_models(provider)

  def model_suggestions(%ProviderConfig{preset: "backplane"}), do: []

  def model_suggestions(provider) do
    case cached_models(provider) do
      [] ->
        hint =
          String.downcase(
            Enum.join([provider.preset || "", provider.name || "", provider.base_url || ""], " ")
          )

        family =
          cond do
            String.contains?(hint, "moonshot") ->
              "moonshot"

            String.contains?(hint, "zhipu") or String.contains?(hint, "bigmodel") or
                String.contains?(hint, "z.ai") ->
              "zhipu"

            String.contains?(hint, "minimax") ->
              "minimax"

            true ->
              provider.type
          end

        Synapsis.Provider.ModelRegistry.list(family)

      models ->
        models
    end
  end

  @doc "Return cached discovered models for a provider."
  def cached_models(%ProviderConfig{config: config}), do: cached_models_from(config)
  def cached_models(%{"config" => config}), do: cached_models_from(config)
  def cached_models(_), do: []

  defp cached_models_from(%{"available_models" => models}) when is_list(models),
    do: Enum.map(models, &normalize_model/1)

  defp cached_models_from(_), do: []

  @doc "Return the list of enabled model IDs for a provider. Empty list means all models enabled."
  def enabled_models(%ProviderConfig{config: %{"enabled_models" => models}}) when is_list(models),
    do: models

  def enabled_models(_), do: []

  @doc "Return the first configured or cached model that is available at runtime."
  def first_runtime_model(provider) when is_map(provider) do
    {:ok, models} = Models.list(provider_id: provider.id, enabled: true)

    candidates =
      if models == [] and provider.config["model_catalog_migrated"] != true do
        case enabled_models(provider) do
          [] -> Enum.map(cached_models(provider), & &1.id)
          enabled -> enabled
        end
      else
        Enum.map(models, & &1.model)
      end

    Enum.find(candidates, &model_runtime_available?(provider, &1))
  end

  defp stringify_model(model) do
    model
    |> Map.take([:id, :name, :context_window, :input, :selection_order])
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Enum.map(fn {key, value} -> {to_string(key), value} end)
    |> Map.new()
  end

  defp normalize_model(%{id: id} = model) do
    %{
      id: id,
      name: model[:name] || id,
      context_window: positive_context(model[:context_window], id),
      input: model[:input],
      selection_order: model[:selection_order]
    }
  end

  defp normalize_model(%{"id" => id} = model) do
    %{
      id: id,
      name: model["name"] || id,
      context_window: positive_context(model["context_window"], id),
      input: model["input"],
      selection_order: model["selection_order"]
    }
  end

  def test_connection(id) do
    case models(id) do
      {:ok, models} -> {:ok, %{status: :ok, models_count: length(models)}}
      {:error, reason} -> {:error, reason}
    end
  end

  def authenticate(id, api_key) do
    update(id, %{api_key_encrypted: api_key})
  end

  @doc "Clear a stored API key unless OAuth config owns the active credential."
  def clear_api_key(id) do
    with {:ok, provider} <- get(id),
         false <- oauth_provider?(provider) do
      update(id, %{api_key_encrypted: nil})
    else
      true -> {:error, :oauth_provider}
      error -> error
    end
  end

  @doc "Store OAuth tokens in the provider's config JSONB and set the access_token as api_key."
  def save_oauth_tokens(id, tokens) do
    with {:ok, provider} <- get(id) do
      oauth_config = Synapsis.Provider.OAuth.OpenAI.build_token_config(tokens)
      merged_config = Map.merge(provider.config || %{}, oauth_config)

      update(id, %{
        api_key_encrypted: tokens.access_token,
        config: merged_config
      })
    end
  end

  @doc "Refresh OAuth tokens for a provider if needed. Returns {:ok, provider} or {:error, reason}."
  def refresh_oauth_if_needed(id) do
    with {:ok, provider} <- get(id),
         true <- oauth_provider?(provider),
         true <- Synapsis.Provider.OAuth.OpenAI.needs_refresh?(provider.config) do
      do_refresh_oauth(provider)
    else
      false -> get(id)
      other -> other
    end
  end

  @doc "Force refresh OAuth tokens for a provider."
  def refresh_oauth(id) do
    with {:ok, provider} <- get(id),
         true <- oauth_provider?(provider) do
      do_refresh_oauth(provider)
    else
      false -> {:error, :not_oauth_provider}
      other -> other
    end
  end

  @doc "Check if a provider uses OAuth authentication."
  def oauth_provider?(%ProviderConfig{config: %{"auth_mode" => "oauth_device"}}), do: true
  def oauth_provider?(_), do: false

  defp do_refresh_oauth(provider) do
    case Synapsis.Provider.OAuth.OpenAI.refresh_token_from_config(provider.config) do
      nil ->
        {:error, :no_refresh_token}

      refresh_token ->
        case Synapsis.Provider.OAuth.OpenAI.refresh_token(refresh_token) do
          {:ok, new_tokens} ->
            save_oauth_tokens(provider.id, new_tokens)

          {:error, {:token_expired, _code}} ->
            {:error, :oauth_reauth_required}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @backplane_preset %{
    name: "backplane",
    label: "Backplane",
    type: "openai_responses",
    base_url: "https://backplane.gsmlg.net/v1",
    base_url_editable: true,
    api_key_required: false,
    discover_models: true
  }

  @default_providers [
    %{name: "anthropic", type: "anthropic", base_url: "https://api.anthropic.com"},
    %{name: "openai", type: "openai_responses", base_url: "https://api.openai.com"},
    %{name: "openai-sub", type: "openai_responses", base_url: "https://api.chatgpt.com"},
    %{name: "moonshot-ai", type: "anthropic", base_url: "https://api.moonshot.ai/anthropic"},
    %{name: "moonshot-cn", type: "anthropic", base_url: "https://api.moonshot.cn/anthropic"},
    %{name: "zhipu-ai", type: "anthropic", base_url: "https://api.z.ai/api/anthropic"},
    %{name: "zhipu-cn", type: "anthropic", base_url: "https://open.bigmodel.cn/api/anthropic"},
    %{
      name: "zhipu-coding",
      type: "anthropic",
      base_url: "https://open.bigmodel.cn/api/anthropic"
    },
    %{name: "minimax-io", type: "anthropic", base_url: "https://api.minimax.io/anthropic"},
    %{name: "minimax-cn", type: "anthropic", base_url: "https://api.minimaxi.com/anthropic"},
    %{name: "openrouter", type: "openrouter", base_url: "https://openrouter.ai/api"}
  ]

  @provider_presets [
    @backplane_preset | @default_providers
  ]

  @doc "Return the list of known provider presets and their UI metadata."
  def preset_providers, do: @provider_presets

  @doc "Whether a missing persisted provider has an explicit local or environment fallback."
  def fallback_configured?(provider_name, config \\ %{}) when is_binary(provider_name) do
    Enum.any?(@provider_presets, &(&1.name == provider_name)) or
      env_configured?(provider_name) or
      present?(default_base_url(provider_name)) or
      present?(env_base_url(provider_name)) or
      present?(env_default_model(provider_name)) or
      explicit_provider_config?(config, provider_name)
  end

  @doc "Insert default providers (idempotent — skips existing names)."
  def seed_defaults do
    existing = MapSet.new(all(), & &1.name)

    Enum.each(@default_providers, fn attrs ->
      unless MapSet.member?(existing, attrs.name), do: create(attrs)
    end)

    :ok
  end

  def load_all_into_registry do
    case migrate_credentials() do
      {:ok, _} ->
        :ok

      {:error, {:credential_migration_failed, id, reason}} ->
        Logger.warning("provider_credential_migration_failed",
          provider_id: id,
          reason: migration_error_kind(reason)
        )

      {:error, reason} ->
        Logger.warning("provider_credential_migration_failed",
          provider_ids: Enum.map(Store.list(@store_type), & &1["id"]),
          reason: migration_error_kind(reason)
        )
    end

    {:ok, providers} = list()

    Enum.each(providers, fn provider ->
      sync_to_registry(provider)
    end)

    :ok
  end

  defp migration_error_kind(reason) when is_atom(reason), do: reason
  defp migration_error_kind({reason, _}) when is_atom(reason), do: reason
  defp migration_error_kind(%Ecto.Changeset{}), do: :invalid_credential
  defp migration_error_kind(_), do: :migration_failed

  @doc "Migrate manual inline keys after a protected backup, preserving all existing identities."
  def migrate_credentials do
    Store.with_write_lock(fn ->
      legacy =
        Store.list(@store_type)
        |> Enum.filter(fn raw ->
          is_nil(raw["credential_id"]) and raw["api_key_encrypted"] not in [nil, ""] and
            get_in(raw, ["config", "auth_mode"]) != "oauth_device"
        end)

      if legacy == [] do
        {:ok, 0}
      else
        with {:ok, _backup} <- Store.backup([:provider, :credential], "credentials-migration") do
          Enum.reduce_while(legacy, {:ok, 0}, fn raw, {:ok, count} ->
            plaintext = decrypt_api_key(raw)["api_key_encrypted"]

            result =
              with true <- is_binary(plaintext) and plaintext != "",
                   {:ok, credential} <-
                     Credentials.ensure_legacy_provider_key(raw["id"], raw["name"], plaintext),
                   {:ok, stored} <-
                     Store.replace_existing(
                       @store_type,
                       raw["id"],
                       raw
                       |> Map.delete("api_key_encrypted")
                       |> Map.put("credential_id", credential.id)
                     ) do
                stored |> to_struct() |> sync_to_registry()
                {:ok, count + 1}
              else
                false -> {:error, :credential_unavailable}
                error -> error
              end

            case result do
              {:ok, _} = success ->
                {:cont, success}

              {:error, reason} ->
                {:halt, {:error, {:credential_migration_failed, raw["id"], reason}}}
            end
          end)
        end
      end
    end)
  end

  defp sync_to_registry(%ProviderConfig{} = provider) do
    if runtime_available?(provider) do
      ProviderRegistry.register(provider.name, build_runtime_config(provider))
    else
      ProviderRegistry.unregister(provider.name)
    end
  end

  defp backplane_managed?(config) do
    Map.get(config, "managed_by", Map.get(config, :managed_by)) == "backplane" or
      not is_nil(Map.get(config, "backplane_source_id", Map.get(config, :backplane_source_id)))
  end

  defp backplane_connection_available?(config) do
    source_id =
      Map.get(config, "backplane_source_id", Map.get(config, :backplane_source_id))

    with true <- is_binary(source_id) and source_id != "",
         {:ok, connection} <- Store.get(:backplane, source_id),
         true <- Map.get(connection, "enabled", Map.get(connection, :enabled)) == true,
         {:ok, metadata} <- connection_metadata(connection),
         blocked when is_list(blocked) <- Map.get(metadata, "runtime_blocked_surfaces", []),
         true <- Enum.all?(blocked, &is_binary/1) do
      "models" not in blocked
    else
      _error -> false
    end
  end

  defp connection_metadata(connection) do
    case Map.get(connection, "metadata", Map.get(connection, :metadata)) do
      metadata when is_map(metadata) ->
        {:ok, metadata}

      _not_embedded ->
        case Map.get(connection, "metadata_json", Map.get(connection, :metadata_json)) do
          nil ->
            {:ok, %{}}

          encoded when is_binary(encoded) ->
            case Formata.JSON.decode(encoded) do
              {:ok, metadata} when is_map(metadata) -> {:ok, metadata}
              _invalid_json_or_shape -> {:error, :invalid_metadata}
            end

          _malformed ->
            {:error, :invalid_metadata}
        end
    end
  end

  defp source_model_available?(config, model) do
    if backplane_managed?(config) do
      case Map.get(config, "backplane_models", Map.get(config, :backplane_models, [])) do
        models when is_list(models) ->
          Enum.any?(models, fn
            markers when is_map(markers) ->
              Map.get(markers, "external_id", Map.get(markers, :external_id)) == model and
                Map.get(markers, "source_available", Map.get(markers, :source_available)) ==
                  true and
                Map.get(
                  markers,
                  "backplane_available",
                  Map.get(markers, :backplane_available)
                ) == true

            _malformed ->
              false
          end)

        _malformed ->
          false
      end
    else
      true
    end
  end

  defp filter_runtime_models(provider, models) when is_map(provider) and is_list(models) do
    config = Map.get(provider, :config, Map.get(provider, "config", %{}))

    if backplane_managed?(config || %{}) do
      Enum.filter(models, fn
        model when is_map(model) ->
          model_id = Map.get(model, :id, Map.get(model, "id"))
          model_runtime_available?(provider, model_id)

        _malformed ->
          false
      end)
    else
      models
    end
  end

  defp filter_catalog_models(provider, models) when is_map(provider) and is_list(models) do
    config = Map.get(provider, :config, Map.get(provider, "config", %{}))

    if backplane_managed?(config || %{}) do
      Enum.filter(models, fn
        model when is_map(model) ->
          model_id = Map.get(model, :id, Map.get(model, "id"))
          source_model_available?(config, model_id)

        _malformed ->
          false
      end)
    else
      models
    end
  end

  defp ensure_runtime_available(provider) do
    if runtime_available?(provider), do: :ok, else: {:error, :provider_unavailable}
  end

  defp build_runtime_config(%ProviderConfig{} = provider) do
    config = provider.config || %{}

    # For OAuth providers, prefer the access_token from config (may be fresher)
    api_key =
      case Synapsis.Provider.OAuth.OpenAI.access_token_from_config(config) do
        nil -> provider.api_key_encrypted
        token -> token
      end

    base = %{
      api_key: api_key,
      type: provider.type,
      provider_id: provider.id
    }

    base =
      if provider.base_url do
        Map.put(base, :base_url, provider.base_url)
      else
        Map.put(base, :base_url, default_base_url(provider.type))
      end

    # Mark OAuth providers so transport can attempt refresh on 401
    base =
      if oauth_provider?(provider) do
        Map.put(base, :oauth, true)
      else
        base
      end

    base
    |> Map.merge(atomize_keys(Map.drop(config, ["api_key", :api_key, "oauth", :oauth])))
    |> Map.put(:preset, provider.preset || config["preset"] || config[:preset])
    |> Map.put(:api_key, api_key)
    |> Map.put(:provider_id, provider.id)
    |> Map.put(:provider_name, provider.name)
  end

  # ADR-006 C4 store <-> struct mapping (the Config.Store struct-mapping pattern).
  defp persist(changeset, existing_id \\ nil)

  defp persist(%Ecto.Changeset{valid?: true} = changeset, existing_id) do
    record =
      changeset
      |> Ecto.Changeset.apply_changes()
      |> ensure_id()
      |> ensure_timestamps()

    with {:ok, record} <- prepare_credential(record, changeset) do
      result =
        if existing_id do
          Store.replace_existing(@store_type, existing_id, to_store_map(record))
        else
          Store.put(@store_type, to_store_map(record))
        end

      case result do
        {:ok, stored} ->
          record = to_struct(stored)
          sync_to_registry(record)
          notify_changed()
          {:ok, record}

        error ->
          error
      end
    end
  end

  defp persist(%Ecto.Changeset{} = changeset, _existing_id), do: {:error, changeset}

  defp normalize_credential_attrs(attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    case Map.get(attrs, "api_key_encrypted") do
      value when is_binary(value) ->
        if String.trim(value) == "", do: Map.delete(attrs, "api_key_encrypted"), else: attrs

      _ ->
        attrs
    end
  end

  defp prepare_credential(record, changeset) do
    cond do
      oauth_provider?(record) ->
        {:ok, %{record | credential_id: nil}}

      Map.has_key?(changeset.params || %{}, "api_key_encrypted") ->
        prepare_legacy_key(record, changeset)

      record.credential_id ->
        case Credentials.resolve(record.credential_id) do
          {:ok, secret} -> {:ok, %{record | api_key_encrypted: secret}}
          _ -> {:error, Ecto.Changeset.add_error(changeset, :credential_id, "is unavailable")}
        end

      record.api_key_encrypted && not Map.has_key?(changeset.params || %{}, "credential_id") ->
        with {:ok, _} <- Store.backup([:provider, :credential], "credentials-migration"),
             {:ok, credential} <-
               Credentials.ensure_legacy_provider_key(
                 record.id,
                 record.name,
                 record.api_key_encrypted
               ),
             {:ok, secret} <- Credentials.resolve(credential.id),
             do: {:ok, %{record | credential_id: credential.id, api_key_encrypted: secret}}

      true ->
        {:ok, %{record | api_key_encrypted: nil}}
    end
  end

  defp prepare_legacy_key(%{api_key_encrypted: nil} = record, _changeset),
    do: {:ok, %{record | credential_id: nil}}

  defp prepare_legacy_key(record, changeset) do
    cond do
      Ecto.Changeset.changed?(changeset, :credential_id) ->
        {:error,
         Ecto.Changeset.add_error(
           changeset,
           :api_key_encrypted,
           "choose a credential or supply a key, not both"
         )}

      record.credential_id && length(Credentials.references(record.credential_id)) > 1 ->
        {:error,
         Ecto.Changeset.add_error(
           changeset,
           :api_key_encrypted,
           "is shared; rotate it in Credentials or select another credential"
         )}

      record.credential_id ->
        with {:ok, _} <-
               Credentials.update(record.credential_id, %{key: record.api_key_encrypted}),
             do: {:ok, record}

      true ->
        with {:ok, credential} <-
               Credentials.create(%{name: record.name, key: record.api_key_encrypted}),
             do: {:ok, %{record | credential_id: credential.id}}
    end
  end

  defp check_unique_name(%Ecto.Changeset{valid?: false} = changeset, _id), do: changeset

  defp check_unique_name(changeset, id) do
    name = Ecto.Changeset.get_field(changeset, :name)

    if Enum.any?(all(), &(&1.name == name and &1.id != id)) do
      Ecto.Changeset.add_error(changeset, :name, "has already been taken")
    else
      changeset
    end
  end

  defp ensure_id(%ProviderConfig{id: nil} = record), do: %{record | id: Ecto.UUID.generate()}
  defp ensure_id(record), do: record

  defp ensure_timestamps(%ProviderConfig{} = record) do
    now = DateTime.utc_now()
    %{record | inserted_at: record.inserted_at || now, updated_at: now}
  end

  defp to_struct(map) do
    %ProviderConfig{}
    |> ProviderConfig.changeset(resolve_credential(map))
    |> Ecto.Changeset.apply_changes()
    |> restore_meta(map)
  end

  defp resolve_credential(map) do
    case Map.get(map, "credential_id", Map.get(map, :credential_id)) do
      nil ->
        decrypt_api_key(map)

      id ->
        secret =
          case Credentials.resolve(id) do
            {:ok, value} -> value
            _ -> nil
          end

        Map.put(map, "api_key_encrypted", secret)
    end
  end

  defp restore_meta(%ProviderConfig{} = record, map) do
    %{
      record
      | id: map[:id] || map["id"] || record.id,
        inserted_at: map[:inserted_at] || map["inserted_at"] || record.inserted_at,
        updated_at: map[:updated_at] || map["updated_at"] || record.updated_at
    }
  end

  defp to_store_map(%ProviderConfig{} = r) do
    %{
      "id" => r.id,
      "name" => r.name,
      "type" => r.type,
      "preset" => r.preset,
      "base_url" => r.base_url,
      "credential_id" => r.credential_id,
      "api_key_encrypted" => if(oauth_provider?(r), do: encrypt_api_key(r.api_key_encrypted)),
      "config" => r.config || %{},
      "enabled" => r.enabled,
      "inserted_at" => encode_time(r.inserted_at),
      "updated_at" => encode_time(r.updated_at)
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp encode_time(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp encode_time(other), do: other

  defp encrypt_api_key(nil), do: nil

  defp encrypt_api_key(value) when is_binary(value) do
    if String.trim(value) == "" do
      nil
    else
      {:ok, encrypted} = EncryptedBinary.dump(value)
      "enc:v1:" <> Base.encode64(encrypted)
    end
  end

  defp decrypt_api_key(map) do
    key =
      if Map.has_key?(map, "api_key_encrypted"), do: "api_key_encrypted", else: :api_key_encrypted

    case Map.get(map, key) do
      "enc:v1:" <> encoded ->
        value =
          with {:ok, encrypted} <- Base.decode64(encoded),
               {:ok, plaintext} <- EncryptedBinary.load(encrypted) do
            plaintext
          else
            _error -> nil
          end

        Map.put(map, key, value)

      _plaintext_or_nil ->
        map
    end
  end

  @doc "Default base URL for a provider type or named provider."
  def default_base_url("anthropic"), do: "https://api.anthropic.com"
  def default_base_url("openai"), do: "https://api.openai.com"
  def default_base_url("openai_responses"), do: "https://api.openai.com"
  def default_base_url("openai-sub"), do: "https://api.chatgpt.com"
  def default_base_url("openai_compat"), do: "https://api.openai.com"
  def default_base_url("google"), do: "https://generativelanguage.googleapis.com"
  def default_base_url("groq"), do: "https://api.groq.com/openai"
  def default_base_url("deepseek"), do: "https://api.deepseek.com"
  def default_base_url("openrouter"), do: "https://openrouter.ai/api"
  def default_base_url("moonshot-ai"), do: "https://api.moonshot.ai/anthropic"
  def default_base_url("moonshot-cn"), do: "https://api.moonshot.cn/anthropic"
  def default_base_url("zhipu-ai"), do: "https://api.z.ai/api/anthropic"
  def default_base_url("zhipu-cn"), do: "https://open.bigmodel.cn/api/anthropic"
  def default_base_url("zhipu-coding"), do: "https://open.bigmodel.cn/api/anthropic"
  def default_base_url("minimax-io"), do: "https://api.minimax.io/anthropic"
  def default_base_url("minimax-cn"), do: "https://api.minimaxi.com/anthropic"
  def default_base_url("local"), do: "http://localhost:11434"
  def default_base_url(_), do: nil

  @doc "Runtime provider type for a provider name."
  def provider_type(provider_name) do
    case provider_name do
      name
      when name in ~w(moonshot-ai moonshot-cn zhipu-ai zhipu-cn zhipu-coding minimax-io minimax-cn) ->
        "anthropic"

      name ->
        name
    end
  end

  @doc "Default model for a provider type or named provider."
  def default_model("anthropic"), do: "claude-sonnet-4-6"
  def default_model("openai"), do: "gpt-4.1"
  def default_model("openai-sub"), do: "gpt-4.1"
  def default_model("openai_compat"), do: "gpt-4.1"
  def default_model("openrouter"), do: "openai/gpt-4.1"
  def default_model("google"), do: "gemini-2.5-flash"
  def default_model("moonshot-ai"), do: "kimi-k2.5"
  def default_model("moonshot-cn"), do: "kimi-k2.5"
  def default_model("zhipu-ai"), do: "glm-5.1"
  def default_model("zhipu-cn"), do: "glm-5.1"
  def default_model("zhipu-coding"), do: "glm-5.1"
  def default_model("minimax-io"), do: "MiniMax-M2.7"
  def default_model("minimax-cn"), do: "MiniMax-M2.7"

  def default_model(provider_name) do
    # For custom-named providers, look up their config and infer default model from base_url
    case Synapsis.Provider.Registry.get(provider_name) do
      {:ok, config} ->
        base_url = config[:base_url] || ""

        cond do
          String.contains?(base_url, "moonshot") ->
            "kimi-k2.5"

          String.contains?(base_url, "bigmodel") or String.contains?(base_url, "z.ai") ->
            "glm-5.1"

          String.contains?(base_url, "minimax") ->
            "MiniMax-M2.7"

          String.contains?(base_url, "anthropic.com") ->
            "claude-sonnet-4-6"

          String.contains?(base_url, "openai.com") or String.contains?(base_url, "chatgpt.com") ->
            "gpt-4.1"

          String.contains?(base_url, "googleapis.com") ->
            "gemini-2.5-flash"

          String.contains?(base_url, "openrouter") ->
            "openai/gpt-4.1"

          true ->
            "gpt-4.1"
        end

      {:error, _} ->
        "gpt-4.1"
    end
  end

  @doc "Return the model for a given tier (:default | :fast | :expert) and provider."
  def model_for_tier(provider_name, tier \\ :default)

  def model_for_tier(provider_name, :default), do: default_model(provider_name)

  def model_for_tier(provider_name, :fast) do
    case provider_name do
      "anthropic" -> "claude-haiku-3-5-20241022"
      "openai" -> "gpt-4.1-mini"
      "openai-sub" -> "gpt-4.1-mini"
      "google" -> "gemini-2.0-flash"
      "moonshot-ai" -> "kimi-k2-turbo-preview"
      "moonshot-cn" -> "kimi-k2-turbo-preview"
      "zhipu-ai" -> "glm-4-flash"
      "zhipu-cn" -> "glm-4-flash"
      "zhipu-coding" -> "codegeex-4"
      "minimax-io" -> "MiniMax-M1"
      "minimax-cn" -> "MiniMax-M1"
      "openrouter" -> "openai/gpt-4.1-mini"
      _ -> infer_fast_from_registry(provider_name)
    end
  end

  def model_for_tier(provider_name, :expert) do
    case provider_name do
      "anthropic" -> "claude-opus-4-6"
      "openai" -> "o3"
      "openai-sub" -> "o3"
      "google" -> "gemini-2.5-pro"
      "moonshot-ai" -> "kimi-k2-thinking"
      "moonshot-cn" -> "kimi-k2-thinking"
      "zhipu-ai" -> "glm-5.1"
      "zhipu-cn" -> "glm-5.1"
      "zhipu-coding" -> "glm-5.1"
      "minimax-io" -> "MiniMax-M2.7"
      "minimax-cn" -> "MiniMax-M2.7"
      "openrouter" -> "anthropic/claude-opus-4-6"
      _ -> infer_expert_from_registry(provider_name)
    end
  end

  @doc "Return all three tier models for a provider."
  def model_tiers(provider_name) do
    %{
      default: model_for_tier(provider_name, :default),
      fast: model_for_tier(provider_name, :fast),
      expert: model_for_tier(provider_name, :expert)
    }
  end

  @doc "Environment variable name for a provider's primary API key."
  def env_var_name(provider_name) do
    provider_name
    |> env_var_names()
    |> List.first()
  end

  @doc "Environment variable names accepted for a provider's API key, in priority order."
  def env_var_names("anthropic"), do: ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]
  def env_var_names("openai"), do: ["OPENAI_API_KEY"]
  def env_var_names("openai-sub"), do: ["CHATGPT_OAUTH_TOKEN"]
  def env_var_names("google"), do: ["GOOGLE_API_KEY"]
  def env_var_names("moonshot-ai"), do: ["MOONSHOT_API_KEY"]
  def env_var_names("moonshot-cn"), do: ["MOONSHOT_API_KEY"]
  def env_var_names("zhipu-ai"), do: ["ZHIPU_API_KEY"]
  def env_var_names("zhipu-cn"), do: ["ZHIPU_API_KEY"]
  def env_var_names("zhipu-coding"), do: ["ZHIPU_API_KEY"]
  def env_var_names("minimax-io"), do: ["MINIMAX_API_KEY"]
  def env_var_names("minimax-cn"), do: ["MINIMAX_API_KEY"]
  def env_var_names("openrouter"), do: ["OPENROUTER_API_KEY"]
  def env_var_names(_), do: []

  @doc "Return the first configured API key for a provider from the environment."
  def env_api_key(provider_name) do
    provider_name
    |> env_var_names()
    |> Enum.find_value(&present_env/1)
  end

  @doc "Return true when a provider is configured through environment variables."
  def env_configured?(provider_name), do: present?(env_api_key(provider_name))

  @doc "Return a provider base URL override from the environment."
  def env_base_url(provider_name) do
    provider_name
    |> env_base_url_var()
    |> present_env()
  end

  @doc "Return a provider default model override from the environment."
  def env_default_model(provider_name), do: env_model_for_tier(provider_name, :default)

  @doc "Return a provider model override for a tier from the environment."
  def env_model_for_tier(provider_name, tier) do
    provider_name
    |> env_model_vars(tier)
    |> Enum.find_value(&present_env/1)
  end

  defp env_base_url_var("anthropic"), do: "ANTHROPIC_BASE_URL"
  defp env_base_url_var("openai"), do: "OPENAI_BASE_URL"
  defp env_base_url_var("openai-sub"), do: "CHATGPT_BASE_URL"
  defp env_base_url_var("google"), do: "GOOGLE_BASE_URL"
  defp env_base_url_var("openrouter"), do: "OPENROUTER_BASE_URL"
  defp env_base_url_var(_), do: nil

  defp env_model_vars("anthropic", :default),
    do: ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL"]

  defp env_model_vars("anthropic", :fast),
    do: ["ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_FAST_MODEL"]

  defp env_model_vars("anthropic", :expert),
    do: ["ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_EXPERT_MODEL"]

  defp env_model_vars("openai", :default), do: ["OPENAI_MODEL", "OPENAI_DEFAULT_MODEL"]
  defp env_model_vars("openai-sub", :default), do: ["CHATGPT_MODEL", "OPENAI_MODEL"]
  defp env_model_vars("google", :default), do: ["GOOGLE_MODEL", "GOOGLE_DEFAULT_MODEL"]
  defp env_model_vars("openrouter", :default), do: ["OPENROUTER_MODEL"]
  defp env_model_vars(_provider_name, _tier), do: []

  defp present_env(nil), do: nil

  defp present_env(var_name) do
    case System.get_env(var_name) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp present?(value), do: is_binary(value) and value != ""

  defp atomize_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {safe_to_atom(k), v} end)
  end

  defp safe_to_atom(k) when is_binary(k) do
    String.to_existing_atom(k)
  rescue
    _e in [ArgumentError] -> k
  end

  defp safe_to_atom(k), do: k

  defp explicit_provider_config?(config, provider_name) when is_map(config) do
    direct = Map.get(config, provider_name)

    nested =
      case Map.get(config, "providers") do
        providers when is_map(providers) -> Map.get(providers, provider_name)
        _malformed -> nil
      end

    is_map(direct) or is_map(nested)
  end

  defp explicit_provider_config?(_config, _provider_name), do: false

  defp infer_fast_from_registry(provider_name) do
    case Synapsis.Provider.Registry.get(provider_name) do
      {:ok, config} ->
        base_url = config[:base_url] || ""

        cond do
          String.contains?(base_url, "moonshot") ->
            "kimi-k2-turbo-preview"

          String.contains?(base_url, "bigmodel") or String.contains?(base_url, "z.ai") ->
            "glm-4-flash"

          String.contains?(base_url, "minimax") ->
            "MiniMax-M1"

          String.contains?(base_url, "anthropic.com") ->
            "claude-haiku-3-5-20241022"

          String.contains?(base_url, "openai.com") or String.contains?(base_url, "chatgpt.com") ->
            "gpt-4.1-mini"

          String.contains?(base_url, "googleapis.com") ->
            "gemini-2.0-flash"

          String.contains?(base_url, "openrouter") ->
            "openai/gpt-4.1-mini"

          true ->
            "gpt-4.1-mini"
        end

      {:error, _} ->
        "gpt-4.1-mini"
    end
  end

  defp infer_expert_from_registry(provider_name) do
    case Synapsis.Provider.Registry.get(provider_name) do
      {:ok, config} ->
        base_url = config[:base_url] || ""

        cond do
          String.contains?(base_url, "moonshot") ->
            "kimi-k2-thinking"

          String.contains?(base_url, "bigmodel") or String.contains?(base_url, "z.ai") ->
            "glm-5.1"

          String.contains?(base_url, "minimax") ->
            "MiniMax-M2.7"

          String.contains?(base_url, "anthropic.com") ->
            "claude-opus-4-6"

          String.contains?(base_url, "openai.com") or String.contains?(base_url, "chatgpt.com") ->
            "o3"

          String.contains?(base_url, "googleapis.com") ->
            "gemini-2.5-pro"

          String.contains?(base_url, "openrouter") ->
            "anthropic/claude-opus-4-6"

          true ->
            "o3"
        end

      {:error, _} ->
        "o3"
    end
  end
end
