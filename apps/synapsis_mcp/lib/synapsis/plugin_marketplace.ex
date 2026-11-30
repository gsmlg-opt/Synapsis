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
      Store.with_write_lock(fn ->
        if settings() == source do
          previous = Store.get(:plugin, record["id"])

          with {:ok, saved} <- Store.put(:plugin, record) do
            case previous do
              {:ok, installed} when installed != saved -> stop_servers(installed)
              _ -> :ok
            end

            {:ok, saved}
          end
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

  def set_enabled(id, enabled) when is_boolean(enabled) do
    Store.with_write_lock(fn ->
      with {:ok, %{"kind" => "marketplace_installation"} = record} <- Store.get(:plugin, id),
           {:ok, saved} <- Store.put(:plugin, Map.put(record, "enabled", enabled)) do
        unless enabled, do: stop_servers(record)
        {:ok, saved}
      else
        {:ok, _} -> {:error, :not_found}
        {:error, _} = error -> error
      end
    end)
  end

  def uninstall(id) do
    Store.with_write_lock(fn ->
      with {:ok, %{"kind" => "marketplace_installation"} = record} <- Store.get(:plugin, id),
           :ok <- Store.delete(:plugin, id) do
        stop_servers(record)
        :ok
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp stop_servers(record) do
    Enum.each(record["mcp"], &Synapsis.MCP.stop(&1["name"]))
  end

  defp check_credential(""), do: :ok

  defp check_credential(id) do
    if match?({:ok, _}, Credentials.get(id)), do: :ok, else: {:error, :credential_unavailable}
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
