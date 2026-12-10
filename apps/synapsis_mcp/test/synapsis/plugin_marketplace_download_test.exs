defmodule Synapsis.PluginMarketplace.DownloadTest do
  use ExUnit.Case, async: true

  alias Backplane.PluginProtocol.{Archive, Client}
  alias Synapsis.PluginMarketplace.Download

  test "resumes an interrupted archive at its byte offset and verifies the assembled package" do
    archive = packed_archive()
    digest = Archive.digest(archive)
    size = byte_size(archive)
    <<prefix::binary-size(32), suffix::binary>> = archive
    etag = ~s("release")

    url =
      registry([
        response("200 OK", prefix, [{"content-length", size}, {"etag", etag}]),
        response("206 Partial Content", suffix, [
          {"content-range", "bytes 32-#{size - 1}/#{size}"},
          {"etag", etag}
        ])
      ])

    client = Client.new(base_url: url, auth: "fixture-key", transport: &Download.request/1)

    assert {:ok, %{artifact: ^archive, artifact_digest: ^digest}} =
             Client.download(client, digest)

    path = "/plugin-protocol/v1/artifacts/" <> digest
    assert_received {:get, ^path, first}
    assert_received {:get, ^path, second}
    refute_received {:get, _, _}

    for headers <- [first, second] do
      assert headers["authorization"] == "Bearer fixture-key"
      assert headers["accept-encoding"] == "identity"
    end

    refute Map.has_key?(first, "range")
    assert second["range"] == "bytes=32-"
    assert second["if-range"] == etag
  end

  test "resumes a slow archive that advertises byte ranges and verifies the package" do
    archive = packed_archive()
    digest = Archive.digest(archive)
    size = byte_size(archive)
    <<prefix::binary-size(32), suffix::binary>> = archive

    url =
      registry([
        {:stall,
         response("200 OK", prefix, [{"content-length", size}, {"accept-ranges", "bytes"}])},
        response("206 Partial Content", suffix, [
          {"content-range", "bytes 32-#{size - 1}/#{size}"}
        ])
      ])

    client =
      Client.new(
        base_url: url,
        transport: &Download.request(&1, min_bytes_per_second: 1024, window_ms: 120)
      )

    assert {:ok, %{artifact: ^archive, artifact_digest: ^digest}} =
             Client.download(client, digest)

    path = "/plugin-protocol/v1/artifacts/" <> digest
    assert_received {:get, ^path, first}
    refute Map.has_key?(first, "range")
    assert_received {:get, ^path, %{"range" => "bytes=32-"}}
    refute_received {:get, _, _}
  end

  test "continues from bytes delivered by a slow 206 with no Accept-Ranges header" do
    url =
      registry([
        response("200 OK", "abc", [{"content-length", 8}]),
        {:stall,
         response("206 Partial Content", "de", [
           {"content-range", "bytes 3-7/8"},
           {"content-length", 5}
         ])},
        response("206 Partial Content", "fgh", [{"content-range", "bytes 5-7/8"}])
      ])

    assert {:ok, %{body: "abcdefgh"}} = request(url, min_bytes_per_second: 1024, window_ms: 120)
    assert_received {:get, _, _}
    assert_received {:get, _, %{"range" => "bytes=3-"}}
    assert_received {:get, _, %{"range" => "bytes=5-"}}
    refute_received {:get, _, _}
  end

  test "rejects a resumed representation declaring a total over 32 MiB" do
    total = 32 * 1024 * 1024 + 1

    url =
      registry([
        "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n3\r\nabc\r\n",
        response("206 Partial Content", "d", [{"content-range", "bytes 3-3/#{total}"}])
      ])

    assert {:error, :response_too_large} = request(url)
    assert_received {:get, _, _}
    assert_received {:get, _, %{"range" => "bytes=3-"}}
    refute_received {:get, _, _}
  end

  test "uses only the full replacement body when the server ignores Range" do
    url =
      registry([
        response("200 OK", "abc", [{"content-length", 8}]),
        response("200 OK", "abcdefgh")
      ])

    assert {:ok, %{status: 200, body: "abcdefgh"}} = request(url)
    assert_received {:get, _, _}
    assert_received {:get, _, %{"range" => "bytes=3-"}}
    refute_received {:get, _, _}
  end

  test "retries the same offset if the connection closes before the resume response head" do
    url =
      registry([
        response("200 OK", "abc", [{"content-length", 8}, {"etag", ~s("v1")}]),
        "",
        response("206 Partial Content", "defgh", [{"content-range", "bytes 3-7/8"}])
      ])

    assert {:ok, %{body: "abcdefgh"}} = request(url)
    assert_received {:get, _, _}

    for _attempt <- 1..2 do
      assert_received {:get, _, %{"range" => "bytes=3-", "if-range" => ~s("v1")}}
    end

    refute_received {:get, _, _}
  end

  test "refuses a Content-Range starting at another offset" do
    url =
      registry([
        response("200 OK", "abc", [{"content-length", 8}]),
        response("206 Partial Content", "cdefgh", [{"content-range", "bytes 2-7/8"}])
      ])

    assert {:error, :invalid_download_range} = request(url)
    assert_received {:get, _, _}
    assert_received {:get, _, %{"range" => "bytes=3-"}}
    refute_received {:get, _, _}
  end

  test "a range response that disconnects before its first byte preserves the prefix" do
    range = [{"content-range", "bytes 3-7/8"}, {"content-length", 5}]

    url =
      registry([
        response("200 OK", "abc", [{"content-length", 8}]),
        response("206 Partial Content", "", range),
        response("206 Partial Content", "defgh", range)
      ])

    assert {:ok, %{body: "abcdefgh"}} = request(url)
    assert_received {:get, _, _}
    assert_received {:get, _, %{"range" => "bytes=3-"}}
    assert_received {:get, _, %{"range" => "bytes=3-"}}
    refute_received {:get, _, _}
  end

  test "stops when the registry rejects the requested offset with 416" do
    url =
      registry([
        response("200 OK", "abc", [{"content-length", 8}]),
        response("416 Range Not Satisfiable", "", [{"content-range", "bytes */3"}])
      ])

    assert {:error, :invalid_download_range} = request(url)
    assert_received {:get, _, _}
    assert_received {:get, _, %{"range" => "bytes=3-"}}
    refute_received {:get, _, _}
  end

  test "continues at the end of a valid shorter 206 until the full artifact arrives" do
    url =
      registry([
        response("200 OK", "abc", [{"content-length", 8}]),
        response("206 Partial Content", "de", [{"content-range", "bytes 3-4/8"}]),
        response("206 Partial Content", "f", [{"content-range", "bytes 5-5/8"}]),
        response("206 Partial Content", "gh", [{"content-range", "bytes 6-7/8"}])
      ])

    assert {:ok, %{body: "abcdefgh"}} = request(url)
    assert_received {:get, _, _}
    assert_received {:get, _, %{"range" => "bytes=3-"}}
    assert_received {:get, _, %{"range" => "bytes=5-"}}
    assert_received {:get, _, %{"range" => "bytes=6-"}}
    refute_received {:get, _, _}
  end

  test "returns an HTTP 404 without retrying" do
    url = registry([response("404 Not Found", "missing")])
    client = Client.new(base_url: url, transport: &Download.request/1)

    assert {:error, {:http_status, 404}} = Client.download(client, Archive.digest("missing"))
    assert_received {:get, _, _}
    refute_received {:get, _, _}
  end

  test "stops after two retries even when every attempt adds bytes" do
    url =
      registry([
        response("200 OK", "abc", [{"content-length", 8}]),
        response("206 Partial Content", "d", [
          {"content-range", "bytes 3-7/8"},
          {"content-length", 5}
        ]),
        response("206 Partial Content", "e", [
          {"content-range", "bytes 4-7/8"},
          {"content-length", 4}
        ])
      ])

    assert {:error, :plugin_download_interrupted} = request(url)
    assert_received {:get, _, _}
    assert_received {:get, _, %{"range" => "bytes=3-"}}
    assert_received {:get, _, %{"range" => "bytes=4-"}}
    refute_received {:get, _, _}
  end

  test "resumed bytes must still match the digest in the artifact URL" do
    url =
      registry([
        response("200 OK", "abc", [{"content-length", 8}]),
        response("206 Partial Content", "defgX", [{"content-range", "bytes 3-7/8"}])
      ])

    client = Client.new(base_url: url, transport: &Download.request/1)
    assert {:error, :digest_mismatch} = Client.download(client, Archive.digest("abcdefgh"))
    assert_received {:get, _, _}
    assert_received {:get, _, %{"range" => "bytes=3-"}}
    refute_received {:get, _, _}
  end

  test "steady progress keeps a transfer alive across multiple speed windows" do
    server = Gaoxy.Test.open()
    chunk = :binary.copy("a", 2048)

    Gaoxy.Test.expect_once(server, "GET", "/artifact", fn conn ->
      conn = Plug.Conn.send_chunked(conn, 200)

      Enum.reduce(1..8, conn, fn _, conn ->
        Process.sleep(60)
        {:ok, conn} = Plug.Conn.chunk(conn, chunk)
        conn
      end)
    end)

    assert {:ok, %{body: body}} =
             Download.request(%{url: Gaoxy.Test.url(server, "/artifact"), headers: []},
               min_bytes_per_second: 1024,
               window_ms: 200
             )

    assert body == :binary.copy(chunk, 8)
  end

  test "one-byte drips below the speed threshold stop without a retry" do
    server = Gaoxy.Test.open()

    Gaoxy.Test.expect_once(server, "GET", "/artifact", fn conn ->
      conn = Plug.Conn.send_chunked(conn, 200)

      Enum.reduce_while(1..20, conn, fn _, conn ->
        Process.sleep(20)

        case Plug.Conn.chunk(conn, "x") do
          {:ok, conn} -> {:cont, conn}
          {:error, _} -> {:halt, conn}
        end
      end)
    end)

    assert {:error, :plugin_download_too_slow} =
             Download.request(%{url: Gaoxy.Test.url(server, "/artifact"), headers: []},
               min_bytes_per_second: 1024,
               window_ms: 120
             )
  end

  defp packed_archive do
    manifest = %{
      "$schema" => "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
      "name" => "resume-demo",
      "version" => "1.0.0"
    }

    {:ok, archive} = Archive.pack(%{"plugin.json" => JSON.encode!(manifest)})
    archive
  end

  defp request(url, opts \\ []) do
    path = "/plugin-protocol/v1/artifacts/" <> Archive.digest("abcdefgh")
    Download.request(%{url: url <> path, headers: []}, opts)
  end

  # A raw peer can close a response before its advertised Content-Length arrives.
  defp registry(responses) do
    owner = self()

    start_supervised!(
      {Task,
       fn ->
         {:ok, listener} =
           :gen_tcp.listen(0, [:binary, active: false, packet: :http_bin, ip: {127, 0, 0, 1}])

         {:ok, {_address, port}} = :inet.sockname(listener)
         send(owner, {:registry_port, port})

         responses
         |> Stream.concat(Stream.cycle([response("409 Conflict", "unexpected request")]))
         |> Enum.each(fn response ->
           {:ok, socket} = :gen_tcp.accept(listener)

           {:ok, {:http_request, :GET, {:abs_path, path}, _version}} =
             :gen_tcp.recv(socket, 0, 2_000)

           send(owner, {:get, path, read_headers(socket, %{})})
           :ok = :inet.setopts(socket, packet: :raw)
           send_response(socket, response)
           :gen_tcp.close(socket)
         end)
       end}
    )

    assert_receive {:registry_port, port}, 2_000
    "http://127.0.0.1:#{port}"
  end

  defp send_response(socket, {:stall, response}) do
    :ok = :gen_tcp.send(socket, response)
    {:error, :closed} = :gen_tcp.recv(socket, 0, 2_000)
  end

  defp send_response(socket, response), do: :gen_tcp.send(socket, response)

  defp read_headers(socket, headers) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, :http_eoh} ->
        headers

      {:ok, {:http_header, _index, key, _reserved, value}} ->
        read_headers(socket, Map.put(headers, String.downcase(to_string(key)), value))
    end
  end

  defp response(status, bytes, headers \\ []) do
    headers = Map.put_new(Map.new(headers), "content-length", byte_size(bytes))
    lines = for {key, value} <- headers, do: [key, ": ", to_string(value), "\r\n"]
    ["HTTP/1.1 ", status, "\r\nconnection: close\r\n", lines, "\r\n", bytes]
  end
end
