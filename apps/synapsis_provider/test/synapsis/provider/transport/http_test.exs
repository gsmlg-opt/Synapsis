defmodule Synapsis.Provider.Transport.HTTPTest do
  use ExUnit.Case

  alias Synapsis.Provider.Transport.HTTP, as: Transport

  defmodule ScriptedAdapter do
    @behaviour HTTP.Adapter

    @impl true
    def prepare(_request, script), do: {:ok, script}

    @impl true
    def execute(_request, script, _signal) do
      Agent.get_and_update(script, fn [result | rest] -> {result, rest} end)
    end
  end

  setup do
    server = Gaoxy.Test.open()
    %{server: server, url: String.trim_trailing(Gaoxy.Test.url(server), "/")}
  end

  test "collects chunked JSON through the bounded reader", %{server: server, url: url} do
    Gaoxy.Test.expect_once(server, "GET", "/models", fn conn ->
      conn =
        conn |> Plug.Conn.put_resp_content_type("application/json") |> Plug.Conn.send_chunked(200)

      {:ok, conn} = Plug.Conn.chunk(conn, ~s({"data":))
      {:ok, conn} = Plug.Conn.chunk(conn, ~s([{"id":"fixture"}]}))
      conn
    end)

    assert {:ok, %{status: 200, body: %{"data" => [%{"id" => "fixture"}]}}} =
             Transport.json(url <> "/models", timeout: 1_000)
  end

  test "bounds a declared-length response before retaining its body", %{server: server, url: url} do
    Gaoxy.Test.expect_once(server, "GET", "/large", fn conn ->
      Plug.Conn.send_resp(conn, 200, String.duplicate("x", 128))
    end)

    assert {:error, :response_too_large} =
             Transport.request(url <> "/large", timeout: 1_000, max_bytes: 16)
  end

  test "bounds decompressed response bytes", %{server: server, url: url} do
    Gaoxy.Test.expect_once(server, "GET", "/compressed", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-encoding", "gzip")
      |> Plug.Conn.send_resp(200, :zlib.gzip(String.duplicate("x", 1024)))
    end)

    assert {:error, :response_too_large} =
             Transport.request(url <> "/compressed", timeout: 1_000, max_bytes: 16)
  end

  test "does not follow a creation redirect or forward its authorization", %{
    server: server,
    url: url
  } do
    owner = self()

    Gaoxy.Test.expect_once(server, "POST", "/create", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", url <> "/redirected")
      |> Plug.Conn.send_resp(307, "")
    end)

    Gaoxy.Test.stub(server, "POST", "/redirected", fn conn ->
      send(owner, :redirect_followed)
      Plug.Conn.send_resp(conn, 200, "unexpected")
    end)

    assert {:ok, %{status: 307}} =
             Transport.request(url <> "/create",
               method: :post,
               headers: [{"authorization", "Bearer fixture"}],
               body: "{}",
               timeout: 1_000
             )

    refute_received :redirect_followed
  end

  test "does not retry a failed creation response", %{server: server, url: url} do
    Gaoxy.Test.expect_once(server, "POST", "/create", fn conn ->
      Plug.Conn.send_resp(conn, 503, "unavailable")
    end)

    assert {:ok, %{status: 503, body: "unavailable"}} =
             Transport.request(url <> "/create", method: :post, body: "{}", timeout: 1_000)
  end

  test "a confirmed pre-send close can recover without replaying a POST", %{url: url} do
    failed =
      {:error, %HTTP.RequestError{reason: :closed, phase: :connect, request_started: false}}

    response = %HTTP.Response{status: 200}
    assert ^response = scripted_post(url, [failed, response])
  end

  test "only retries a confirmed pre-send close once", %{url: url} do
    failed =
      {:error, %HTTP.RequestError{reason: :closed, phase: :connect, request_started: false}}

    assert ^failed = scripted_post(url, [failed, failed])
  end

  test "does not retry a close with unknown delivery before any response", %{url: url} do
    failed = {:error, %HTTP.RequestError{reason: :closed}}
    assert ^failed = scripted_post(url, [failed])
  end

  test "one deadline bounds drip-fed body chunks", %{server: server, url: url} do
    Gaoxy.Test.expect_once(server, "GET", "/slow", fn conn ->
      conn = Plug.Conn.send_chunked(conn, 200)

      Enum.reduce_while(1..20, conn, fn _, conn ->
        Process.sleep(15)

        case Plug.Conn.chunk(conn, "x") do
          {:ok, conn} -> {:cont, conn}
          {:error, _reason} -> {:halt, conn}
        end
      end)
    end)

    assert {:error, %HTTP.RequestError{reason: :timeout}} =
             Transport.request(url <> "/slow", timeout: 60)
  end

  test "cancelling the caller closes the peer before response headers" do
    port = peer_waiting_for_headers()
    before = MapSet.new(Task.Supervisor.children(:http_fetch_task_supervisor))

    {:ok, caller} =
      Task.Supervisor.start_child(Synapsis.Provider.TaskSupervisor, fn ->
        Transport.request("http://127.0.0.1:#{port}/cancel", timeout: 30_000)
      end)

    on_exit(fn ->
      if Process.alive?(caller), do: Process.exit(caller, :kill)
    end)

    assert_receive :request_waiting, 1_000

    requests =
      Task.Supervisor.children(:http_fetch_task_supervisor)
      |> Enum.reject(&MapSet.member?(before, &1))

    assert requests != []
    monitors = Enum.map(requests, &{&1, Process.monitor(&1)})
    Process.exit(caller, :kill)

    assert_receive {:peer_read, {:error, :closed}}, 2_000

    for {pid, ref} <- monitors do
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
    end
  end

  test "a download closes a peer that withholds the response head" do
    port = peer_waiting_for_headers()

    assert {:error, %HTTP.RequestError{reason: :timeout}} =
             Transport.with_download_response(
               "http://127.0.0.1:#{port}/download",
               [timeout: 300],
               fn _ -> flunk("unexpected response head") end
             )

    assert_received :request_waiting
    assert_receive {:peer_read, {:error, :closed}}, 1_000
  end

  test "a healthy download can outlast its header timeout", %{server: server, url: url} do
    Gaoxy.Test.expect_once(server, "GET", "/artifact", fn conn ->
      conn = Plug.Conn.send_chunked(conn, 200)

      Enum.reduce(1..8, conn, fn _, conn ->
        Process.sleep(65)
        {:ok, conn} = Plug.Conn.chunk(conn, String.duplicate("x", 100))
        conn
      end)
    end)

    assert {:ok, 800} = download_bytes(url <> "/artifact", 300, 250, 200)
  end

  test "a fast burst gives no credit to later windows of drip-fed bytes", %{
    server: server,
    url: url
  } do
    burst = String.duplicate("x", 16_384)

    Gaoxy.Test.expect_once(server, "GET", "/drip", fn conn ->
      {:ok, conn} = conn |> Plug.Conn.send_chunked(200) |> Plug.Conn.chunk(burst)

      Enum.reduce_while(1..80, conn, fn _, conn ->
        Process.sleep(15)

        case Plug.Conn.chunk(conn, "x") do
          {:ok, conn} -> {:cont, conn}
          {:error, _reason} -> {:halt, conn}
        end
      end)
    end)

    assert {:error, :download_too_slow, partial} = download_bytes(url <> "/drip", 500, 1_000, 150)
    assert partial > byte_size(burst)
    assert partial < byte_size(burst) + 80
  end

  test "a download retains the accepted prefix when its body connection closes" do
    {:ok, stream} = HTTP.Stream.start_link(0)

    writer =
      Task.async(fn ->
        :ok = HTTP.Stream.chunk(stream, "part")
        HTTP.Stream.error(stream, :closed)
      end)

    assert {:error, %HTTP.RequestError{reason: :closed}, "part"} =
             Transport.reduce_download_body(
               %HTTP.Response{body: stream},
               "",
               [min_bytes_per_second: 1, window_ms: 1_000],
               fn chunk, prefix -> {:cont, prefix <> chunk} end
             )

    Task.await(writer)
  end

  test "cancelling the caller releases transport tasks while waiting for body", ctx do
    assert_body_cancellation(ctx, &Transport.request(&1, timeout: 30_000))
  end

  test "cancelling a download releases transport tasks while waiting for body", ctx do
    assert_body_cancellation(ctx, &download_bytes(&1, 1_000, 1, 30_000))
  end

  defp assert_body_cancellation(%{server: server, url: url}, request) do
    owner = self()
    before = MapSet.new(Task.Supervisor.children(:http_fetch_task_supervisor))

    Gaoxy.Test.expect_once(server, "GET", "/cancel", fn conn ->
      conn = Plug.Conn.send_chunked(conn, 200)
      send(owner, {:request_waiting, self()})

      receive do
        :release -> conn
      after
        5_000 -> conn
      end
    end)

    {:ok, caller} =
      Task.Supervisor.start_child(Synapsis.Provider.TaskSupervisor, fn ->
        request.(url <> "/cancel")
      end)

    assert_receive {:request_waiting, handler}, 1_000
    on_exit(fn -> send(handler, :release) end)

    requests =
      Task.Supervisor.children(:http_fetch_task_supervisor)
      |> Enum.reject(&MapSet.member?(before, &1))

    assert requests != []
    monitors = Enum.map(requests, &{&1, Process.monitor(&1)})
    Process.exit(caller, :kill)

    for {pid, ref} <- monitors do
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
    end

    send(handler, :release)
  end

  defp scripted_post(url, results) do
    script = start_supervised!({Agent, fn -> results end})

    result =
      Transport.with_response(
        url,
        [
          method: :post,
          timeout: 1_000,
          adapter: {ScriptedAdapter, script},
          retry_before_send: true
        ],
        fn response, _deadline -> response end
      )

    assert Agent.get(script, & &1) == []
    result
  end

  defp download_bytes(url, head_timeout, speed, window) do
    Transport.with_download_response(url, [timeout: head_timeout], fn response ->
      Transport.reduce_download_body(
        response,
        0,
        [min_bytes_per_second: speed, window_ms: window],
        fn chunk, count -> {:cont, count + byte_size(chunk)} end
      )
    end)
  end

  defp peer_waiting_for_headers do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :http_bin, ip: {127, 0, 0, 1}])

    {:ok, {_address, port}} = :inet.sockname(listener)
    owner = self()

    acceptor =
      spawn(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        :ok = read_request_headers(socket)
        :ok = :inet.setopts(socket, packet: :raw)
        send(owner, :request_waiting)
        send(owner, {:peer_read, :gen_tcp.recv(socket, 0, 2_000)})
        :gen_tcp.close(socket)
      end)

    on_exit(fn ->
      :gen_tcp.close(listener)
      if Process.alive?(acceptor), do: Process.exit(acceptor, :kill)
    end)

    port
  end

  defp read_request_headers(socket) do
    case :gen_tcp.recv(socket, 0, 1_000) do
      {:ok, :http_eoh} -> :ok
      {:ok, _header} -> read_request_headers(socket)
      {:error, _reason} = error -> error
    end
  end
end
