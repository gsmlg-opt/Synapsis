defmodule Synapsis.MCP.HttpQueryFunctionalTest do
  use ExUnit.Case, async: false
  @moduletag :functional

  alias Synapsis.MCP
  alias Synapsis.MCP.Server
  alias Synapsis.MCPConfigs

  defmodule EchoEndpoint do
    import Plug.Conn

    def init(owner), do: owner

    def call(%{method: "POST"} = conn, owner) do
      {:ok, body, conn} = read_body(conn)
      request = Formata.JSON.decode!(body)
      send(owner, {:request, request["method"], conn.request_path, conn.query_string})

      if request["id"] do
        reply = %{jsonrpc: "2.0", id: request["id"], result: result(request)}

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Formata.JSON.encode!(reply))
      else
        send_resp(conn, 202, "")
      end
    end

    def call(conn, _owner), do: send_resp(conn, 405, "")

    defp result(%{"method" => "initialize", "params" => params}) do
      %{
        protocolVersion: params["protocolVersion"],
        serverInfo: %{name: "query-regression", version: "1"},
        capabilities: %{tools: %{}}
      }
    end

    defp result(%{"method" => "tools/list"}) do
      %{tools: [%{name: "echo", description: "Echo text", inputSchema: %{type: "object"}}]}
    end

    defp result(%{"method" => "tools/call", "params" => %{"name" => "echo", "arguments" => args}}) do
      %{content: [%{type: "text", text: args["text"]}]}
    end
  end

  test "initialize, discovery and invocation send the exact endpoint path and query" do
    listener =
      start_supervised!(
        {Gaoxy.HTTP, id: __MODULE__, plug: {EchoEndpoint, self()}, ip: {127, 0, 0, 1}, port: 0}
      )

    %{local: {:ok, {_address, port}}} = Gaoxy.info(listener, __MODULE__)
    path = "/endpoints/team/mcp"
    query = "tenant=blue%2Fgreen&label=a+b&label=a%2Bb"

    assert {:ok, config} =
             MCPConfigs.create(%{
               name: "query-routing-#{System.unique_integer([:positive])}",
               transport: "streamable_http",
               url: "http://127.0.0.1:#{port}#{path}?#{query}"
             })

    on_exit(fn ->
      MCP.stop(config.name)
      MCPConfigs.delete(config)
    end)

    assert {:ok, pid} = MCP.start(config)
    assert :ok = Server.await_ready(pid)
    assert {:ok, snapshot} = MCP.runtime_snapshot(config.id)
    text = Ecto.UUID.generate()

    assert {:ok, %{"content" => [%{"type" => "text", "text" => ^text}]}} =
             Server.runtime_call(snapshot, "echo", %{"text" => text}, 2_000)

    for method <- ~w(initialize notifications/initialized tools/list tools/call) do
      assert_receive {:request, ^method, ^path, ^query}
    end
  end
end
