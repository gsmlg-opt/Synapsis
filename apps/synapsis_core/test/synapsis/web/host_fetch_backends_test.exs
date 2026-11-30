defmodule Synapsis.Web.HostFetchBackendsTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Backplane.AgentRuntime.Codex.Web
  alias Backplane.AgentRuntime.Error
  alias Synapsis.{Credentials, Web.Fetch}

  @url "https://published.example/article?language=en"
  @final "https://published.example/final"

  setup do
    node = System.find_executable("node")
    assert is_binary(node)
    {:ok, node: node}
  end

  test "Lightpanda runs fetch with the input URL and returns the rendered document at its final URL",
       ctx do
    executable =
      fixture(ctx, """
      const args = process.argv.slice(2);
      if (args[0] !== 'fetch' || args[1] !== '--dump' || args[2] !== 'html' || !args.includes('--json') || args.at(-1) !== '#{@url}') process.exit(1);
      console.log(JSON.stringify({
        url: '#{@final}', http_status: 201, dump: 'html', error: null,
        content: '<html><body><article>Lightpanda rendered content</article></body></html>'
      }));
      """)

    assert {:ok, result} =
             fetch(ctx, %{"backend" => "lightpanda", "lightpanda_executable" => executable})

    assert result["url"] == @url
    assert result["final_url"] == @final
    assert result["status"] == 201
    assert result["text"] =~ "Lightpanda rendered content"
    assert result["external_content"]["wrapped"]
  end

  test "a missing Lightpanda executable is reported at invocation", ctx do
    config = %{
      "backend" => "lightpanda",
      "lightpanda_executable" => Path.join(ctx.tmp_dir, "missing")
    }

    assert {:error, %Error{class: :unsupported_capability, message: message}} = fetch(ctx, config)
    assert message =~ "Lightpanda"
  end

  test "closing the effect while Lightpanda runs terminates its child", ctx do
    marker = Path.expand("navigation", ctx.tmp_dir)

    executable =
      fixture(ctx, """
      const fs = require('node:fs');
      fs.writeFileSync(#{inspect(marker)}, 'running');
      setTimeout(() => fs.writeFileSync(#{inspect(marker)}, 'completed'), 600);
      """)

    deadline = System.monotonic_time(:millisecond) + 5_000

    {pid, monitor} =
      spawn_monitor(fn ->
        Synapsis.Web.Fetch.Lightpanda.document(
          @url,
          %{"lightpanda_executable" => executable},
          ctx.node,
          deadline
        )
      end)

    assert Enum.reduce_while(1..150, false, fn _, _ ->
             if File.exists?(marker) do
               {:halt, true}
             else
               Process.sleep(10)
               {:cont, false}
             end
           end)

    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    Process.sleep(700)
    assert File.read!(marker) == "running"
  end

  test "Firecrawl posts the v2 scrape contract with the stored credential and uses final page metadata",
       ctx do
    fixture = Gaoxy.Test.open()
    on_exit(fn -> Gaoxy.Test.close(fixture) end)
    name = "host-fetch-#{System.unique_integer([:positive])}"
    assert {:ok, credential} = Credentials.create(%{"name" => name, "key" => "fetch-fixture-key"})
    on_exit(fn -> Credentials.delete(credential) end)
    parent = self()

    Gaoxy.Test.expect_once(fixture, "POST", "/proxy/v2/scrape", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        parent,
        {:request, Formata.JSON.decode!(body), Plug.Conn.get_req_header(conn, "authorization")}
      )

      payload = %{
        "success" => true,
        "data" => %{
          "rawHtml" => "<html><body><article>Firecrawl rendered content</article></body></html>",
          "metadata" => %{"sourceURL" => @url, "url" => @final, "statusCode" => 200}
        }
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, Formata.JSON.encode!(payload))
    end)

    config = %{
      "backend" => "firecrawl",
      "credential_id" => credential.id,
      "base_url" => Gaoxy.Test.url(fixture, "/proxy/v2")
    }

    assert {:ok, result} = fetch(ctx, config)

    assert_receive {:request, %{"formats" => ["rawHtml"], "url" => @url, "timeout" => timeout},
                    ["Bearer fetch-fixture-key"]}

    assert timeout in 5_001..30_000
    assert result["text"] =~ "Firecrawl rendered content"
    assert result["final_url"] == @final
    assert result["external_content"]["wrapped"]
    refute inspect(result) =~ "fetch-fixture-key"
  end

  test "the hosted Firecrawl service requires a configured credential before HTTP", ctx do
    assert {:error, %Error{class: :unsupported_capability, message: message}} =
             fetch(ctx, %{"backend" => "firecrawl"})

    assert message =~ "Firecrawl credential"
  end

  defp fetch(ctx, config) do
    Web.fetch_readable(Fetch, %{"url" => @url},
      allowed_hosts: :all,
      timeout: Fetch.timeout_ms(config),
      node_executable: ctx.node,
      fetch_config: config
    )
  end

  defp fixture(ctx, script) do
    path = Path.expand("lightpanda-fixture.cjs", ctx.tmp_dir)
    File.write!(path, "#!" <> ctx.node <> "\n" <> script)
    File.chmod!(path, 0o700)
    path
  end
end
