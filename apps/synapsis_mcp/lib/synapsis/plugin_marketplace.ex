defmodule Synapsis.PluginMarketplace do
  @moduledoc "Configure a Backplane registry and install its exact marketplace releases."
  alias Backplane.PluginProtocol.Client
  alias Synapsis.{Config.Store, Credentials, PluginInventory, PluginPackage}
  alias Synapsis.Provider.Transport.HTTP

  @settings_id "backplane-marketplace"

  def settings do
    case Store.get(:plugin, @settings_id) do
      {:ok, settings} -> settings
      _ -> %{"url" => "", "credential_id" => ""}
    end
  end

  def configure(url, credential_id) when is_binary(url) and is_binary(credential_id) do
    url = String.trim_trailing(String.trim(url), "/")

    with {:ok, %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil, query: nil}} <-
           URI.new(url),
         true <- scheme in ["http", "https"] and is_binary(host) and host != "",
         :ok <- check_credential(credential_id) do
      Store.put(:plugin, %{"id" => @settings_id, "url" => url, "credential_id" => credential_id})
    else
      {:error, :credential_unavailable} = error -> error
      _ -> {:error, :invalid_marketplace_url}
    end
  end

  def configure(_, _), do: {:error, :invalid_marketplace_url}

  def catalog do
    with {:ok, client} <- client(settings()),
         {:ok, %{"data" => plugins}} when is_list(plugins) <- Client.catalog(client),
         true <- Enum.all?(plugins, &descriptor?/1) do
      {:ok, plugins}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_catalog}
    end
  end

  def install(registry_url, plugin_id, release_id, digest) do
    source = settings()

    with true <- source["url"] == registry_url,
         {:ok, client} <- client(source),
         {:ok,
          %{"plugin_id" => ^plugin_id, "release_id" => ^release_id, "artifact_digest" => ^digest} =
            release} <-
           Client.resolve(client, plugin_id: plugin_id, release_id: release_id),
         true <- descriptor?(release),
         {:ok, download} <- Client.download(client, digest),
         true <- download.package.manifest["name"] == release["name"],
         {:ok, record} <- PluginPackage.prepare(registry_url, release, download) do
      update_installation(fn ->
        if settings() == source do
          previous = Store.get(:plugin, record["id"])

          updated = retain_bindings(record, previous)

          clients =
            case previous do
              {:ok, installed} when installed != updated -> running_clients(installed["mcp"])
              _ -> []
            end

          with {:ok, saved} <- Store.put(:plugin, updated),
               do: {:stop_clients, clients, {:ok, saved}}
        else
          {:error, :marketplace_changed}
        end
      end)
    else
      {:error, _} = error -> error
      _ -> {:error, :release_changed}
    end
  end

  def installed, do: PluginInventory.installed()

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
          clients = running_clients([component])

          components =
            Enum.map(record["mcp"], fn server ->
              if server["id"] == component_id, do: updated, else: server
            end)

          with {:ok, saved} <- Store.put(:plugin, Map.put(record, "mcp", components)),
               do: {:stop_clients, clients, {:ok, saved}}
        end
      else
        {:error, _} = error -> error
        nil -> {:error, :not_found}
        _ -> {:error, :component_changed}
      end
    end)
  end

  defp retain_bindings(record, {:ok, previous}) do
    by_id = Map.new(previous["mcp"] || [], &{&1["id"], &1})

    Map.update!(record, "mcp", fn components ->
      Enum.map(components, fn component ->
        target = component["url"]
        transport = component["transport"]

        case by_id[component["id"]] do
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

  defp retain_bindings(record, _), do: record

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
      with {:ok, %{"kind" => "marketplace_installation"} = record} <- Store.get(:plugin, id),
           clients = if(enabled, do: [], else: running_clients(record["mcp"])),
           {:ok, saved} <- Store.put(:plugin, Map.put(record, "enabled", enabled)) do
        {:stop_clients, clients, {:ok, saved}}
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
        {:stop_clients, clients, :ok}
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp running_clients(components) do
    for component <- components,
        {pid, _} <- Registry.lookup(Synapsis.MCP.Registry, component["name"]),
        do: pid
  end

  # Starting an MCP under the DynamicSupervisor also takes the configuration write lock.
  # Snapshot old PIDs before publishing the receipt and await their shutdown outside the lock.
  defp update_installation(commit) do
    case Store.with_write_lock(commit) do
      {:stop_clients, clients, result} ->
        Enum.each(clients, &Synapsis.MCP.stop_pid/1)
        result

      result ->
        result
    end
  end

  defp check_credential(""), do: :ok

  defp check_credential(id) do
    if match?({:ok, _}, Credentials.version(id)), do: :ok, else: {:error, :credential_unavailable}
  end

  defp client(%{"url" => url, "credential_id" => credential}) when url != "" do
    with {:ok, token} <- resolve_credential(credential) do
      {:ok, Client.new(base_url: url, auth: token, transport: &request/1)}
    end
  end

  defp client(_), do: {:error, :not_configured}
  defp resolve_credential(""), do: {:ok, nil}
  defp resolve_credential(id), do: Credentials.resolve(id)

  defp request(%{url: url, headers: headers}) do
    case HTTP.request(url, method: :get, headers: headers, timeout: 30_000, max_bytes: 33_554_432) do
      {:ok, response} -> {:ok, %{status: response.status, body: response.body}}
      {:error, _} -> {:error, :marketplace_unreachable}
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
