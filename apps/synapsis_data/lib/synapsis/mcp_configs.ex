defmodule Synapsis.MCPConfigs do
  @moduledoc """
  Context for MCP server configs, backed by `Config.Store` type `:mcp`.

  Records persist in the file-backed `Config.Store` (`mcp.toml`) and round-trip
  as `%MCPConfig{}` structs.
  """
  alias Synapsis.{Config.Store, MCPConfig}

  @store_type :mcp

  @doc "List all MCP configs ordered by name."
  def list do
    @store_type |> Store.list() |> Enum.map(&to_struct/1) |> Enum.sort_by(& &1.name)
  end

  @doc "Use the provider label for legacy generated names and the configured name otherwise."
  def display_name(%{name: name, provider_id: id, config: %{"backplane_source_id" => source_id}})
      when is_binary(id) and is_binary(source_id) do
    generated = "backplane-provider-" <> id

    if name in [
         "backplane-" <> source_id,
         generated,
         generated <> "-" <> String.slice(source_id, 0, 8)
       ] do
      case Store.get(:provider, id) do
        {:ok, %{"name" => provider_name}} -> provider_name
        _ -> name
      end
    else
      name
    end
  end

  def display_name(source), do: source.name

  @doc """
  Source label used in the runtime tool flow.

  The label is one `::` segment. A UUID-shaped label would be indistinguishable
  from the stored source id, so it is rejected.
  """
  def flow_segment(config) do
    name = display_name(config)
    if flow_segment?(name), do: {:ok, name}, else: {:error, :invalid_mcp_name}
  end

  def flow_segment?(name) when is_binary(name) do
    String.trim(name) != "" and String.length(name) <= 255 and
      not String.contains?(name, ["::", "\0"]) and not canonical_uuid?(name)
  end

  def flow_segment?(_name), do: false

  # `Ecto.UUID.cast/1` accepts every 16-byte binary as a raw UUID. A source name
  # such as `native-tools-963` is 16 bytes and must stay a flow label. Only the
  # canonical text form collides with a stored source id.
  defp canonical_uuid?(name) do
    case Ecto.UUID.cast(name) do
      {:ok, cast} -> cast == String.downcase(name)
      :error -> false
    end
  end

  @doc "Runtime tool name `mcp::<source name>::<raw>`. The stored id only locates the server."
  def flow_tool_name(source_id, raw_name)
      when is_binary(source_id) and is_binary(raw_name) do
    case get(source_id) do
      nil ->
        {:error, :missing}

      config ->
        case flow_segment(config) do
          {:ok, segment} -> {:ok, "mcp::#{segment}::#{raw_name}"}
          error -> error
        end
    end
  end

  def flow_tool_name(_source_id, _raw_name), do: {:error, :invalid_mcp_name}

  @doc "Find the one saved server addressed by its id or its flow name."
  def locate(segment) when is_binary(segment) do
    case Enum.filter(list(), &(&1.id == segment or match?({:ok, ^segment}, flow_segment(&1)))) do
      [config] -> {:ok, config}
      _ -> :error
    end
  end

  def locate(_segment), do: :error

  @doc "List enabled MCP configs."
  def enabled, do: Enum.filter(list(), &runtime_available?/1)

  @doc "Whether an MCP config may participate in runtime operations."
  def runtime_available?(%MCPConfig{enabled: true, config: config} = record) do
    config = config || %{}

    match?({:ok, _}, plugin_credential(record)) and
      provider_available?(record.provider_id) and provider_link_current?(record, config) and
      (not backplane_managed?(config) or
         (Map.get(config, "backplane_available", Map.get(config, :backplane_available)) != false and
            source_connection_enabled?(config)))
  end

  def runtime_available?(_config), do: false

  @doc false
  def plugin_credential(%MCPConfig{
        id: component_id,
        provider_id: nil,
        transport: "streamable_http",
        url: url,
        config:
          %{
            "plugin_release_id" => _,
            "plugin_credential_id" => credential_id,
            "plugin_credential_url" => url
          } = binding
      })
      when is_binary(credential_id) and is_binary(url) do
    case Synapsis.PluginInventory.component(:mcp, component_id) do
      {:ok, %{"transport" => "streamable_http", "url" => ^url, "config" => ^binding}} ->
        Synapsis.Credentials.resolve(credential_id)

      _ ->
        {:error, :credential_unavailable}
    end
  end

  def plugin_credential(%MCPConfig{config: %{"plugin_credential_id" => _}}),
    do: {:error, :credential_unavailable}

  def plugin_credential(%MCPConfig{}), do: {:ok, nil}

  @doc false
  def reconciliation_available?(%MCPConfig{enabled: true, config: config} = record) do
    config = config || %{}

    provider_available?(record.provider_id) and backplane_managed?(config) and
      Map.get(config, "backplane_available", Map.get(config, :backplane_available)) != false and
      source_connection_reconcilable?(config)
  end

  def reconciliation_available?(_config), do: false

  @doc "Whether this MCP source may use server-provided tool annotations for daemon safety."
  def trust_tool_annotations?(%MCPConfig{enabled: true, config: config}) when is_map(config) do
    with true <- backplane_managed?(config),
         source_id when is_binary(source_id) and source_id != "" <-
           Map.get(config, "backplane_source_id", Map.get(config, :backplane_source_id)),
         {:ok, connection} when is_map(connection) <- Store.get(:backplane, source_id),
         true <- source_connection_available?(connection, "tools"),
         {:ok, options} <- connection_options(connection) do
      Map.get(options, "trust_mcp_annotations") == true
    else
      _untrusted -> false
    end
  end

  def trust_tool_annotations?(_config), do: false

  @doc "Get an MCP config by id."
  def get(id) do
    case Store.get(@store_type, id) do
      {:ok, map} -> to_struct(map)
      _ -> nil
    end
  end

  @doc "Get an MCP config by name."
  def get_by_name(name), do: Enum.find(list(), &(&1.name == name))

  @doc "Validate a user-entered name for a provider-backed MCP server."
  def validate_name(name, id) when is_binary(name) do
    name = String.trim(name)

    cond do
      not flow_segment?(name) -> {:error, :invalid_mcp_name}
      Enum.any?(list(), &(&1.name == name and &1.id != id)) -> {:error, :mcp_name_taken}
      true -> {:ok, name}
    end
  end

  def validate_name(_name, _id), do: {:error, :invalid_mcp_name}

  @doc "Create an MCP config."
  def create(attrs) when is_map(attrs),
    do: persist(MCPConfig.changeset(%MCPConfig{}, attrs))

  @doc "Update an MCP config."
  def update(%MCPConfig{} = config, attrs),
    do: persist(MCPConfig.changeset(config, attrs))

  @doc "Change only the enabled flag of a stored custom or provider MCP server."
  def set_enabled(id, enabled) when is_binary(id) and is_boolean(enabled) do
    with {:ok, record} <- Store.merge_existing(@store_type, id, %{enabled: enabled}) do
      {:ok, to_struct(record)}
    end
  end

  @doc "Delete an MCP config."
  def delete(%MCPConfig{} = config) do
    with :ok <- Store.delete(@store_type, config.id) do
      {:ok, config}
    end
  end

  # ── internals ──────────────────────────────────────────────────────────────

  defp backplane_managed?(config) do
    Map.get(config, "managed_by", Map.get(config, :managed_by)) == "backplane" or
      not is_nil(Map.get(config, "backplane_source_id", Map.get(config, :backplane_source_id)))
  end

  defp source_connection_enabled?(config) do
    case Map.get(config, "backplane_source_id", Map.get(config, :backplane_source_id)) do
      source_id when is_binary(source_id) and source_id != "" ->
        case Store.get(:backplane, source_id) do
          {:ok, connection} when is_map(connection) ->
            source_connection_available?(connection, "tools")

          _missing_or_malformed ->
            false
        end

      _missing_or_malformed ->
        false
    end
  end

  defp source_connection_reconcilable?(config) do
    case Map.get(config, "backplane_source_id", Map.get(config, :backplane_source_id)) do
      source_id when is_binary(source_id) and source_id != "" ->
        case Store.get(:backplane, source_id) do
          {:ok, connection} when is_map(connection) ->
            provider_available?(
              Map.get(connection, "provider_id", Map.get(connection, :provider_id))
            ) and
              Map.get(connection, "enabled", Map.get(connection, :enabled)) == true and
              match?({:ok, %{}}, connection_metadata(connection))

          _missing_or_malformed ->
            false
        end

      _missing_or_malformed ->
        false
    end
  end

  defp provider_link_current?(record, config) do
    case Map.get(config, "backplane_source_id") do
      source_id when is_binary(source_id) ->
        case Store.get(:backplane, source_id) do
          {:ok, %{"provider_id" => id}} when is_binary(id) -> record.provider_id == id
          _ -> true
        end

      _ ->
        true
    end
  end

  defp provider_available?(nil), do: true

  defp provider_available?(id) do
    with {:ok, %{"enabled" => true} = provider} <- Store.get(:provider, id) do
      is_nil(provider["credential_id"]) or
        match?({:ok, _}, Synapsis.Credentials.resolve(provider["credential_id"]))
    else
      _ -> false
    end
  end

  defp source_connection_available?(connection, surface) do
    with true <-
           provider_available?(
             Map.get(connection, "provider_id", Map.get(connection, :provider_id))
           ),
         true <- Map.get(connection, "enabled", Map.get(connection, :enabled)) == true,
         {:ok, metadata} <- connection_metadata(connection),
         blocked when is_list(blocked) <- Map.get(metadata, "runtime_blocked_surfaces", []),
         true <- Enum.all?(blocked, &is_binary/1) do
      surface not in blocked
    else
      _missing_or_malformed -> false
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
              _invalid -> {:error, :invalid_metadata}
            end

          _malformed ->
            {:error, :invalid_metadata}
        end
    end
  end

  defp connection_options(connection) do
    case Map.get(connection, "connection_options", Map.get(connection, :connection_options)) do
      options when is_map(options) ->
        {:ok, options}

      nil ->
        case Map.get(
               connection,
               "connection_options_json",
               Map.get(connection, :connection_options_json)
             ) do
          encoded when is_binary(encoded) ->
            case Formata.JSON.decode(encoded) do
              {:ok, options} when is_map(options) -> {:ok, options}
              _invalid -> {:error, :invalid_connection_options}
            end

          _missing_or_malformed ->
            {:error, :invalid_connection_options}
        end

      _malformed ->
        {:error, :invalid_connection_options}
    end
  end

  defp persist(%Ecto.Changeset{valid?: true} = changeset) do
    record = changeset |> Ecto.Changeset.apply_changes() |> ensure_id()

    result =
      if changeset.data.id,
        do: Store.replace_existing(@store_type, record.id, to_store_map(record)),
        else: Store.put(@store_type, to_store_map(record))

    case result do
      :ok -> {:ok, record}
      {:ok, _} -> {:ok, record}
      error -> error
    end
  end

  defp persist(%Ecto.Changeset{} = changeset), do: {:error, changeset}

  defp ensure_id(%MCPConfig{id: nil} = r), do: %{r | id: Ecto.UUID.generate()}
  defp ensure_id(%MCPConfig{} = r), do: r

  defp to_struct(map) do
    map = decode_backplane_tools(map)

    %MCPConfig{}
    |> MCPConfig.changeset(map)
    |> Ecto.Changeset.apply_changes()
    |> put_id(map)
  end

  defp put_id(record, map), do: %{record | id: map["id"] || record.id}

  # JSON schemas can contain nulls, which TOML cannot represent.
  defp encode_backplane_tools(config) do
    case Map.get(config, "backplane_tools", Map.get(config, :backplane_tools)) do
      tools when is_list(tools) ->
        config
        |> Map.drop(["backplane_tools", :backplane_tools])
        |> Map.put("backplane_tools_json", Formata.JSON.encode!(tools))

      _other ->
        config
    end
  end

  defp decode_backplane_tools(%{"config" => %{"backplane_tools_json" => json} = config} = map)
       when is_binary(json) do
    case Formata.JSON.decode(json) do
      {:ok, tools} when is_list(tools) ->
        Map.put(
          map,
          "config",
          config |> Map.delete("backplane_tools_json") |> Map.put("backplane_tools", tools)
        )

      _invalid ->
        map
    end
  end

  defp decode_backplane_tools(map), do: map

  defp to_store_map(%MCPConfig{} = r) do
    %{
      "id" => r.id,
      "name" => r.name,
      "provider_id" => r.provider_id,
      "transport" => r.transport,
      "tool_timeout_sec" => r.tool_timeout_sec,
      "enabled" => r.enabled,
      "command" => r.command,
      "args" => r.args || [],
      "env" => r.env || %{},
      "url" => r.url,
      "headers" => r.headers || %{},
      "config" => encode_backplane_tools(r.config || %{})
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end
end
