defmodule Synapsis.Provider.AdapterTest do
  use ExUnit.Case

  alias Synapsis.Provider.Adapter
  alias Synapsis.Provider.TestSupport.ResponsesFixture

  defmodule Request do
    defstruct [:model, messages: []]
  end

  setup do
    bypass = Gaoxy.Test.open()
    %{bypass: bypass, port: URI.parse(Gaoxy.Test.url(bypass)).port}
  end

  for linked? <- [false, true] do
    test "stream link=#{linked?} preserves the requested owner lifetime policy", %{
      bypass: bypass,
      port: port
    } do
      owner = self()

      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        Process.flag(:trap_exit, true)
        conn = Plug.Conn.send_chunked(conn, 200)
        send(owner, {:http_started, self()})

        receive do
          :release -> conn
        after
          3_000 -> conn
        end
      end)

      config = %{type: "openai", base_url: "http://localhost:#{port}", api_key: "fixture"}
      request = Adapter.format_request([], [], %{model: "gpt-test", provider_type: "openai"})

      {:ok, caller} =
        Task.Supervisor.start_child(Synapsis.Provider.TaskSupervisor, fn ->
          result =
            if unquote(linked?),
              do: Adapter.stream(request, config, link: true),
              else: Adapter.stream(request, config)

          send(owner, {:stream_started, result})

          receive do
            :stop -> :ok
          after
            3_000 -> :ok
          end
        end)

      assert_receive {:stream_started, {:ok, handle}}, 1_000
      assert_receive {:http_started, handler}, 1_000
      monitor = Process.monitor(handle.pid)
      Process.exit(caller, :kill)

      if unquote(linked?) do
        assert_receive {:DOWN, ^monitor, :process, _, _}, 1_000
      else
        refute_receive {:DOWN, ^monitor, :process, _, _}, 50
        assert Process.alive?(handle.pid)
        Adapter.cancel(handle)
        assert_receive {:DOWN, ^monitor, :process, _, _}, 1_000
      end

      send(handler, :release)
    end
  end

  # ---------------------------------------------------------------------------
  # stream/2 — Anthropic
  # ---------------------------------------------------------------------------

  describe "stream/2 Anthropic" do
    test "empty successful response reports an incomplete stream", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/messages", fn conn ->
        Plug.Conn.send_resp(conn, 200, "")
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "anthropic"}

      request =
        Adapter.format_request([], [], %{model: "claude-test", provider_type: "anthropic"})

      assert {:ok, _ref} = Adapter.stream(request, config)
      assert_receive {:provider_error, %Backplane.AiProtocol.Error{}}, 1_000
      refute_receive :provider_done, 100
    end

    test "receives streaming chunks", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/messages", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, """
        data: {"type":"message_start","message":{"id":"msg_01"}}

        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}

        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":" world"}}

        data: {"type":"message_stop"}

        """)
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "anthropic"}

      request =
        Adapter.format_request([], [], %{
          model: "claude-sonnet-4-20250514",
          system_prompt: "test",
          provider_type: "anthropic"
        })

      assert {:ok, ref} = Adapter.stream(request, config)

      chunks = collect_chunks(ref)
      text_deltas = for {:text_delta, text} <- chunks, do: text
      assert "Hello" in text_deltas
      assert " world" in text_deltas
    end

    test "handles error response", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/messages", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          401,
          Formata.JSON.encode!(%{"error" => %{"type" => "authentication_error"}})
        )
      end)

      config = %{api_key: "bad-key", base_url: "http://localhost:#{port}", type: "anthropic"}

      request =
        Adapter.format_request([], [], %{
          model: "claude-sonnet-4-20250514",
          provider_type: "anthropic"
        })

      assert {:ok, _ref} = Adapter.stream(request, config)

      # Should receive provider_error for non-200 responses
      assert_receive({:provider_error, %Backplane.AiProtocol.Error{http_status: 401}}, 5000)
    end
  end

  # ---------------------------------------------------------------------------
  # stream/2 — OpenAI
  # ---------------------------------------------------------------------------

  describe "stream/2 OpenAI" do
    test "completes a Responses stream with gateway reasoning and metadata", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        reasoning = %{
          "type" => "reasoning",
          "content" => [%{"type" => "reasoning_text", "text" => "consider"}]
        }

        usage = %{
          "input_tokens" => 1,
          "output_tokens" => 3,
          "total_tokens" => 4,
          "output_tokens_details" => %{"reasoning_tokens" => 2}
        }

        ResponsesFixture.send_sse(conn, [
          %{
            "type" => "response.reasoning_text.delta",
            "output_index" => 0,
            "delta" => "consider"
          },
          %{"type" => "response.reasoning_text.done", "text" => "consider"},
          ResponsesFixture.text_delta("answer"),
          %{"type" => "response.metadata"},
          ResponsesFixture.completed([reasoning, ResponsesFixture.message("answer")], %{
            "usage" => usage
          })
        ])
      end)

      config = %{type: "openai_responses", base_url: "http://localhost:#{port}"}

      assert {:ok, _stream} =
               Adapter.stream(%{"model" => "MiniMax-M3.1-Flash", "input" => []}, config)

      assert_receive {:provider_chunk, {:reasoning_delta, "consider"}}, 1_000
      assert_receive {:provider_chunk, {:text_delta, "answer"}}

      assert_receive {:provider_chunk,
                      {:usage, %{input_tokens: 1, output_tokens: 3, reasoning_tokens: 2}}}

      assert_receive :provider_done
      refute_received {:provider_error, _}
    end

    for event <- [
          %{"type" => "response.future"},
          %{"type" => "response.reasoning_text.delta", "delta" => 1}
        ] do
      @invalid_event event
      test "rejects invalid Responses event #{event["type"]}", %{bypass: bypass, port: port} do
        Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
          ResponsesFixture.send_sse(conn, [@invalid_event, ResponsesFixture.completed()])
        end)

        config = %{type: "openai_responses", base_url: "http://localhost:#{port}"}
        assert {:ok, %{ref: ref}} = Adapter.stream(%{"model" => "fixture", "input" => []}, config)

        assert_receive {:provider_error, %Backplane.AiProtocol.Error{kind: :invalid_request}},
                       1_000

        assert_receive {:DOWN, ^ref, :process, _pid, :normal}
        refute_received :provider_done
      end
    end

    test "MCP calls use the configured MCP name on the wire and restore the bound source", %{
      bypass: bypass,
      port: port
    } do
      {:ok, provider} = Synapsis.Providers.create(%{name: "work-provider", type: "openai"})
      on_exit(fn -> Synapsis.Providers.delete(provider.id) end)

      {:ok, source} =
        Synapsis.MCPConfigs.create(%{
          name: "backplane",
          provider_id: provider.id,
          command: "false"
        })

      on_exit(fn -> Synapsis.MCPConfigs.delete(source) end)

      name = "mcp::#{source.id}::agent-note::get_note"
      wire = "mcp__backplane__agent-note__get_note"
      tool = %{name: name, description: "Get note", parameters: %{"type" => "object"}}

      messages = [
        %{
          role: "assistant",
          parts: [%Synapsis.Part.ToolUse{tool: name, tool_use_id: "call_old"}]
        },
        %{
          role: "tool",
          parts: [%Synapsis.Part.ToolResult{tool_use_id: "call_old", content: "ok"}]
        }
      ]

      assert {:ok, request} =
               Adapter.format_request(messages, [tool], %{
                 model: "fixture",
                 provider_type: "openai"
               })

      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        refute body =~ source.id
        decoded = Formata.JSON.decode!(body)
        assert [%{"name" => ^wire}] = decoded["tools"]

        assert Enum.any?(
                 decoded["input"],
                 &match?(%{"type" => "function_call", "name" => ^wire}, &1)
               )

        ResponsesFixture.send_sse(conn, [
          ResponsesFixture.function_call(wire, "call_1", %{}),
          ResponsesFixture.completed()
        ])
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "openai"}
      assert {:ok, ref} = Adapter.stream(request, config)
      assert {:tool_call_delta, 0, "call_1", name, "{}"} in collect_chunks(ref)

      assert {[%{name: ^wire}], %{^wire => ^name}} =
               Synapsis.Provider.Realtime.Protocol.tools([tool])

      flow = "mcp::#{source.name}::agent-note::get_note"

      assert Synapsis.Provider.ToolName.wire_names([flow, name]) == %{
               flow => wire,
               name => wire
             }

      literal = %{tool | name: wire}
      long = %{tool | name: name <> String.duplicate("_extra", 12)}
      {declarations, names} = Synapsis.Provider.Realtime.Protocol.tools([tool, literal, long])
      assert Enum.sort(Map.values(names)) == Enum.sort([name, wire, long.name])
      assert names[wire] == wire
      assert Enum.all?(declarations, &Synapsis.Provider.ToolName.openai_safe?(&1.name))
      assert List.last(declarations).name =~ "mcp__backplane__agent-note__"
    end

    test "strips request-local alias metadata and restores long tool names", %{
      bypass: bypass,
      port: port
    } do
      name = "mcp:agent-note:" <> String.duplicate("nested-namespace:", 8) <> "list_notes"
      tool = %{name: name, description: "List notes", parameters: %{"type" => "object"}}

      assert {:ok, request} =
               Adapter.format_request([], [tool], %{model: "gpt-4o", provider_type: "openai"})

      alias_name = get_in(request, ["tools", Access.at(0), "name"])

      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Formata.JSON.decode!(body)
        refute Map.has_key?(decoded, "__synapsis_tool_name_aliases__")
        assert get_in(decoded, ["tools", Access.at(0), "name"]) == alias_name

        ResponsesFixture.send_sse(conn, [
          ResponsesFixture.function_call(alias_name, "call_1", %{}),
          ResponsesFixture.completed()
        ])
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "openai"}
      assert {:ok, ref} = Adapter.stream(request, config)

      assert {:tool_call_delta, 0, "call_1", name, "{}"} in collect_chunks(ref)
    end

    test "rejects a source-disabled persisted model before starting an HTTP stream", %{
      bypass: bypass,
      port: port
    } do
      Synapsis.DataCase.clear_config_store(:provider)
      on_exit(fn -> Synapsis.DataCase.clear_config_store(:provider) end)
      caller = self()

      Gaoxy.Test.stub(bypass, "POST", "/v1/responses", fn conn ->
        send(caller, :http_called)

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(
          200,
          "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]}}\n\n"
        )
      end)

      config = managed_provider_config(port, "managed-stream-provider")
      request = %Request{model: "disabled-model"}

      assert {:error, :model_unavailable} = Adapter.stream(request, config)
      refute_receive :http_called, 100
    end

    test "persisted config cannot erase provider identity before an HTTP stream", %{
      bypass: bypass,
      port: port
    } do
      Synapsis.DataCase.clear_config_store(:provider)
      on_exit(fn -> Synapsis.DataCase.clear_config_store(:provider) end)
      caller = self()

      Gaoxy.Test.stub(bypass, "POST", "/v1/responses", fn conn ->
        send(caller, :http_called)

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(
          200,
          "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]}}\n\n"
        )
      end)

      config = managed_provider_config(port, "managed-stream-nil-id", nil)
      request = %Request{model: "disabled-model"}

      assert {:error, :model_unavailable} = Adapter.stream(request, config)
      refute_receive :http_called, 100
    end

    test "rejects a locally unchecked source-available model before an HTTP stream", %{
      bypass: bypass,
      port: port
    } do
      Synapsis.DataCase.clear_config_store(:provider)
      on_exit(fn -> Synapsis.DataCase.clear_config_store(:provider) end)
      caller = self()
      provider_name = "managed-stream-unchecked-model"

      Gaoxy.Test.stub(bypass, "POST", "/v1/responses", fn conn ->
        send(caller, :http_called)

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(
          200,
          "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]}}\n\n"
        )
      end)

      _config = managed_provider_config(port, provider_name)
      assert {:ok, provider} = Synapsis.Providers.get_by_name(provider_name)

      config =
        provider.config
        |> Map.put("enabled_models", ["enabled-model"])
        |> Map.put("backplane_models", [
          %{
            "external_id" => "disabled-model",
            "source_available" => true,
            "backplane_available" => true
          },
          %{
            "external_id" => "enabled-model",
            "source_available" => true,
            "backplane_available" => true
          }
        ])

      assert {:ok, _updated} = Synapsis.Providers.update(provider.id, %{config: config})
      assert {:ok, runtime_config} = Synapsis.Providers.runtime_config(provider_name)

      assert {:error, :model_unavailable} =
               Adapter.stream(%Request{model: "disabled-model"}, runtime_config)

      refute_receive :http_called, 100
    end

    test "existing OpenAI configs send Responses requests to a custom base URL", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        headers = Map.new(conn.req_headers)
        assert headers["authorization"] == "Bearer string-key"
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert %{"input" => [], "stream" => true} = Formata.JSON.decode!(body)

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(
          200,
          "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]}}\n\n"
        )
      end)

      config = %{
        "api_key" => "string-key",
        "base_url" => "http://localhost:#{port}",
        "type" => "openai"
      }

      request = Adapter.format_request([], [], %{model: "gpt-4o", provider_type: "openai"})

      assert {:ok, ref} = Adapter.stream(request, config)
      assert collect_chunks(ref) == []
    end

    test "empty api_key omits Authorization header while streaming", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        headers = Map.new(conn.req_headers)
        refute Map.has_key?(headers, "authorization")

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, """
        data: {"type":"response.output_text.delta","delta":"Hi"}

        data: {"type":"response.completed","response":{"status":"completed","output":[]}}

        """)
      end)

      config = %{api_key: "", base_url: "http://localhost:#{port}", type: "openai"}
      request = Adapter.format_request([], [], %{model: "gpt-4o", provider_type: "openai"})

      assert {:ok, ref} = Adapter.stream(request, config)
      assert collect_chunks(ref) == [{:text_delta, "Hi"}]
    end

    test "receives streaming chunks", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        headers = Map.new(conn.req_headers)
        assert headers["authorization"] == "Bearer test-key"

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, """


        data: {"type":"response.output_text.delta","delta":"Hello"}

        data: {"type":"response.output_text.delta","delta":" there"}

        data: {"type":"response.completed","response":{"status":"completed","output":[]}}

        """)
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "openai"}

      request =
        Adapter.format_request([], [], %{
          model: "gpt-4o",
          provider_type: "openai"
        })

      assert {:ok, ref} = Adapter.stream(request, config)

      chunks = collect_chunks(ref)
      text_deltas = for {:text_delta, text} <- chunks, do: text
      assert "Hello" in text_deltas
      assert " there" in text_deltas
    end

    test "Azure OpenAI uses the versioned Responses URL and api-key header", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(
        bypass,
        "POST",
        "/openai/v1/responses",
        fn conn ->
          headers = Map.new(conn.req_headers)
          assert headers["api-key"] == "azure-key"
          refute Map.has_key?(headers, "authorization")

          {:ok, body, conn} = Plug.Conn.read_body(conn)
          parsed = Formata.JSON.decode!(body)
          assert parsed["model"] == "gpt-4o"

          conn
          |> Plug.Conn.put_resp_content_type("text/event-stream")
          |> Plug.Conn.send_resp(200, """
          data: {"type":"response.output_text.delta","delta":"Azure response"}

          data: {"type":"response.completed","response":{"status":"completed","output":[]}}

          """)
        end
      )

      config = %{
        api_key: "azure-key",
        base_url: "http://localhost:#{port}",
        type: "openai",
        azure: true
      }

      request = Adapter.format_request([], [], %{model: "gpt-4o", provider_type: "openai"})
      assert {:ok, ref} = Adapter.stream(request, config)
      chunks = collect_chunks(ref)
      text_deltas = for {:text_delta, text} <- chunks, do: text
      assert "Azure response" in text_deltas
    end

    test "works without api_key for local models", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, """
        data: {"type":"response.output_text.delta","delta":"Hi"}

        data: {"type":"response.completed","response":{"status":"completed","output":[]}}

        """)
      end)

      config = %{base_url: "http://localhost:#{port}", type: "local"}

      request =
        Adapter.format_request([], [], %{
          model: "llama3",
          provider_type: "openai"
        })

      assert {:ok, ref} = Adapter.stream(request, config)
      chunks = collect_chunks(ref)
      text_deltas = for {:text_delta, text} <- chunks, do: text
      assert "Hi" in text_deltas
    end

    test "does not append duplicate v1 when base_url already ends in v1", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(bypass, "POST", "/api/v1/responses", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, """
        data: {"type":"response.output_text.delta","delta":"OK"}

        data: {"type":"response.completed","response":{"status":"completed","output":[]}}

        """)
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}/api/v1", type: "openai"}
      request = Adapter.format_request([], [], %{model: "gpt-4o", provider_type: "openai"})

      assert {:ok, ref} = Adapter.stream(request, config)

      chunks = collect_chunks(ref)
      text_deltas = for {:text_delta, text} <- chunks, do: text
      assert "OK" in text_deltas
    end

    test "stream guard aborts a forbidden pattern split across text deltas", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, """
        data: {"type":"response.output_text.delta","delta":"prefix se"}

        data: {"type":"response.output_text.delta","delta":"cret suffix"}

        data: {"type":"response.completed","response":{"status":"completed","output":[]}}

        """)
      end)

      config = %{
        api_key: "test-key",
        base_url: "http://localhost:#{port}",
        type: "openai",
        stream_guard_rules: ["secret"]
      }

      request = Adapter.format_request([], [], %{model: "gpt-4o", provider_type: "openai"})

      assert {:ok, _ref} = Adapter.stream(request, config)

      assert_receive {:provider_chunk, {:text_delta, "pref"}}, 5000
      # The matched rule is redacted: rules may guard secrets and the
      # error reason is logged downstream.
      assert_receive {:provider_error, {:stream_violation, "[redacted 6-byte pattern]"}}, 5000
      refute_receive :provider_done, 100
    end
  end

  # ---------------------------------------------------------------------------
  # stream/2 — Google
  # ---------------------------------------------------------------------------

  describe "stream/2 Google" do
    test "unsupported image output fails once and does not emit later text or done", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(
        bypass,
        "POST",
        "/v1beta/models/gemini-test:streamGenerateContent",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("text/event-stream")
          |> Plug.Conn.send_resp(200, """
          data: {"candidates":[{"content":{"parts":[{"inlineData":{"mimeType":"image/png","data":"AA=="}},{"text":"must-not-arrive"}],"role":"model"},"finishReason":"STOP"}]}

          """)
        end
      )

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "google"}
      request = Adapter.format_request([], [], %{model: "gemini-test", provider_type: "google"})

      assert {:ok, _ref} = Adapter.stream(request, config)
      assert_receive {:provider_error, %Backplane.AiProtocol.Error{kind: :incompatible}}, 1_000
      refute_receive {:provider_chunk, {:text_delta, "must-not-arrive"}}, 100
      refute_receive :provider_done, 100
      refute_receive {:provider_error, _}, 100
    end

    test "receives streaming chunks", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(
        bypass,
        "POST",
        "/v1beta/models/gemini-2.0-flash:streamGenerateContent",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("text/event-stream")
          |> Plug.Conn.send_resp(200, """
          data: {"candidates":[{"content":{"parts":[{"text":"Hello"}],"role":"model"}}]}

          data: {"candidates":[{"content":{"parts":[{"text":" world"}],"role":"model"}}]}

          data: {"candidates":[{"finishReason":"STOP"}]}

          """)
        end
      )

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "google"}

      request =
        Adapter.format_request([], [], %{
          model: "gemini-2.0-flash",
          provider_type: "google"
        })

      assert {:ok, ref} = Adapter.stream(request, config)

      chunks = collect_chunks(ref)
      text_deltas = for {:text_delta, text} <- chunks, do: text
      assert "Hello" in text_deltas
      assert " world" in text_deltas
    end

    test "sends API key in header, not URL query string", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(
        bypass,
        "POST",
        "/v1beta/models/gemini-2.0-flash:streamGenerateContent",
        fn conn ->
          headers = Map.new(conn.req_headers)
          assert headers["x-goog-api-key"] == "secret-key"
          refute conn.query_string =~ "key="

          conn
          |> Plug.Conn.put_resp_content_type("text/event-stream")
          |> Plug.Conn.send_resp(200, """
          data: {"candidates":[{"finishReason":"STOP"}]}

          """)
        end
      )

      config = %{api_key: "secret-key", base_url: "http://localhost:#{port}", type: "google"}

      request =
        Adapter.format_request([], [], %{model: "gemini-2.0-flash", provider_type: "google"})

      assert {:ok, ref} = Adapter.stream(request, config)
      collect_chunks(ref)
    end
  end

  # ---------------------------------------------------------------------------
  # complete/2
  # ---------------------------------------------------------------------------

  describe "complete/2" do
    test "rejects a source-disabled persisted model before an HTTP request", %{
      bypass: bypass,
      port: port
    } do
      Synapsis.DataCase.clear_config_store(:provider)
      on_exit(fn -> Synapsis.DataCase.clear_config_store(:provider) end)
      caller = self()

      Gaoxy.Test.stub(bypass, "POST", "/v1/responses", fn conn ->
        send(caller, :http_called)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(ResponsesFixture.response([ResponsesFixture.message("wrong")]))
        )
      end)

      config = managed_provider_config(port, "managed-complete-provider")
      request = %{model: "disabled-model", messages: []}

      assert {:error, :model_unavailable} = Adapter.complete(request, config)
      refute_receive :http_called, 100
    end

    test "persisted config cannot replace provider identity before an HTTP completion", %{
      bypass: bypass,
      port: port
    } do
      Synapsis.DataCase.clear_config_store(:provider)
      on_exit(fn -> Synapsis.DataCase.clear_config_store(:provider) end)
      caller = self()

      Gaoxy.Test.stub(bypass, "POST", "/v1/responses", fn conn ->
        send(caller, :http_called)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(ResponsesFixture.response([ResponsesFixture.message("wrong")]))
        )
      end)

      config =
        managed_provider_config(port, "managed-complete-wrong-id", Ecto.UUID.generate())

      request = %{model: "disabled-model", messages: []}

      assert {:error, :model_unavailable} = Adapter.complete(request, config)
      refute_receive :http_called, 100
    end

    test "Anthropic synchronous completion returns text", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/messages", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(%{
            "content" => [%{"type" => "text", "text" => "The answer is 4"}],
            "stop_reason" => "end_turn"
          })
        )
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "anthropic"}

      request =
        Adapter.format_request([], [], %{
          model: "claude-sonnet-4-20250514",
          system_prompt: "test",
          provider_type: "anthropic"
        })

      # complete/2 sets stream: false on the request
      {:ok, request} = request
      request = Map.put(request, "stream", false)

      assert {:ok, text} = Adapter.complete(request, config)
      assert text == "The answer is 4"
    end

    test "OpenAI synchronous completion returns text", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        headers = Map.new(conn.req_headers)
        assert headers["authorization"] == "Bearer test-key"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(ResponsesFixture.response([ResponsesFixture.message("Hello")]))
        )
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "openai"}

      request =
        Adapter.format_request([], [], %{
          model: "gpt-4o",
          provider_type: "openai"
        })

      assert {:ok, text} = Adapter.complete(request, config)
      assert text == "Hello"
    end

    test "OpenAI complete accepts an all-string config", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        headers = Map.new(conn.req_headers)
        assert headers["authorization"] == "Bearer string-key"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(ResponsesFixture.response([ResponsesFixture.message("Hi")]))
        )
      end)

      config = %{
        "api_key" => "string-key",
        "base_url" => "http://localhost:#{port}",
        "type" => "openai"
      }

      request = Adapter.format_request([], [], %{model: "gpt-4o", provider_type: "openai"})

      assert {:ok, "Hi"} = Adapter.complete(request, config)
    end

    test "OpenAI complete with empty api_key omits Authorization header", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        headers = Map.new(conn.req_headers)
        refute Map.has_key?(headers, "authorization")

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(ResponsesFixture.response([ResponsesFixture.message("Hi")]))
        )
      end)

      config = %{api_key: "", base_url: "http://localhost:#{port}", type: "openai"}
      request = Adapter.format_request([], [], %{model: "gpt-4o", provider_type: "openai"})

      assert {:ok, "Hi"} = Adapter.complete(request, config)
    end

    test "OpenAI complete omits Authorization for a non-binary api_key", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        headers = Map.new(conn.req_headers)
        refute Map.has_key?(headers, "authorization")

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(ResponsesFixture.response([ResponsesFixture.message("Hi")]))
        )
      end)

      config = %{api_key: 123, base_url: "http://localhost:#{port}", type: "openai"}
      request = Adapter.format_request([], [], %{model: "gpt-4o", provider_type: "openai"})

      assert {:ok, "Hi"} = Adapter.complete(request, config)
    end

    test "OpenAI complete does not append duplicate v1 when base_url already ends in v1", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(bypass, "POST", "/api/v1/responses", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(ResponsesFixture.response([ResponsesFixture.message("OK")]))
        )
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}/api/v1", type: "openai"}
      request = Adapter.format_request([], [], %{model: "gpt-4o", provider_type: "openai"})

      assert {:ok, "OK"} = Adapter.complete(request, config)
    end

    test "returns error on 401 unauthorized", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/messages", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          401,
          Formata.JSON.encode!(%{"error" => %{"message" => "invalid_api_key"}})
        )
      end)

      config = %{api_key: "bad-key", base_url: "http://localhost:#{port}", type: "anthropic"}

      request =
        Adapter.format_request([], [], %{
          model: "claude-sonnet-4-20250514",
          provider_type: "anthropic"
        })

      assert {:error, reason} = Adapter.complete(request, config)
      assert reason != nil
    end

    test "Google complete sends API key in header not URL", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(
        bypass,
        "POST",
        "/v1beta/models/gemini-2.0-flash:generateContent",
        fn conn ->
          headers = Map.new(conn.req_headers)
          assert headers["x-goog-api-key"] == "secret-key"
          refute conn.query_string =~ "key="

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Formata.JSON.encode!(%{
              "candidates" => [
                %{
                  "content" => %{"parts" => [%{"text" => "Gemini response"}]},
                  "finishReason" => "STOP"
                }
              ]
            })
          )
        end
      )

      config = %{api_key: "secret-key", base_url: "http://localhost:#{port}", type: "google"}

      request =
        Adapter.format_request([], [], %{model: "gemini-2.0-flash", provider_type: "google"})

      {:ok, request} = request
      request = Map.put(request, "stream", false)
      assert {:ok, "Gemini response"} = Adapter.complete(request, config)
    end

    test "Anthropic complete returns error for unexpected response format", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/messages", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Formata.JSON.encode!(%{"unexpected" => "format"}))
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "anthropic"}

      request =
        Adapter.format_request([], [], %{
          model: "claude-sonnet-4-20250514",
          provider_type: "anthropic"
        })

      assert {:error, reason} = Adapter.complete(request, config)
      assert reason =~ "Anthropic content must be a list"
    end

    test "OpenAI complete returns error for unexpected response format", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Formata.JSON.encode!(%{"unexpected" => "format"}))
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "openai"}

      request =
        Adapter.format_request([], [], %{model: "gpt-4o", provider_type: "openai"})

      assert {:error, reason} = Adapter.complete(request, config)
      assert reason =~ "Responses"
    end

    test "Google complete returns error for unexpected response format", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(
        bypass,
        "POST",
        "/v1beta/models/gemini-2.0-flash:generateContent",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Formata.JSON.encode!(%{"unexpected" => "format"}))
        end
      )

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "google"}

      request =
        Adapter.format_request([], [], %{model: "gemini-2.0-flash", provider_type: "google"})

      {:ok, request} = request
      request = Map.put(request, "stream", false)
      assert {:error, reason} = Adapter.complete(request, config)
      assert reason =~ "Google candidates must be a list"
    end

    test "OpenAI complete without api_key omits Authorization header", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        headers = Map.new(conn.req_headers)
        refute Map.has_key?(headers, "authorization")

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(ResponsesFixture.response([ResponsesFixture.message("Hi")]))
        )
      end)

      config = %{base_url: "http://localhost:#{port}", type: "openai"}

      request = Adapter.format_request([], [], %{model: "gpt-4o", provider_type: "openai"})

      assert {:ok, "Hi"} = Adapter.complete(request, config)
    end

    test "OpenAI complete returns error message from error response body", %{
      bypass: bypass,
      port: port
    } do
      Gaoxy.Test.expect_once(bypass, "POST", "/v1/responses", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          429,
          Formata.JSON.encode!(%{"error" => %{"message" => "rate_limit_exceeded"}})
        )
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "openai"}

      request = Adapter.format_request([], [], %{model: "gpt-4o", provider_type: "openai"})

      assert {:error, "OpenAI provider request failed"} = Adapter.complete(request, config)
    end
  end

  # ---------------------------------------------------------------------------
  # format_request/3
  # ---------------------------------------------------------------------------

  describe "format_request/3" do
    test "sends the selected OpenAI Think level as Responses reasoning effort" do
      for model <- ["gpt-6.2-sol", "openai/gpt-6.2-astra"],
          effort <- ~w(low medium high xhigh max) do
        assert {:ok, %{"reasoning" => %{"effort" => ^effort}}} =
                 Adapter.format_request([], [], %{
                   model: model,
                   provider_type: "openai",
                   reasoning_effort: effort
                 })
      end
    end

    test "formats for anthropic" do
      messages = [%{role: :user, parts: [%Synapsis.Part.Text{content: "Hello"}]}]

      {:ok, request} =
        Adapter.format_request(messages, [], %{
          model: "claude-sonnet-4-20250514",
          system_prompt: "You are helpful",
          provider_type: "anthropic"
        })

      assert request["model"] == "claude-sonnet-4-20250514"
      assert request["system"] == [%{"type" => "text", "text" => "You are helpful"}]
      assert request["stream"] == true
    end

    test "formats for openai" do
      messages = [%{role: :user, parts: [%Synapsis.Part.Text{content: "Hello"}]}]

      {:ok, request} =
        Adapter.format_request(messages, [], %{
          model: "gpt-4o",
          system_prompt: "You are helpful",
          provider_type: "openai",
          reasoning_effort: "max"
        })

      assert request["model"] == "gpt-4o"
      assert request["instructions"] == "You are helpful"
      assert request["store"] == false
      refute Map.has_key?(request, "reasoning")
      assert [%{"role" => "user"}] = request["input"]
    end

    test "formats for google" do
      messages = [%{role: :user, parts: [%Synapsis.Part.Text{content: "Hello"}]}]

      {:ok, request} =
        Adapter.format_request(messages, [], %{
          model: "gemini-2.0-flash",
          system_prompt: "You are helpful",
          provider_type: "google"
        })

      assert request["model"] == "gemini-2.0-flash"

      assert request["systemInstruction"] == %{
               "parts" => [%{"text" => "You are helpful"}]
             }
    end
  end

  # ---------------------------------------------------------------------------
  # models/1
  # ---------------------------------------------------------------------------

  describe "models/1" do
    test "returns static anthropic models including latest" do
      {:ok, models} = Adapter.models(%{type: "anthropic"})
      assert length(models) >= 3
      ids = Enum.map(models, & &1.id)
      assert "claude-sonnet-4-20250514" in ids
      assert "claude-sonnet-4-6" in ids
      assert "claude-opus-4-6" in ids
    end

    test "returns static google models including latest" do
      {:ok, models} = Adapter.models(%{type: "google"})
      assert length(models) >= 3
      ids = Enum.map(models, & &1.id)
      assert "gemini-2.0-flash" in ids
      assert "gemini-2.5-flash" in ids
      assert "gemini-2.5-pro" in ids
    end

    test "fetches openai models from API", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "GET", "/v1/models", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(%{
            "data" => [
              %{"id" => "gpt-4o", "context_length" => 128_000},
              %{"id" => "gpt-4o-mini", "context_length" => 128_000}
            ]
          })
        )
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "openai"}
      {:ok, models} = Adapter.models(config)
      assert length(models) == 2
      ids = Enum.map(models, & &1.id)
      assert "gpt-4o" in ids
    end
  end

  # ---------------------------------------------------------------------------
  # resolve_transport_type/1
  # ---------------------------------------------------------------------------

  describe "resolve_transport_type/1" do
    test "maps string types correctly" do
      assert :anthropic = Adapter.resolve_transport_type("anthropic")
      assert :openai_responses = Adapter.resolve_transport_type("openai")
      assert :openai_responses = Adapter.resolve_transport_type("openai_compat")
      assert :openai_responses = Adapter.resolve_transport_type("local")
      assert :openai_responses = Adapter.resolve_transport_type("openrouter")
      assert :openai_responses = Adapter.resolve_transport_type("groq")
      assert :openai_responses = Adapter.resolve_transport_type("deepseek")
      assert :google = Adapter.resolve_transport_type("google")
    end

    test "passes through atoms" do
      assert :anthropic = Adapter.resolve_transport_type(:anthropic)
      assert :openai_responses = Adapter.resolve_transport_type(:openai)
      assert :google = Adapter.resolve_transport_type(:google)
    end

    test "defaults to openai for unknown" do
      assert :openai_responses = Adapter.resolve_transport_type("unknown")
      assert :openai_responses = Adapter.resolve_transport_type(nil)
    end

    test "defaults to openai for unknown atom" do
      assert :openai_responses = Adapter.resolve_transport_type(:unknown_custom)
      assert :openai_responses = Adapter.resolve_transport_type(:foo)
    end
  end

  # ---------------------------------------------------------------------------
  # cancel/1
  # ---------------------------------------------------------------------------

  describe "cancel/1" do
    test "cancel returns :ok" do
      # Start a long-running task under the provider TaskSupervisor so we have a real PID
      task =
        Task.Supervisor.async_nolink(Synapsis.Provider.TaskSupervisor, fn ->
          Process.sleep(:infinity)
        end)

      assert :ok = Adapter.cancel(task.pid)
    end
  end

  # ---------------------------------------------------------------------------
  # stream/2 error handling
  # ---------------------------------------------------------------------------

  describe "stream/2 error handling" do
    test "sends provider_error when connection refused", %{bypass: bypass, port: port} do
      Gaoxy.Test.verify_and_close!(bypass)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}", type: "anthropic"}

      request =
        Adapter.format_request([], [], %{
          model: "claude-sonnet-4-20250514",
          system_prompt: "test",
          provider_type: "anthropic"
        })

      assert {:ok, _ref} = Adapter.stream(request, config)

      assert_receive {:provider_error, reason}, 5_000
      assert reason =~ "provider refused the connection"
    end

    test "a closed connection after a text delta reports how to continue and emits the delta once" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, {_address, port}} = :inet.sockname(listener)
      on_exit(fn -> :gen_tcp.close(listener) end)

      config = %{type: "openai", base_url: "http://127.0.0.1:#{port}"}
      assert {:ok, %{ref: ref}} = Adapter.stream(%{"model" => "fixture", "input" => []}, config)
      {:ok, socket} = :gen_tcp.accept(listener, 2_000)
      assert {:ok, "POST " <> _request} = :gen_tcp.recv(socket, 0, 2_000)

      chunk = ~s(data: {"type":"response.output_text.delta","delta":"partial"}\n\n)

      :ok =
        :gen_tcp.send(socket, [
          "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n",
          Integer.to_string(byte_size(chunk), 16),
          "\r\n",
          chunk,
          "\r\n"
        ])

      assert_receive {:provider_chunk, {:text_delta, "partial"}}, 2_000
      :ok = :gen_tcp.close(socket)
      assert_receive {:provider_error, reason}, 2_000
      assert reason =~ "connection closed"
      assert reason =~ "follow-up message"
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
      refute_received {:provider_chunk, {:text_delta, _}}
      refute_received :provider_done
      assert {:error, :timeout} = :gen_tcp.accept(listener, 0)
    end
  end

  # ---------------------------------------------------------------------------
  # resolve_transport_type/1 — additional edge cases
  # ---------------------------------------------------------------------------

  describe "resolve_transport_type/1 edge cases" do
    test "groq maps to :openai_responses" do
      assert :openai_responses = Adapter.resolve_transport_type("groq")
    end

    test "deepseek maps to :openai_responses" do
      assert :openai_responses = Adapter.resolve_transport_type("deepseek")
    end

    test "integer input defaults to :openai" do
      assert :openai_responses = Adapter.resolve_transport_type(42)
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp managed_provider_config(port, name, persisted_provider_id \\ :unset) do
    Synapsis.DataCase.clear_config_store(:backplane)

    assert {:ok, _connection} =
             Synapsis.Config.Store.put(:backplane, %{"id" => "source-1", "enabled" => true})

    provider_config = %{
      "managed_by" => "backplane",
      "backplane_source_id" => "source-1",
      "backplane_available" => true,
      "backplane_models" => [
        %{
          "external_id" => "disabled-model",
          "source_available" => false,
          "backplane_available" => false
        },
        %{
          "external_id" => "enabled-model",
          "source_available" => true,
          "backplane_available" => true
        }
      ]
    }

    provider_config =
      if persisted_provider_id == :unset,
        do: provider_config,
        else: Map.put(provider_config, "provider_id", persisted_provider_id)

    assert {:ok, provider} =
             Synapsis.Providers.create(%{
               name: name,
               type: "openai",
               base_url: "http://localhost:#{port}",
               enabled: true,
               config: provider_config
             })

    assert {:ok, config} = Synapsis.Providers.runtime_config(provider.name)
    config
  end

  defp collect_chunks(ref) do
    collect_chunks(ref, [])
  end

  defp collect_chunks(ref, acc) do
    receive do
      {:provider_chunk, chunk} ->
        collect_chunks(ref, [chunk | acc])

      :provider_done ->
        Enum.reverse(acc)

      {:provider_error, _reason} ->
        Enum.reverse(acc)

      {:DOWN, ^ref, :process, _pid, _reason} ->
        Enum.reverse(acc)
    after
      5000 ->
        Enum.reverse(acc)
    end
  end
end
