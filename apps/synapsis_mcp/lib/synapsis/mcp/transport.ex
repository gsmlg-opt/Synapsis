defmodule Synapsis.MCP.Transport do
  @moduledoc """
  Maps a `Synapsis.MCPConfig` to a `Backplane.McpProtocol.Client` transport tuple.

  Single source of truth for transport option names and protocol-version
  compatibility; if `backplane_mcp_protocol` changes a key, change it here only.

  Option keys verified against `backplane_mcp_protocol` 1.6.3:

    * `:stdio` — `command` (required), `args`, `env`
      (`Backplane.McpProtocol.Transport.STDIO` options schema).
    * `:streamable_http` — `base_url` (required), `mcp_path`, `headers`
      (`Backplane.McpProtocol.Transport.StreamableHTTP` options schema).
      Backplane requests `URI.append_path(base_url, mcp_path)` (mcp_path
      default `/mcp`), so the configured path is passed separately and its
      raw query is retained on the base URI.
    * `:sse` — `server: [base_url: ...]` (nested, required) and top-level
      `headers` (`Backplane.McpProtocol.Transport.SSE` options schema).
  """
  alias Synapsis.MCPConfig
  alias Synapsis.Backplane.ProviderSource

  @credential_encrypted_key "backplane_credential_encrypted"
  @credential_mode_key "backplane_credential_mode"
  @current_protocol_version "2025-06-18"
  @legacy_sse_protocol_version "2024-11-05"

  @spec build(MCPConfig.t()) :: tuple()
  def build(%MCPConfig{transport: "stdio"} = c) do
    opts = [command: c.command, args: c.args || [], env: c.env || %{}]

    case c.config do
      %{"plugin_cwd" => cwd, "plugin_release_id" => _} -> {:stdio, Keyword.put(opts, :cwd, cwd)}
      _ -> {:stdio, opts}
    end
  end

  def build(%MCPConfig{transport: "streamable_http"} = c) do
    {base_url, mcp_path} = split_url(resolved_url(c))

    {:streamable_http, [base_url: base_url, mcp_path: mcp_path] ++ http_headers(c)}
  end

  def build(%MCPConfig{transport: "sse"} = c) do
    {:sse, server: [base_url: resolved_url(c)], headers: resolved_headers(c)}
  end

  @spec protocol_version(MCPConfig.t()) :: String.t()
  def protocol_version(%MCPConfig{transport: "sse"}), do: @legacy_sse_protocol_version
  def protocol_version(%MCPConfig{}), do: @current_protocol_version

  # URI.append_path/2 updates only the path. Leave the query on the base URI
  # to preserve repeated parameters, percent escapes, and their order.
  defp split_url(url) do
    uri = URI.parse(url)

    base =
      URI.to_string(%URI{scheme: uri.scheme, host: uri.host, port: uri.port, query: uri.query})

    path =
      case uri.path do
        nil -> "/mcp"
        "" -> "/mcp"
        p -> p
      end

    {base, path}
  end

  defp resolved_url(%MCPConfig{provider_id: id, config: config} = record) when is_binary(id) do
    if config["provider_url_override"] == false do
      case ProviderSource.get(id) do
        {:ok, source} -> source.endpoint <> "/mcp"
        _ -> record.url
      end
    else
      record.url
    end
  end

  defp resolved_url(record), do: record.url

  defp http_headers(%MCPConfig{config: %{"plugin_credential_id" => _}} = config) do
    headers =
      Map.reject(config.headers || %{}, fn {key, _} -> String.downcase(key) == "authorization" end)

    [
      headers: headers,
      headers_provider: fn ->
        with {:ok, token} <- Synapsis.MCPConfigs.plugin_credential(config) do
          {:ok, %{"authorization" => "Bearer " <> token}}
        end
      end,
      http_options: [allowed_origin: config.url]
    ]
  end

  defp http_headers(config), do: [headers: resolved_headers(config)]

  defp resolved_headers(%MCPConfig{provider_id: id} = config) when is_binary(id) do
    headers =
      Map.reject(config.headers || %{}, fn {key, _} -> String.downcase(key) == "authorization" end)

    case ProviderSource.get(id) do
      {:ok, %{credential: credential}} when is_binary(credential) ->
        Map.put(headers, "authorization", "Bearer " <> credential)

      _ ->
        headers
    end
  end

  defp resolved_headers(%MCPConfig{} = config) do
    Map.merge(config.headers || %{}, source_headers(config.config || %{}))
  end

  defp source_headers(%{"backplane_source_id" => source_id} = config) do
    with {:ok, %{enabled: true} = connection} <-
           Synapsis.Backplane.Connection.get(source_id),
         {:ok, credential} <-
           applied_credential(config, connection),
         true <- is_binary(credential) do
      %{"authorization" => "Bearer " <> credential}
    else
      _missing_or_keyless -> %{}
    end
  end

  defp source_headers(_config), do: %{}

  defp applied_credential(config, connection) do
    case Map.get(config, @credential_mode_key) do
      "keyless" ->
        {:ok, nil}

      "encrypted" ->
        unseal_applied_credential(config)

      nil ->
        if Map.has_key?(config, @credential_encrypted_key),
          do: unseal_applied_credential(config),
          else: {:ok, connection.credential}

      _invalid ->
        {:error, :invalid_backplane_credential_mode}
    end
  end

  defp unseal_applied_credential(config) do
    config
    |> Map.get(@credential_encrypted_key)
    |> Synapsis.Backplane.Connection.unseal_credential()
  end
end
