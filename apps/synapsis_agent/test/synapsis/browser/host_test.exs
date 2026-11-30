defmodule Synapsis.Browser.HostTest do
  use ExUnit.Case, async: false

  alias Synapsis.Agent.Tools.Browser
  alias Synapsis.Browser.{Actions, Host}
  @moduletag :tmp_dir

  test "CDP is contacted only on use; offline status and actionable startup error do not need an Agent" do
    cfg = %{"port" => unused_port(), "idle_timeout_seconds" => 0}
    host = start_supervised!({Host, name: nil, settings: fn -> cfg end})
    assert {:ok, %{"running" => false, "owned" => false}} = run(host, cfg, "status")
    assert {:error, %{class: :unsupported_capability, message: message}} = run(host, cfg, "start")
    assert message =~ "startup command"
    assert {:ok, %{"closed" => false}} = run(host, cfg, "stop")
  end

  test "a malformed startup command returns an actionable error and leaves the host available" do
    cfg = %{
      "port" => unused_port(),
      "idle_timeout_seconds" => 0,
      "startup_command" => ~s("broken)
    }

    host = start_supervised!({Host, name: nil, settings: fn -> cfg end})
    assert {:error, %{class: :execution_failure}} = run(host, cfg, "start")
    assert {:ok, %{"running" => false}} = run(host, cfg, "status")
  end

  @tag :functional
  test "startup waits for CDP discovery when the listening port initially returns a 503", %{
    tmp_dir: dir
  } do
    port = unused_port()
    probe = Path.join(dir, "discovery.py")
    marker = Path.join(dir, "attempts")

    File.write!(probe, """
    from http.server import BaseHTTPRequestHandler, HTTPServer
    from pathlib import Path
    import sys

    marker = Path(sys.argv[2])
    class Discovery(BaseHTTPRequestHandler):
        def do_GET(self):
            assert self.path == '/json/list'
            ready = marker.exists()
            with marker.open('a') as attempts:
                attempts.write('ready\\n' if ready else 'starting\\n')
            self.send_response(200 if ready else 503)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(b'[]')
    HTTPServer(('127.0.0.1', int(sys.argv[1])), Discovery).serve_forever()
    """)

    cfg = %{
      "port" => port,
      "startup_command" => ~s(python3 "#{probe}" #{port} "#{marker}"),
      "idle_timeout_seconds" => 0
    }

    host = start_supervised!({Host, name: nil, settings: fn -> cfg end})
    assert {:ok, %{"owned" => true, "running" => true}} = run(host, cfg, "start")
    assert File.read!(marker) =~ "starting\nready\n"
    assert {:ok, %{"closed" => true}} = run(host, cfg, "stop")
    refute listening?(port)
  end

  test "uses the external CDP endpoint for pages and leaves it online on stop" do
    fixture = Gaoxy.Test.open()

    Gaoxy.Test.stub(fixture, "GET", "/json/list", fn conn ->
      list = [
        %{
          "type" => "page",
          "id" => "fixture",
          "url" => "http://example.test/",
          "title" => "Fixture browser"
        }
      ]

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Formata.JSON.encode!(list))
    end)

    port = URI.parse(Gaoxy.Test.url(fixture)).port
    cfg = %{"port" => port, "startup_command" => "/does/not/exist", "idle_timeout_seconds" => 1}
    host = start_supervised!({Host, name: nil, settings: fn -> cfg end})
    assert {:ok, command} = Actions.prepare("tabs", %{})
    assert {:ok, [%{"text" => text}]} = run(host, cfg, command)
    assert text =~ "Fixture browser"
    assert {:ok, %{"owned" => false, "running" => true}} = run(host, cfg, "status")
    assert {:ok, %{"closed" => false}} = run(host, cfg, "stop")
    assert {:ok, %{"owned" => false, "running" => true}} = run(host, cfg, "status")
  end

  test "validates Chrome DevTools operation fields before starting a browser" do
    assert {:ok, {"take_snapshot", %{"pageId" => 1}}} =
             Actions.prepare("snapshot", %{"pageId" => 1})

    assert {:ok, {"new_page", %{"url" => "about:blank"}}} =
             Actions.prepare("open", %{"targetUrl" => "about:blank"})

    assert {:ok, {"click", %{"pageId" => 1, "uid" => "1_2"}}} =
             Actions.prepare("act", %{
               "pageId" => 1,
               "request" => %{"kind" => "click", "ref" => "1_2"}
             })

    assert {:error, _} = Actions.prepare("start", %{"startup_command" => "untrusted"})

    assert {:error, _} =
             Actions.prepare("screenshot", %{"pageId" => 1, "filePath" => "/tmp/from-model"})

    assert {:error, _} = Actions.prepare("snapshot", %{"pageId" => 1, "profile" => "other"})

    assert {:error, _} =
             Actions.prepare("act", %{
               "pageId" => 1,
               "request" => %{"kind" => "evaluate", "sourcePath" => "/tmp/from-model"}
             })
  end

  @tag :functional
  test "a real Worker calls the host CDP endpoint and returns its page list to the provider", %{
    tmp_dir: root
  } do
    alias Synapsis.Agent.TestSupport.SessionHarness
    alias Synapsis.Config.Store
    alias Synapsis.Session.Worker

    harness =
      SessionHarness.setup_session!(
        tmp_dir: root,
        scenario: :multi_turn_tool_result,
        tool_name: "synapsis::browser",
        tool_args: %{"action" => "tabs"},
        tool_call_id: "cdp-list"
      )

    original = Store.get(:built_in_tools, "default")

    on_exit(fn ->
      SessionHarness.cleanup!(harness)

      case original do
        {:ok, record} -> Store.put(:built_in_tools, record)
        _ -> Store.delete(:built_in_tools, "default")
      end
    end)

    fixture = Gaoxy.Test.open()

    Gaoxy.Test.stub(fixture, "GET", "/json/list", fn conn ->
      data = [
        %{
          "type" => "page",
          "id" => "proof",
          "url" => "https://example.test",
          "title" => "Returned by host CDP"
        }
      ]

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Formata.JSON.encode!(data))
    end)

    assert {:ok, _} =
             Synapsis.BuiltInTools.save(
               %{"browser" => %{"port" => URI.parse(Gaoxy.Test.url(fixture)).port}},
               Synapsis.BuiltInTools.get()
             )

    refute Map.has_key?(harness.agent_config.config, "browser")
    SessionHarness.subscribe!(harness.session.id)
    SessionHarness.ensure_running!(harness.session.id)
    assert :ok = Worker.send_message(harness.session.id, "List the host browser pages.")
    assert_receive {:run_event, %{type: "session.completed"}}, 20_000
    requests = Agent.get(harness.counter, & &1.provider_requests)

    assert Enum.any?(List.last(requests)["input"], fn item ->
             item["type"] == "function_call_output" and item["call_id"] == "cdp-list" and
               Formata.JSON.encode!(item["output"]) =~ "Returned by host CDP"
           end)
  end

  @tag :functional
  test "two sessions share one on-demand Chromium; explicit stop, restart and idle expiry close its process group",
       %{tmp_dir: dir} do
    port = unused_port()

    chrome =
      System.get_env("SYNAPSIS_TEST_CHROMIUM") || System.find_executable("chromium") ||
        flunk("Chromium is required")

    marker = Path.join(dir, "launches")
    wrapper = Path.join(dir, "launch-browser")

    File.write!(wrapper, """
    #!#{System.find_executable("sh")}
    echo launched >> "$1"
    shift
    exec "$@"
    """)

    File.chmod!(wrapper, 0o700)

    cfg = %{
      "port" => port,
      "idle_timeout_seconds" => 2,
      "startup_command" =>
        ~s("#{wrapper}" "#{marker}" "#{chrome}" --headless --disable-dev-shm-usage --disable-gpu --no-first-run --remote-debugging-port=#{port} "--user-data-dir=#{dir}/chrome" about:blank)
    }

    host = start_supervised!({Host, name: nil, settings: fn -> cfg end})
    test_process = self()

    tasks =
      for _index <- 1..2 do
        Task.async(fn ->
          send(test_process, {:ready, self()})

          receive do
            :go -> run(host, cfg, "start")
          end
        end)
      end

    for task <- tasks, do: assert_receive({:ready, pid} when pid == task.pid)
    for task <- tasks, do: send(task.pid, :go)

    for task <- tasks do
      assert {:ok, %{"owned" => true, "running" => true}} = Task.await(task, 20_000)
    end

    assert File.read!(marker) == "launched\n"

    site = Gaoxy.Test.open()
    Gaoxy.Test.stub(site, "GET", "/favicon.ico", &Plug.Conn.send_resp(&1, 204, ""))

    Gaoxy.Test.stub(site, "GET", "/fixture", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(200, ~s|<button onclick="this.textContent='Applied'">Apply</button>|)
    end)

    {:ok, open} = Actions.prepare("open", %{"url" => Gaoxy.Test.url(site, "/fixture")})
    assert {:ok, [%{"text" => list}]} = run(host, cfg, open)
    assert [_, id] = Regex.run(~r/^(\d+): .*\/fixture/m, list)
    page = String.to_integer(id)
    assert {:ok, snapshot} = Actions.prepare("snapshot", %{"pageId" => page})
    assert {:ok, [%{"text" => tree}]} = run(host, cfg, snapshot)
    assert [_, uid] = Regex.run(~r/uid=([\d_]+) button "Apply"/, tree)

    {:ok, click} =
      Actions.prepare("act", %{"pageId" => page, "request" => %{"kind" => "click", "uid" => uid}})

    assert {:ok, _} = run(host, cfg, click)
    {:ok, text} = Actions.prepare("text", %{"pageId" => page})
    assert {:ok, [%{"text" => body}]} = run(host, cfg, text)
    assert body =~ "Applied"
    {:ok, screenshot} = Actions.prepare("screenshot", %{"pageId" => page, "format" => "png"})
    assert {:ok, blocks} = run(host, cfg, screenshot)
    assert %{"data" => png} = Enum.find(blocks, &(&1["mimeType"] == "image/png"))
    assert {:ok, <<137, "PNG", _rest::binary>>} = Base.decode64(png)
    browser_session = :sys.get_state(host).sessions[self()].pid
    assert [_ | _] = observers = Map.values(:sys.get_state(browser_session).observers)
    refs = Enum.map([browser_session | observers], &Process.monitor/1)
    assert {:ok, %{"closed" => true}} = run(host, cfg, "stop")
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 2_000)
    assert {:ok, %{"running" => false}} = run(host, cfg, "status")
    assert {:ok, %{"owned" => true}} = run(host, cfg, "start")
    assert File.read!(marker) == "launched\nlaunched\n"
    assert eventually(fn -> not listening?(port) end)
  end

  defp run(host, config, command),
    do: Host.run({self(), make_ref()}, command, 15_000, Browser.config_fingerprint(config), host)

  defp unused_port do
    {:ok, s} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(s)
    :ok = :gen_tcp.close(s)
    port
  end

  defp listening?(port) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [active: false], 100) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      _ ->
        false
    end
  end

  defp eventually(check, attempts \\ 50)
  defp eventually(_check, 0), do: false

  defp eventually(check, attempts) do
    if check.() do
      true
    else
      Process.sleep(100)
      eventually(check, attempts - 1)
    end
  end
end
