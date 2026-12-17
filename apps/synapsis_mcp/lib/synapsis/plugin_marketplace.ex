defmodule Synapsis.PluginMarketplace do
  @moduledoc """
  Configure plugin marketplaces and install their exact releases.

  The built-in Backplane registry stays available until an operator disables it.
  Additional sources are Backplane registries or HTTPS Git repositories. GitHub,
  GitLab, and Gitea all use the Git source. A Git marketplace is read from
  `.synapsis-plugin/marketplace.json`; only plugins stored in that repository
  are installed.
  """
  require Logger

  alias Backplane.PluginProtocol
  alias Backplane.PluginProtocol.{Archive, Client}
  alias HTTP.RequestError
  alias Synapsis.{Config.Store, Credentials, PluginInventory, PluginPackage}
  alias Synapsis.PluginMarketplace.{Download, Git}
  alias Synapsis.Provider.Transport.HTTP

  @settings_id "backplane-marketplace"
  @builtin_url "https://backplane.gsmlg.net/marketplaces/backplane"
  @index ".synapsis-plugin/marketplace.json"
  @request_timeout :timer.seconds(30)

  @doc "Canonical read-only marketplace served by the public Backplane registry."
  def builtin_url, do: @builtin_url

  def settings, do: normalize(stored_builtin(), @settings_id)

  @doc "Built-in marketplace first, then operator-added marketplaces by name."
  def marketplaces do
    others =
      Store.list(:plugin)
      |> Enum.filter(&(&1["kind"] == "marketplace" and &1["id"] != @settings_id))
      |> Enum.map(&normalize(&1, &1["id"]))
      |> Enum.sort_by(&{String.downcase(&1["name"]), &1["id"]})

    [settings() | others]
  end

  def configure(url, credential_id, opts \\ [])

  def configure(url, credential_id, opts)
      when is_binary(url) and is_binary(credential_id) and is_list(opts) do
    current = settings()
    url = trim_url(url)
    enabled = Keyword.get(opts, :enabled, true)
    ref = text_or(Keyword.get(opts, :ref, current["ref"]), "HEAD")

    username =
      text_or(Keyword.get(opts, :git_username, current["git_username"]), "x-access-token")

    name = text_or(Keyword.get(opts, :name, current["name"]), "Backplane")

    with {:ok, transport} <- classify(url),
         true <- is_boolean(enabled),
         :ok <- Git.validate_ref(ref),
         :ok <- validate_git_username(username),
         :ok <- validate_name(name),
         :ok <- check_credential(credential_id),
         :ok <- ensure_unique_url(url, @settings_id) do
      Store.put(
        :plugin,
        source_record(url, credential_id, enabled,
          transport: transport,
          ref: ref,
          git_username: username,
          name: name
        )
      )
    else
      {:error, reason} = error when is_atom(reason) -> error
      _ -> {:error, :invalid_marketplace_url}
    end
  end

  def configure(_, _, _), do: {:error, :invalid_marketplace_url}

  @doc "Add an enabled marketplace. The built-in record is updated with configure/3."
  def create(attrs) when is_map(attrs) do
    url = attrs |> text("url") |> trim_url()
    name = text(attrs, "name")
    credential_id = Map.get(attrs, "credential_id") || ""
    ref = text_or(text(attrs, "ref"), "HEAD")
    username = text_or(text(attrs, "git_username"), "x-access-token")

    with true <- is_binary(credential_id),
         :ok <- validate_name(name),
         {:ok, transport} <- classify(url),
         :ok <- Git.validate_ref(ref),
         :ok <- validate_git_username(username),
         :ok <- check_credential(credential_id),
         :ok <- ensure_unique_url(url, nil) do
      Store.put(:plugin, %{
        "id" => PluginInventory.component_id(["marketplace", url]),
        "kind" => "marketplace",
        "name" => name,
        "url" => url,
        "credential_id" => credential_id,
        "enabled" => enabled_attr(attrs, true),
        "builtin" => false,
        "transport" => transport,
        "ref" => ref,
        "git_username" => username
      })
    else
      {:error, reason} = error when is_atom(reason) -> error
      _ -> {:error, :invalid_marketplace_url}
    end
  end

  def create(_), do: {:error, :invalid_marketplace_url}

  @doc "Update a marketplace. The built-in record keeps its id."
  def update(id, attrs) when is_binary(id) and is_map(attrs) do
    case marketplace(id) do
      nil ->
        {:error, :not_found}

      %{"builtin" => true} ->
        configure(text(attrs, "url"), Map.get(attrs, "credential_id") || "",
          enabled: enabled_attr(attrs, true),
          name: text(attrs, "name"),
          ref: text_or(text(attrs, "ref"), "HEAD"),
          git_username: text_or(text(attrs, "git_username"), "x-access-token")
        )

      _current ->
        url = attrs |> text("url") |> trim_url()
        name = text(attrs, "name")
        credential_id = Map.get(attrs, "credential_id") || ""
        ref = text_or(text(attrs, "ref"), "HEAD")
        username = text_or(text(attrs, "git_username"), "x-access-token")

        with true <- is_binary(credential_id),
             :ok <- validate_name(name),
             {:ok, transport} <- classify(url),
             :ok <- Git.validate_ref(ref),
             :ok <- validate_git_username(username),
             :ok <- check_credential(credential_id),
             :ok <- ensure_unique_url(url, id) do
          new_id = PluginInventory.component_id(["marketplace", url])

          result =
            Store.put(:plugin, %{
              "id" => new_id,
              "kind" => "marketplace",
              "name" => name,
              "url" => url,
              "credential_id" => credential_id,
              "enabled" => enabled_attr(attrs, true),
              "builtin" => false,
              "transport" => transport,
              "ref" => ref,
              "git_username" => username
            })

          if match?({:ok, _}, result) and new_id != id, do: Store.delete(:plugin, id)
          result
        else
          {:error, reason} = error when is_atom(reason) -> error
          _ -> {:error, :invalid_marketplace_url}
        end
    end
  end

  def update(_, _), do: {:error, :not_found}

  @doc "Remove an added marketplace. Installed plugins stay until they are uninstalled."
  def delete(@settings_id), do: {:error, :builtin_marketplace}

  def delete(id) when is_binary(id) do
    case Store.get(:plugin, id) do
      {:ok, %{"kind" => "marketplace"}} -> Store.delete(:plugin, id)
      _ -> {:error, :not_found}
    end
  end

  def delete(_), do: {:error, :not_found}

  @doc "Turn the built-in marketplace on or off without removing installed plugins."
  def set_marketplace_enabled(enabled) when is_boolean(enabled),
    do: set_marketplace_enabled(@settings_id, enabled)

  def set_marketplace_enabled(id, enabled) when is_binary(id) and is_boolean(enabled) do
    case marketplace(id) do
      nil -> {:error, :not_found}
      record -> Store.put(:plugin, %{record | "enabled" => enabled})
    end
  end

  def catalog do
    case Enum.filter(marketplaces(), & &1["enabled"]) do
      [] ->
        {:ok, []}

      sources ->
        sources
        |> Task.async_stream(&catalog_source/1,
          timeout: 75_000,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.to_list()
        |> Enum.map(fn
          {:ok, result} -> result
          {:exit, _} -> {:error, :marketplace_unreachable}
        end)
        |> combine_catalog()
    end
  end

  def install(registry_url, plugin_id, release_id, digest) do
    case Enum.find(marketplaces(), &(&1["url"] == registry_url)) do
      %{"enabled" => true, "transport" => "git"} = source ->
        install_git(source, plugin_id, release_id, digest)

      %{"enabled" => true} = source ->
        install_registry(source, plugin_id, release_id, digest)

      nil ->
        {:error, :release_changed}

      _ ->
        {:error, :marketplace_disabled}
    end
  end

  def installed, do: PluginInventory.installed()

  @doc "Persist one published MCP component's enabled flag. The caller owns runtime changes."
  def set_mcp_enabled(component_id, enabled)
      when is_binary(component_id) and is_boolean(enabled) do
    Store.with_write_lock(fn ->
      installation =
        Enum.find(installed(), fn record ->
          PluginInventory.enabled?(record) and
            Enum.any?(record["mcp"] || [], &(&1["id"] == component_id))
        end)

      case installation do
        nil ->
          {:error, :not_found}

        record ->
          components =
            Enum.map(record["mcp"], fn
              %{"id" => ^component_id} = component -> Map.put(component, "enabled", enabled)
              component -> component
            end)

          result =
            if components == record["mcp"],
              do: {:ok, record},
              else: Store.merge_existing(:plugin, record["id"], %{"mcp" => components})

          with {:ok, saved} <- result do
            {:ok, Enum.find(saved["mcp"], &(&1["id"] == component_id))}
          end
      end
    end)
  end

  @doc "Bind an installed HTTP component to a saved credential for its displayed endpoint."
  def bind_mcp_credential(installation_id, component_id, expected_url, credential_id)
      when is_binary(expected_url) and is_binary(credential_id) do
    update_installation(fn ->
      with {:ok, %{"kind" => "marketplace_installation"} = record} <-
             Store.get(:plugin, installation_id),
           component when is_map(component) <-
             Enum.find(record["mcp"], &(&1["id"] == component_id)),
           %{"transport" => "streamable_http", "url" => ^expected_url} <- component,
           :ok <- check_credential(credential_id) do
        updated = put_binding(component, credential_id)

        if updated == component do
          {:ok, record}
        else
          components =
            Enum.map(record["mcp"], fn server ->
              if server["id"] == component_id, do: updated, else: server
            end)

          save_installation(record, Map.put(record, "mcp", components))
        end
      else
        {:error, _} = error -> error
        nil -> {:error, :not_found}
        _ -> {:error, :component_changed}
      end
    end)
  end

  defp retain_mcp_settings(record, previous) do
    by_id = Map.new(previous["mcp"] || [], &{&1["id"], &1})

    Map.update!(record, "mcp", fn components ->
      Enum.map(components, fn component ->
        prior = by_id[component["id"]]

        component =
          if prior["enabled"] == false, do: Map.put(component, "enabled", false), else: component

        target = component["url"]
        transport = component["transport"]

        case prior do
          %{
            "transport" => "streamable_http",
            "url" => ^target,
            "config" => %{"plugin_credential_id" => id, "plugin_credential_url" => ^target}
          }
          when is_binary(id) and transport == "streamable_http" ->
            put_binding(component, id)

          _ ->
            component
        end
      end)
    end)
  end

  defp put_binding(component, "") do
    Map.update!(
      component,
      "config",
      &Map.drop(&1, ["plugin_credential_id", "plugin_credential_url"])
    )
  end

  defp put_binding(component, id) do
    Map.update!(
      component,
      "config",
      &Map.merge(&1, %{
        "plugin_credential_id" => id,
        "plugin_credential_url" => component["url"]
      })
    )
  end

  def set_enabled(id, enabled) when is_boolean(enabled) do
    update_installation(fn ->
      with {:ok, %{"kind" => "marketplace_installation"} = record} <- Store.get(:plugin, id) do
        save_installation(record, Map.put(record, "enabled", enabled))
      else
        {:ok, _} -> {:error, :not_found}
        {:error, _} = error -> error
      end
    end)
  end

  def uninstall(id) do
    update_installation(fn ->
      with {:ok, %{"kind" => "marketplace_installation"} = record} <- Store.get(:plugin, id),
           clients = running_clients(record["mcp"]),
           :ok <- Store.delete(:plugin, id) do
        {:sync_clients, clients, [], :ok}
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp save_installation(previous, updated) do
    old = enabled_components(previous)
    new = enabled_components(updated)
    clients = running_clients(old -- new)

    with {:ok, saved} <- Store.put(:plugin, updated),
         do: {:sync_clients, clients, new -- old, {:ok, saved}}
  end

  defp enabled_components(nil), do: []
  defp enabled_components(%{"enabled" => false}), do: []

  defp enabled_components(record),
    do: Enum.filter(record["mcp"] || [], &PluginInventory.enabled?/1)

  defp running_clients(components) do
    for component <- components,
        {pid, _} <- Registry.lookup(Synapsis.MCP.Registry, component["name"]),
        do: {component["id"], pid}
  end

  # Starting an MCP under the DynamicSupervisor also takes the configuration write lock.
  # Snapshot old PIDs before publishing the receipt and await their shutdown outside the lock.
  defp update_installation(commit) do
    case Store.with_write_lock(commit) do
      {:sync_clients, clients, components, result} ->
        Enum.each(clients, fn {_id, pid} -> Synapsis.MCP.stop_pid(pid) end)

        # An overlapping enable may have seen a PID that we just stopped.
        # Reconcile its current configuration as well as newly added components.
        ids = Enum.map(clients, &elem(&1, 0)) ++ Enum.map(components, & &1["id"])
        Enum.each(Enum.uniq(ids), &start_component/1)
        result

      result ->
        result
    end
  end

  defp start_component(id) do
    Task.Supervisor.start_child(Synapsis.MCP.TaskSupervisor, fn ->
      # A later disable or uninstall may already have withdrawn this component.
      config = Synapsis.MCPConfigs.get(id)

      if config && config.enabled do
        case Synapsis.MCP.start(config) do
          {:ok, _pid} -> :ok
          {:error, {:already_started, _pid}} -> :ok
          {:error, _reason} -> Logger.warning("plugin_mcp_start_failed", mcp_config_id: id)
        end
      end
    end)
  end

  defp check_credential(""), do: :ok

  defp check_credential(id) when is_binary(id) do
    if match?({:ok, _}, Credentials.version(id)), do: :ok, else: {:error, :credential_unavailable}
  end

  defp source_record(url, credential_id, enabled, opts) do
    %{
      "id" => @settings_id,
      "kind" => "marketplace",
      "name" => Keyword.get(opts, :name, "Backplane"),
      "url" => url,
      "credential_id" => credential_id,
      "enabled" => enabled,
      "builtin" => true,
      "transport" => Keyword.fetch!(opts, :transport),
      "ref" => Keyword.get(opts, :ref, "HEAD"),
      "git_username" => Keyword.get(opts, :git_username, "x-access-token")
    }
  end

  defp stored_builtin do
    case Store.get(:plugin, @settings_id) do
      {:ok, settings} -> settings
      _ -> %{}
    end
  end

  defp normalize(stored, id) do
    url = stored["url"]

    url =
      if is_binary(url) and url != "",
        do: url,
        else: if(id == @settings_id, do: @builtin_url, else: "")

    %{
      "id" => id,
      "kind" => "marketplace",
      "name" => text_or(stored["name"], if(id == @settings_id, do: "Backplane", else: "")),
      "url" => url,
      "credential_id" => stored["credential_id"] || "",
      "enabled" => enabled_value(stored),
      "builtin" => id == @settings_id,
      "transport" => stored["transport"] || transport_of(url),
      "ref" => text_or(stored["ref"], "HEAD"),
      "git_username" => text_or(stored["git_username"], "x-access-token")
    }
  end

  # A missing record is the built-in marketplace, left enabled until an operator turns it off.
  defp enabled_attr(attrs, default) do
    case Map.fetch(attrs, "enabled") do
      :error -> default
      {:ok, value} -> value in [true, "true"]
    end
  end

  defp enabled_value(stored) do
    case Map.fetch(stored, "enabled") do
      :error -> true
      {:ok, value} -> value in [true, "true"]
    end
  end

  defp marketplace(id), do: Enum.find(marketplaces(), &(&1["id"] == id))

  defp ensure_unique_url(url, except_id) do
    if Enum.any?(marketplaces(), &(&1["url"] == url and &1["id"] != except_id)),
      do: {:error, :duplicate_marketplace},
      else: :ok
  end

  defp classify(url) do
    cond do
      registry_url?(url) -> {:ok, "registry"}
      Git.validate_url(url) == :ok -> {:ok, "git"}
      true -> {:error, :invalid_marketplace_url}
    end
  end

  defp transport_of(url) do
    case classify(url) do
      {:ok, transport} -> transport
      _ -> "registry"
    end
  end

  defp registry_url?(url) when is_binary(url) do
    with false <- Regex.match?(~r/[[:space:][:cntrl:]\\]/, url),
         {:ok,
          %URI{
            scheme: scheme,
            host: host,
            userinfo: nil,
            query: nil,
            fragment: nil,
            path: path
          }} <- URI.new(url),
         true <- scheme in ["http", "https"] and is_binary(host) and host != "",
         ["marketplaces", slug] <- String.split(path || "", "/", trim: true),
         true <- slug not in [".", ".."] and Regex.match?(~r/\A[A-Za-z0-9._-]+\z/, slug) do
      true
    else
      _ -> false
    end
  end

  defp registry_url?(_), do: false

  defp validate_name(name) when is_binary(name) do
    if name == String.trim(name) and byte_size(name) in 1..80 and String.valid?(name) and
         not Regex.match?(~r/[[:cntrl:]]/, name) do
      :ok
    else
      {:error, :invalid_marketplace_name}
    end
  end

  defp validate_name(_), do: {:error, :invalid_marketplace_name}

  defp validate_git_username(name) when is_binary(name) do
    if byte_size(name) in 1..128 and Regex.match?(~r/\A[A-Za-z0-9._@+-]+\z/, name) and
         not String.starts_with?(name, "-") do
      :ok
    else
      {:error, :invalid_git_username}
    end
  end

  defp validate_git_username(_), do: {:error, :invalid_git_username}

  defp trim_url(url) when is_binary(url), do: url |> String.trim() |> String.trim_trailing("/")
  defp trim_url(url), do: url

  defp text(attrs, key) do
    case Map.get(attrs, key) do
      value when is_binary(value) -> String.trim(value)
      _ -> ""
    end
  end

  defp text_or(value, default) when value in [nil, ""], do: default

  defp text_or(value, default) when is_binary(value),
    do: if(String.trim(value) == "", do: default, else: String.trim(value))

  defp text_or(_, default), do: default

  defp catalog_source(%{"transport" => "git"} = source), do: catalog_git(source)
  defp catalog_source(source), do: catalog_registry(source)

  defp catalog_registry(source) do
    with {:ok, client} <- client(source),
         {:ok, %{"data" => plugins}} when is_list(plugins) <- Client.catalog(client),
         true <- Enum.all?(plugins, &descriptor?/1) do
      {:ok, Enum.map(plugins, &tag_release(&1, source))}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_catalog}
    end
  end

  defp catalog_git(source) do
    with {:ok, files, modes} <- fetch_git(source),
         {:ok, entries} <- index_entries(files) do
      case build_plugins(source, files, modes, entries) do
        {plugins, []} -> {:ok, plugins}
        {[], [error | _]} -> {:error, error}
        {plugins, errors} -> {:ok, plugins, errors}
      end
    end
  end

  defp combine_catalog(results) do
    plugins =
      Enum.flat_map(results, fn
        {:ok, plugins} -> plugins
        {:ok, plugins, _} -> plugins
        _ -> []
      end)

    errors =
      Enum.flat_map(results, fn
        {:ok, _, reasons} -> reasons
        {:error, reason} -> [reason]
        _ -> []
      end)

    cond do
      errors == [] -> {:ok, plugins}
      plugins == [] and Enum.all?(results, &match?({:error, _}, &1)) -> {:error, hd(errors)}
      true -> {:ok, plugins, errors}
    end
  end

  # TODO(upstream): gsmlg-opt/backplane#207 and gsmlg-opt/backplane#209 — recheck native MCP
  # declarations after the registry republishes corrected portable releases.
  defp install_registry(source, plugin_id, release_id, digest) do
    with {:ok, client} <- client(source),
         {:ok,
          %{"plugin_id" => ^plugin_id, "release_id" => ^release_id, "artifact_digest" => ^digest} =
            release} <-
           Client.resolve(client, plugin_id: plugin_id, release_id: release_id),
         true <- descriptor?(release),
         {:ok, download} <- Client.download(%{client | transport: &Download.request/1}, digest),
         true <- download.package.manifest["name"] == release["name"],
         {:ok, record} <-
           PluginPackage.prepare(source["url"], tag_release(release, source), download) do
      commit_installation(source, record)
    else
      {:error, _} = error -> error
      _ -> {:error, :release_changed}
    end
  end

  defp install_git(source, plugin_id, release_id, digest) do
    with {:ok, files, modes} <- fetch_git(source),
         {:ok, entries} <- index_entries(files),
         {:ok, release, download} <-
           match_git_release(source, files, modes, entries, plugin_id, release_id, digest),
         true <- download.package.manifest["name"] == release["name"],
         {:ok, record} <- PluginPackage.prepare(source["url"], release, download) do
      commit_installation(source, record)
    else
      {:error, _} = error -> error
      _ -> {:error, :release_changed}
    end
  end

  defp commit_installation(source, record) do
    update_installation(fn ->
      if marketplace(source["id"]) == source do
        case Store.get(:plugin, record["id"]) do
          {:ok, installed} -> save_installation(installed, retain_mcp_settings(record, installed))
          {:error, :not_found} -> save_installation(nil, record)
          error -> error
        end
      else
        {:error, :marketplace_changed}
      end
    end)
  end

  defp tag_release(release, source) do
    Map.merge(release, %{"url" => source["url"], "marketplace_id" => source["id"]})
  end

  defp fetch_git(source) do
    with {:ok, token} <- resolve_credential(source["credential_id"]) do
      Git.snapshot(source["url"], source["ref"],
        token: token,
        username: source["git_username"]
      )
    end
  end

  defp index_entries(files) do
    case Map.fetch(files, @index) do
      {:ok, bytes} ->
        case JSON.decode(bytes) do
          {:ok, %{"plugins" => plugins}} when is_list(plugins) -> {:ok, plugins}
          _ -> {:error, :invalid_marketplace}
        end

      :error ->
        {:error, :marketplace_index_missing}
    end
  end

  defp build_plugins(source, files, modes, entries) do
    duplicates =
      entries
      |> Enum.frequencies_by(fn
        %{"name" => name} when is_binary(name) -> name
        _ -> nil
      end)
      |> Map.filter(fn {name, count} -> name != nil and count > 1 end)

    Enum.reduce(entries, {[], []}, fn entry, {plugins, errors} ->
      result =
        if is_map(entry) and is_map_key(duplicates, entry["name"]) do
          {:error, :ambiguous_marketplace_entry}
        else
          git_release(source, files, modes, entry)
        end

      case result do
        {:ok, release, _download} -> {plugins ++ [release], errors}
        {:error, reason} -> {plugins, errors ++ [reason]}
      end
    end)
  end

  defp match_git_release(source, files, modes, entries, plugin_id, release_id, digest) do
    Enum.find_value(entries, {:error, :release_changed}, fn entry ->
      case git_release(source, files, modes, entry) do
        {:ok,
         %{"plugin_id" => ^plugin_id, "release_id" => ^release_id, "artifact_digest" => ^digest} =
             release, download} ->
          {:ok, release, download}

        _ ->
          nil
      end
    end)
  end

  defp git_release(source, files, modes, entry) do
    with {:ok, name, path} <- local_source(entry),
         {:ok, package_files, package_modes} <- slice_plugin(files, modes, path),
         {package_files, package_modes} <- ensure_root_manifest(package_files, package_modes),
         {:ok, package} <- load_plugin(package_files),
         :ok <- name_matches(package, name),
         {:ok, bytes} <- Archive.pack(package_files, modes: package_modes) do
      digest = Archive.digest(bytes)
      plugin_id = PluginInventory.component_id([source["id"], name])
      release_id = PluginInventory.component_id([source["id"], name, digest])

      release = %{
        "name" => name,
        "plugin_id" => plugin_id,
        "release_id" => release_id,
        "artifact_digest" => digest,
        "manifest" => package.manifest,
        "upstream_version" => package.manifest["version"],
        "url" => source["url"],
        "marketplace_id" => source["id"]
      }

      {:ok, release, %{files: package_files, modes: package_modes, package: package}}
    end
  end

  defp local_source(%{"name" => name} = entry) when is_binary(name) do
    source =
      case entry["source"] do
        path when is_binary(path) -> {:ok, path}
        %{"source" => "local", "path" => path} when is_binary(path) -> {:ok, path}
        %{"type" => "local", "path" => path} when is_binary(path) -> {:ok, path}
        nil -> {:ok, entry["path"] || "."}
        _ -> {:error, :unsupported_marketplace_source}
      end

    with {:ok, path} <- source,
         {:ok, path} <- normalize_plugin_path(path) do
      {:ok, name, path}
    end
  end

  defp local_source(_), do: {:error, :invalid_marketplace}

  defp normalize_plugin_path(path) when path in ["", ".", "./"], do: {:ok, ""}

  defp normalize_plugin_path(path) when is_binary(path) do
    normalized = path |> String.replace_prefix("./", "") |> String.trim_trailing("/")

    invalid =
      not String.valid?(path) or Path.type(path) == :absolute or
        String.contains?(path, ["\\", <<0>>]) or Regex.match?(~r/[[:cntrl:]]/, path) or
        Regex.match?(~r/\A[A-Za-z]:/, path) or
        Enum.any?(String.split(normalized, "/"), &(&1 in ["", ".", ".."]))

    if invalid, do: {:error, :unsafe_plugin_path}, else: {:ok, normalized}
  end

  defp normalize_plugin_path(_), do: {:error, :unsafe_plugin_path}

  defp slice_plugin(files, modes, ""), do: {:ok, files, Map.take(modes, Map.keys(files))}

  defp slice_plugin(files, modes, path) do
    prefix = path <> "/"

    package =
      for {file, bytes} <- files,
          String.starts_with?(file, prefix),
          into: %{},
          do: {String.replace_prefix(file, prefix, ""), bytes}

    package_modes =
      for {file, mode} <- modes,
          String.starts_with?(file, prefix),
          into: %{},
          do: {String.replace_prefix(file, prefix, ""), mode}

    if package == %{}, do: {:error, :missing_plugin_path}, else: {:ok, package, package_modes}
  end

  defp ensure_root_manifest(files, modes) do
    cond do
      Map.has_key?(files, "plugin.json") ->
        {files, modes}

      Map.has_key?(files, ".synapsis-plugin/plugin.json") ->
        {Map.put(files, "plugin.json", files[".synapsis-plugin/plugin.json"]),
         Map.put_new(modes, "plugin.json", 0o644)}

      true ->
        {files, modes}
    end
  end

  defp load_plugin(files) do
    case PluginProtocol.load(files) do
      {:ok, package} -> {:ok, package}
      {:error, _} -> {:error, :invalid_plugin}
    end
  end

  defp name_matches(%{manifest: %{"name" => name}}, name), do: :ok
  defp name_matches(_, _), do: {:error, :plugin_name_mismatch}

  defp client(%{"url" => url, "credential_id" => credential, "enabled" => true}) when url != "" do
    with {:ok, token} <- resolve_credential(credential) do
      {:ok, Client.new(base_url: url, auth: token, transport: &request/1)}
    end
  end

  defp client(_), do: {:error, :not_configured}
  defp resolve_credential(""), do: {:ok, nil}
  defp resolve_credential(id), do: Credentials.resolve(id)

  defp request(%{url: url, headers: headers}) do
    case HTTP.request(url,
           method: :get,
           headers: headers,
           timeout: @request_timeout,
           max_bytes: 33_554_432
         ) do
      {:ok, response} ->
        {:ok, %{status: response.status, body: response.body}}

      {:error, %RequestError{reason: reason}} when reason in [:timeout, :read_idle_timeout] ->
        {:error, :marketplace_timeout}

      {:error, %RequestError{reason: reason}} when reason in [:closed, :econnreset] ->
        {:error, :connection_closed}

      {:error, :response_too_large} ->
        {:error, :response_too_large}

      {:error, _} ->
        {:error, :marketplace_unreachable}
    end
  end

  defp descriptor?(%{
         "name" => name,
         "plugin_id" => id,
         "release_id" => release,
         "artifact_digest" => digest
       }) do
    is_binary(name) and name != "" and match?({:ok, _}, Ecto.UUID.cast(id)) and
      match?({:ok, _}, Ecto.UUID.cast(release)) and is_binary(digest) and
      Regex.match?(~r/\A[a-f0-9]{64}\z/, digest)
  end

  defp descriptor?(_), do: false
end
