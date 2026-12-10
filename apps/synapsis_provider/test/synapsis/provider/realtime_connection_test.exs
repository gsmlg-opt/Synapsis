defmodule Synapsis.Provider.Realtime.ConnectionTest do
  use ExUnit.Case, async: true

  alias HTTP.WebSocket
  alias HTTP.WebSocket.Event.Close
  alias Synapsis.Provider.Realtime.Connection

  test "a policy rejection is distinct from a lost Realtime connection" do
    socket = %WebSocket{}

    assert Connection.receive_event({WebSocket, socket, %Close{code: 1008}}, socket) ==
             {:error, :realtime_policy_rejected}

    assert Connection.receive_event({WebSocket, socket, %Close{code: 1006}}, socket) ==
             {:error, :realtime_disconnected}
  end

  test "reports a failed gateway handshake" do
    fixture = Gaoxy.Test.open()

    Gaoxy.Test.expect_once(fixture, "GET", "/v1/live/sessions", fn conn ->
      Plug.Conn.send_resp(conn, 502, "Bad Gateway")
    end)

    assert {:ok, socket} = open_gateway(fixture)
    assert_receive {WebSocket, ^socket, %HTTP.WebSocket.Event.Error{}} = error, 5_000
    assert Connection.receive_event(error, socket) == {:error, :realtime_gateway_unavailable}
  end

  test "reports the gateway's upstream failure after a successful Live upgrade" do
    fixture = Gaoxy.Test.open()

    Gaoxy.Test.expect_once(fixture, "GET", "/v1/live/sessions", fn conn ->
      Gaoxy.Test.WebSocket.upgrade(conn, echo: false)
    end)

    assert {:ok, live} = open_gateway(fixture)
    assert_receive {WebSocket, ^live, %HTTP.WebSocket.Event.Open{}}, 5_000

    assert_receive {:gaoxy_test_event, _, _, %{type: :websocket_established, session: peer}},
                   5_000

    Gaoxy.Test.WebSocket.close(peer, 1011, "Live upstream unavailable")
    assert_receive {WebSocket, ^live, %Close{}} = close, 5_000
    assert Connection.receive_event(close, live) == {:error, :realtime_gateway_unavailable}
    assert_receive {:gaoxy_test_event, _, _, %{type: :websocket_closed}}, 5_000
  end

  defp open_gateway(fixture) do
    url = String.replace_prefix(Gaoxy.Test.url(fixture, "/v1/live/sessions"), "http:", "ws:")
    Connection.open(%{websocket_url: url, headers: []})
  end
end
