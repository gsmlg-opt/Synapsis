defmodule Synapsis.MCPConfigsTest do
  use ExUnit.Case, async: false

  alias Synapsis.Config.Store
  alias Synapsis.{MCPConfig, MCPConfigs}

  setup do
    Synapsis.DataCase.clear_config_store(:backplane)

    on_exit(fn ->
      for c <- MCPConfigs.list(), do: MCPConfigs.delete(c)
      Synapsis.DataCase.clear_config_store(:backplane)
    end)

    :ok
  end

  test "create + get_by_name round-trips a stdio config" do
    {:ok, cfg} =
      MCPConfigs.create(%{
        name: "ctx7_#{System.unique_integer([:positive])}",
        transport: "stdio",
        command: "uvx",
        args: ["mcp-server-context7"],
        env: %{"TOKEN" => "abc"},
        enabled: true
      })

    assert cfg.transport == "stdio"
    assert MCPConfigs.get_by_name(cfg.name).command == "uvx"
  end

  test "each MCP server can override the five-minute tool timeout" do
    attrs = %{name: "slow-mcp", transport: "stdio", command: "test"}

    assert {:ok, config} = MCPConfigs.create(attrs)
    assert MCPConfig.tool_timeout_ms(config) == 300_000

    assert {:ok, _} = MCPConfigs.update(config, %{tool_timeout_sec: 480})
    assert :ok = Store.reload(:mcp)
    configured = MCPConfigs.get(config.id)
    assert MCPConfig.tool_timeout_ms(configured) == 480_000

    for invalid <- [0, -1, 601, "soon"] do
      assert {:error, changeset} = MCPConfigs.update(configured, %{tool_timeout_sec: invalid})
      assert errors_on(changeset).tool_timeout_sec == ["is invalid"]
    end

    assert {:ok, _} = MCPConfigs.update(configured, %{tool_timeout_sec: nil})
    assert :ok = Store.reload(:mcp)
    assert MCPConfig.tool_timeout_ms(MCPConfigs.get(config.id)) == 300_000
  end

  test "Backplane tool JSON schemas preserve nulls through persistence and reload" do
    source_id = Ecto.UUID.generate()
    assert {:ok, _} = Store.put(:backplane, %{"id" => source_id, "enabled" => true})

    tools = [
      %{
        "name" => "search",
        "inputSchema" => %{
          "$schema" => "https://json-schema.org/draft/2020-12/schema",
          "type" => "object",
          "properties" => %{
            "query.text" => %{"type" => "string", "default" => nil},
            "search options" => %{
              "enum" => [nil, %{"nested" => [nil, [nil]]}],
              "default" => [nil]
            }
          }
        }
      }
    ]

    config = %{"backplane_source_id" => source_id, "backplane_tools" => tools}

    assert {:ok, mcp} =
             MCPConfigs.create(%{
               name: "null-schema",
               transport: "stdio",
               command: "test",
               config: config
             })

    assert mcp.config == config
    assert :ok = Store.reload(:mcp)
    assert MCPConfigs.get(mcp.id).config == config
    assert Enum.find(MCPConfigs.list(), &(&1.id == mcp.id)).config == config
    assert {:ok, stored} = Store.get(:mcp, mcp.id)
    assert stored["config"]["backplane_source_id"] == source_id
    assert Formata.JSON.decode!(stored["config"]["backplane_tools_json"]) == tools
    refute Map.has_key?(stored["config"], "backplane_tools")

    updated_config = Map.put(config, "backplane_tools", [%{"inputSchema" => %{"enum" => [nil]}}])
    assert {:ok, _} = MCPConfigs.update(mcp, %{config: updated_config})

    assert {:ok, %{enabled: false, config: ^updated_config}} =
             MCPConfigs.set_enabled(mcp.id, false)

    assert :ok = Store.reload(:mcp)
    refute MCPConfigs.get(mcp.id).enabled
    assert MCPConfigs.get(mcp.id).config == updated_config
  end

  test "legacy Backplane tool lists remain readable and migrate on update" do
    tools = [%{"name" => "legacy", "inputSchema" => %{"type" => "object"}}]

    legacy = %{
      "id" => Ecto.UUID.generate(),
      "name" => "legacy-schema",
      "transport" => "stdio",
      "command" => "test",
      "config" => %{"backplane_tools" => tools}
    }

    assert {:ok, _} = Store.put(:mcp, legacy)
    assert :ok = Store.reload(:mcp)
    assert mcp = MCPConfigs.get(legacy["id"])
    assert mcp.config == legacy["config"]
    assert {:ok, _} = MCPConfigs.update(mcp, %{enabled: false})
    assert :ok = Store.reload(:mcp)
    assert MCPConfigs.get(mcp.id).config == legacy["config"]
  end

  test "rejects unknown transport" do
    {:error, changeset} =
      MCPConfigs.create(%{name: "bad", transport: "carrier-pigeon", command: "x"})

    assert "is invalid" in errors_on(changeset).transport
  end

  test "rejects invalid HTTP headers before persisting a config" do
    for headers <- [
          %{"{\"Authorization\"" => "\"Bearer test-token\"}"},
          %{"Bad Header" => "value"},
          %{"X-Test" => "value\r\nInjected: value"},
          %{"X-Test" => 123}
        ] do
      assert {:error, changeset} =
               MCPConfigs.create(%{
                 name: "invalid-headers",
                 transport: "streamable_http",
                 url: "http://localhost/mcp",
                 headers: headers
               })

      assert errors_on(changeset).headers != []
      assert MCPConfigs.get_by_name("invalid-headers") == nil
    end
  end

  test "invalid header updates preserve the existing HTTP config" do
    headers = %{"Authorization" => "Bearer test-token", "X-Client" => "synapsis:local"}

    assert {:ok, config} =
             MCPConfigs.create(%{
               name: "valid-headers",
               transport: "streamable_http",
               url: "http://localhost/mcp",
               headers: headers
             })

    assert {:error, _changeset} =
             MCPConfigs.update(config, %{headers: %{"{\"Authorization\"" => "bad"}})

    assert MCPConfigs.get(config.id).headers == headers
  end

  test "enabled/0 returns only effectively available configs" do
    suffix = System.unique_integer([:positive])

    assert {:ok, _connection} =
             Store.put(:backplane, %{
               "id" => "source-1",
               "name" => "source-1",
               "enabled" => true
             })

    {:ok, local} =
      MCPConfigs.create(%{
        name: "local-#{suffix}",
        transport: "stdio",
        command: "local-command",
        config: %{"backplane_available" => false}
      })

    {:ok, local_disabled} =
      MCPConfigs.create(%{
        name: "local-disabled-#{suffix}",
        transport: "stdio",
        command: "local-command",
        enabled: false
      })

    {:ok, managed} =
      MCPConfigs.create(%{
        name: "managed-#{suffix}",
        transport: "stdio",
        command: "managed-command",
        config: %{
          "managed_by" => "backplane",
          "backplane_source_id" => "source-1",
          "backplane_available" => true
        }
      })

    {:ok, unavailable} =
      MCPConfigs.create(%{
        name: "unavailable-#{suffix}",
        transport: "stdio",
        command: "managed-command",
        config: %{
          "managed_by" => "backplane",
          "backplane_source_id" => "source-1",
          "backplane_available" => false
        }
      })

    assert Enum.map(MCPConfigs.enabled(), & &1.id) |> Enum.sort() ==
             Enum.sort([local.id, managed.id])

    assert Enum.all?([local, local_disabled, managed, unavailable], fn config ->
             MCPConfigs.get(config.id)
           end)
  end

  test "managed configs require a present, enabled, well-formed source connection" do
    source_id = Ecto.UUID.generate()

    config = %MCPConfig{
      name: "managed-source-guard",
      transport: "stdio",
      command: "managed-command",
      enabled: true,
      config: %{
        "managed_by" => "backplane",
        "backplane_source_id" => source_id,
        "backplane_available" => true
      }
    }

    refute MCPConfigs.runtime_available?(config)

    assert {:ok, _connection} =
             Store.put(:backplane, %{"id" => source_id, "enabled" => false})

    refute MCPConfigs.runtime_available?(config)

    assert {:ok, _connection} =
             Store.put(:backplane, %{"id" => source_id, "enabled" => "true"})

    refute MCPConfigs.runtime_available?(config)

    assert {:ok, _connection} =
             Store.put(:backplane, %{"id" => source_id, "enabled" => true})

    assert MCPConfigs.runtime_available?(config)

    assert {:ok, _connection} =
             Store.put(:backplane, %{
               "id" => source_id,
               "enabled" => true,
               "metadata_json" => Formata.JSON.encode!(%{"runtime_blocked_surfaces" => ["tools"]})
             })

    refute MCPConfigs.runtime_available?(config)

    assert {:ok, _connection} =
             Store.put(:backplane, %{
               "id" => source_id,
               "enabled" => true,
               "metadata_json" =>
                 Formata.JSON.encode!(%{"runtime_blocked_surfaces" => ["skills"]})
             })

    assert MCPConfigs.runtime_available?(config)

    assert {:ok, _connection} =
             Store.put(:backplane, %{
               "id" => source_id,
               "enabled" => true,
               "metadata_json" => "invalid"
             })

    refute MCPConfigs.runtime_available?(config)

    assert :ok = Store.delete(:backplane, source_id)
    refute MCPConfigs.runtime_available?(config)
  end

  test "managed configs fail closed when source metadata JSON is not an object" do
    source_id = Ecto.UUID.generate()

    config = %MCPConfig{
      name: "managed-source-metadata-shape",
      transport: "stdio",
      command: "managed-command",
      enabled: true,
      config: %{
        "managed_by" => "backplane",
        "backplane_source_id" => source_id,
        "backplane_available" => true
      }
    }

    for metadata_json <- ["null", "[]"] do
      assert {:ok, _connection} =
               Store.put(:backplane, %{
                 "id" => source_id,
                 "enabled" => true,
                 "metadata_json" => metadata_json
               })

      refute MCPConfigs.runtime_available?(config)
    end
  end

  test "MCP annotation trust requires an enabled Backplane source and explicit local opt-in" do
    source_id = Ecto.UUID.generate()

    local = %MCPConfig{name: "local", enabled: true, config: %{}}

    managed = %MCPConfig{
      name: "managed",
      enabled: true,
      config: %{
        "managed_by" => "backplane",
        "backplane_source_id" => source_id,
        "backplane_available" => true
      }
    }

    refute MCPConfigs.trust_tool_annotations?(local)
    refute MCPConfigs.trust_tool_annotations?(managed)

    assert {:ok, _connection} =
             Store.put(:backplane, %{
               "id" => source_id,
               "enabled" => true,
               "connection_options_json" =>
                 Formata.JSON.encode!(%{"trust_mcp_annotations" => false})
             })

    refute MCPConfigs.trust_tool_annotations?(managed)

    assert {:ok, _connection} =
             Store.put(:backplane, %{
               "id" => source_id,
               "enabled" => true,
               "connection_options_json" =>
                 Formata.JSON.encode!(%{"trust_mcp_annotations" => true})
             })

    assert MCPConfigs.trust_tool_annotations?(managed)

    for malformed <- ["true", "null", "[]", "not-json"] do
      assert {:ok, _connection} =
               Store.put(:backplane, %{
                 "id" => source_id,
                 "enabled" => true,
                 "connection_options_json" => malformed
               })

      refute MCPConfigs.trust_tool_annotations?(managed)
    end

    assert {:ok, _connection} =
             Store.put(:backplane, %{
               "id" => source_id,
               "enabled" => false,
               "connection_options_json" =>
                 Formata.JSON.encode!(%{"trust_mcp_annotations" => true})
             })

    refute MCPConfigs.trust_tool_annotations?(managed)
  end

  test "a 16-byte source name stays a flow label and a canonical id does not" do
    name = "native-tools-963"
    assert byte_size(name) == 16
    assert MCPConfigs.flow_segment?(name)
    assert {:error, :invalid_mcp_name} = MCPConfigs.validate_name(Ecto.UUID.generate(), nil)
    assert {:error, :invalid_mcp_name} = MCPConfigs.validate_name("server::name", nil)

    assert {:ok, config} =
             MCPConfigs.create(%{name: name, transport: "stdio", command: "test"})

    assert MCPConfigs.flow_tool_name(config.id, "web::fetch") ==
             {:ok, "mcp::#{name}::web::fetch"}

    assert {:ok, ^config} = MCPConfigs.locate(name)
    assert {:ok, ^config} = MCPConfigs.locate(config.id)
  end

  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, _opts} -> msg end)
  end
end
