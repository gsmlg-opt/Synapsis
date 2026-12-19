defmodule Synapsis.Backplane.ClientTest do
  use ExUnit.Case, async: true

  alias Synapsis.Backplane.{Client, Connection}

  test "model catalog discovery preserves a reverse proxy prefix and model metadata" do
    bypass = Gaoxy.Test.open()

    connection =
      connection!(bypass,
        endpoint: Gaoxy.Test.url(bypass, "/gateway"),
        credential: "catalog-token"
      )

    models = [
      %{
        "id" => "provider/model",
        "name" => "Model",
        "context_window" => 128_000,
        "input" => ["text", "image"]
      }
    ]

    Gaoxy.Test.expect_once(bypass, "GET", "/gateway/v1/model-catalog/synapsis", fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer catalog-token"]

      json(conn, %{
        "models" => [
          %{
            "slug" => "provider/model",
            "display_name" => "Model",
            "context_window" => 128_000,
            "input_modalities" => ["text", "image"],
            "supported_reasoning_levels" => [%{"effort" => "high", "description" => "High"}],
            "default_reasoning_level" => "high",
            "priority" => 100,
            "base_instructions" => "Codex-only instructions",
            "model_messages" => %{"instructions_template" => "Codex-only template"}
          }
        ]
      })
    end)

    assert {:ok, ^models} = Client.fetch_models(connection, timeout: 500)
  end

  test "dedicated discovery rejects generic and malformed model responses" do
    for body <- [
          %{"data" => []},
          %{"models" => [nil]},
          %{"models" => [%{"slug" => "a"}, %{"slug" => "a"}]}
        ] do
      bypass = Gaoxy.Test.open()
      connection = connection!(bypass)

      Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
        json(conn, body)
      end)

      assert {:error, :invalid_models_response} = Client.fetch_models(connection, timeout: 500)
    end
  end

  test "named Backplane endpoints retain their restricted model list" do
    bypass = Gaoxy.Test.open()

    connection =
      connection!(bypass, endpoint: Gaoxy.Test.url(bypass, "/gateway/endpoints/coding"))

    Gaoxy.Test.expect_once(bypass, "GET", "/gateway/endpoints/coding/v1/models", fn conn ->
      json(conn, %{
        "data" => [
          %{"id" => "restricted", "name" => "Restricted", "metadata" => %{"source" => "named"}}
        ]
      })
    end)

    assert {:ok,
            [
              %{
                "id" => "restricted",
                "name" => "Restricted",
                "metadata" => %{"source" => "named"}
              }
            ]} =
             Client.fetch_models(connection, timeout: 500)
  end

  test "unavailable model catalog does not fall back to the generic list" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      Plug.Conn.send_resp(conn, 404, "")
    end)

    assert {:error, {:http_status, 404}} = Client.fetch_models(connection, timeout: 500)
  end

  test "discovers the exact Backplane REST and MCP contracts into one snapshot", %{test: test} do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass, credential: "client-secret")
    archive = archive!(test, "review", "Review from the archive.")
    parent = self()

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      send(parent, :models)
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer client-secret"]
      json(conn, %{"models" => [%{"slug" => "model-a"}]})
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills", fn conn ->
      send(parent, :skills)
      assert conn.query_string == "limit=100"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer client-secret"]

      json(conn, %{
        "data" => [
          %{
            "id" => "archive-id",
            "slug" => "review",
            "name" => "Review",
            "source_kind" => "archive",
            "content_hash" => sha256(archive)
          },
          %{
            "id" => "generated-id",
            "slug" => "generated",
            "name" => "Generated",
            "source_kind" => "generated",
            "content_hash" => String.duplicate("b", 64)
          }
        ]
      })
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/review", fn conn ->
      send(parent, :archive_detail)

      json(conn, %{
        "id" => "archive-id",
        "slug" => "review",
        "name" => "Review",
        "source_kind" => "archive",
        "content_hash" => sha256(archive),
        "files" => ["review/SKILL.md"]
      })
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/review/archive", fn conn ->
      send(parent, :archive)

      conn
      |> Plug.Conn.put_resp_content_type("application/x-tar+gzip")
      |> Plug.Conn.send_resp(200, archive)
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/generated", fn conn ->
      send(parent, :generated_detail)

      json(conn, %{
        "id" => "generated-id",
        "slug" => "generated",
        "name" => "Generated",
        "source_kind" => "generated",
        "content" => "Generated body."
      })
    end)

    Gaoxy.Test.expect(bypass, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      message = Formata.JSON.decode!(body)

      case message["method"] do
        "initialize" ->
          send(parent, :initialize)

          assert Plug.Conn.get_req_header(conn, "accept") == [
                   "application/json, text/event-stream"
                 ]

          conn
          |> Plug.Conn.put_resp_header("mcp-session-id", "session-1")
          |> json(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "result" => %{"protocolVersion" => "2025-03-26"}
          })

        "notifications/initialized" ->
          send(parent, :initialized)
          assert Plug.Conn.get_req_header(conn, "mcp-session-id") == ["session-1"]
          assert Plug.Conn.get_req_header(conn, "mcp-protocol-version") == ["2025-03-26"]

          assert Plug.Conn.get_req_header(conn, "accept") == [
                   "application/json, text/event-stream"
                 ]

          Plug.Conn.send_resp(conn, 202, "")

        "tools/list" ->
          send(parent, :tools)
          assert Plug.Conn.get_req_header(conn, "mcp-session-id") == ["session-1"]
          assert Plug.Conn.get_req_header(conn, "mcp-protocol-version") == ["2025-03-26"]

          assert Plug.Conn.get_req_header(conn, "accept") == [
                   "application/json, text/event-stream"
                 ]

          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 2,
            "result" => %{"tools" => [%{"name" => "memory::search"}]}
          })
      end
    end)

    assert {:ok, %{__struct__: Synapsis.Backplane.Snapshot} = snapshot} =
             Client.fetch_snapshot(connection, timeout: 500)

    assert Enum.map(snapshot.models, & &1.external_id) == ["model-a"]

    assert Enum.map(snapshot.skills, &{&1.external_id, &1.metadata["content"]}) == [
             {"archive-id", "Review from the archive."},
             {"generated-id", "Generated body."}
           ]

    assert Enum.map(snapshot.mcp_tools, & &1.external_id) == ["memory::search"]
    assert snapshot.errors == %{}

    assert_receive :models
    assert_receive :skills
    assert_receive :archive_detail
    assert_receive :archive
    assert_receive :generated_detail
    assert_receive :initialize
    assert_receive :initialized
    assert_receive :tools
  end

  test "discovers advertised MCP prompts and resources through the tools session" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)
    parent = self()

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      json(conn, %{"models" => []})
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills", fn conn ->
      json(conn, %{"data" => []})
    end)

    Gaoxy.Test.expect(bypass, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      method = Formata.JSON.decode!(body)["method"]
      send(parent, {:mcp_method, method, Plug.Conn.get_req_header(conn, "mcp-session-id")})

      case method do
        "initialize" ->
          conn
          |> Plug.Conn.put_resp_header("mcp-session-id", "capability-session")
          |> json(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "result" => %{
              "protocolVersion" => "2025-03-26",
              "capabilities" => %{"tools" => %{}, "prompts" => %{}, "resources" => %{}}
            }
          })

        "notifications/initialized" ->
          Plug.Conn.send_resp(conn, 202, "")

        "tools/list" ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 2,
            "result" => %{"tools" => [%{"name" => "memory::search"}]}
          })

        "prompts/list" ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 3,
            "result" => %{"prompts" => [%{"name" => "review", "description" => "Review"}]}
          })

        "resources/list" ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 4,
            "result" => %{
              "resources" => [%{"uri" => "memory://recent", "name" => "Recent memory"}]
            }
          })

        "resources/templates/list" ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 5,
            "result" => %{
              "resourceTemplates" => [
                %{"uriTemplate" => "memory://sessions/{id}", "name" => "Session memory"}
              ]
            }
          })
      end
    end)

    assert {:ok, snapshot} = Client.fetch_snapshot(connection, timeout: 500)
    assert Enum.map(snapshot.mcp_tools, & &1.external_id) == ["memory::search"]

    assert Enum.map(snapshot.other_capabilities, &{&1.kind, &1.external_id}) == [
             {"mcp_prompt", "prompt:review"},
             {"mcp_resource", "resource:memory://recent"},
             {"mcp_resource_template", "resource_template:memory://sessions/{id}"}
           ]

    assert snapshot.incomplete_surfaces == %{}

    assert_receive {:mcp_method, "initialize", []}

    for method <- [
          "notifications/initialized",
          "tools/list",
          "prompts/list",
          "resources/list",
          "resources/templates/list"
        ] do
      assert_receive {:mcp_method, ^method, ["capability-session"]}
    end
  end

  test "follows MCP pagination cursors for every discovered catalog in one session" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)
    parent = self()

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      json(conn, %{"models" => []})
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills", fn conn -> json(conn, %{"data" => []}) end)

    Gaoxy.Test.expect(bypass, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      message = Formata.JSON.decode!(body)
      cursor = get_in(message, ["params", "cursor"])
      send(parent, {:mcp_page, message["method"], cursor})

      case {message["method"], cursor} do
        {"initialize", nil} ->
          conn
          |> Plug.Conn.put_resp_header("mcp-session-id", "paginated-session")
          |> json(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "result" => %{
              "protocolVersion" => "2025-03-26",
              "capabilities" => %{"tools" => %{}, "prompts" => %{}, "resources" => %{}}
            }
          })

        {"notifications/initialized", nil} ->
          Plug.Conn.send_resp(conn, 202, "")

        {"tools/list", nil} ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 2,
            "result" => %{
              "tools" => [%{"name" => "memory::search"}],
              "nextCursor" => "tools-2"
            }
          })

        {"tools/list", "tools-2"} ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 2,
            "result" => %{"tools" => [%{"name" => "memory::write"}]}
          })

        {"prompts/list", nil} ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 3,
            "result" => %{
              "prompts" => [%{"name" => "review"}],
              "nextCursor" => "prompts-2"
            }
          })

        {"prompts/list", "prompts-2"} ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 3,
            "result" => %{"prompts" => [%{"name" => "draft"}]}
          })

        {"resources/list", nil} ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 4,
            "result" => %{
              "resources" => [%{"uri" => "memory://recent"}],
              "nextCursor" => "resources-2"
            }
          })

        {"resources/list", "resources-2"} ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 4,
            "result" => %{"resources" => [%{"uri" => "memory://archive"}]}
          })

        {"resources/templates/list", nil} ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 5,
            "result" => %{
              "resourceTemplates" => [%{"uriTemplate" => "memory://sessions/{id}"}],
              "nextCursor" => "templates-2"
            }
          })

        {"resources/templates/list", "templates-2"} ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 5,
            "result" => %{
              "resourceTemplates" => [%{"uriTemplate" => "memory://projects/{id}"}]
            }
          })
      end
    end)

    assert {:ok, snapshot} = Client.fetch_snapshot(connection, timeout: 500)

    assert MapSet.new(snapshot.mcp_tools, & &1.external_id) ==
             MapSet.new(["memory::search", "memory::write"])

    assert MapSet.new(snapshot.other_capabilities, & &1.external_id) ==
             MapSet.new([
               "prompt:review",
               "prompt:draft",
               "resource:memory://recent",
               "resource:memory://archive",
               "resource_template:memory://sessions/{id}",
               "resource_template:memory://projects/{id}"
             ])

    for {method, cursor} <- [
          {"tools/list", "tools-2"},
          {"prompts/list", "prompts-2"},
          {"resources/list", "resources-2"},
          {"resources/templates/list", "templates-2"}
        ] do
      assert_receive {:mcp_page, ^method, ^cursor}
    end

    assert_received {:mcp_page, "initialize", nil}
    refute_received {:mcp_page, "initialize", _cursor}
  end

  test "fails the tools surface when a later MCP page fails" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)

    Gaoxy.Test.expect(bypass, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      message = Formata.JSON.decode!(body)

      case {message["method"], get_in(message, ["params", "cursor"])} do
        {"initialize", nil} ->
          conn
          |> Plug.Conn.put_resp_header("mcp-session-id", "failed-page-session")
          |> json(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "result" => %{"protocolVersion" => "2025-03-26"}
          })

        {"notifications/initialized", nil} ->
          Plug.Conn.send_resp(conn, 202, "")

        {"tools/list", nil} ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 2,
            "result" => %{
              "tools" => [%{"name" => "first-page-tool"}],
              "nextCursor" => "tools-2"
            }
          })

        {"tools/list", "tools-2"} ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 2,
            "error" => %{"code" => -32_603, "message" => "catalog unavailable"}
          })
      end
    end)

    assert {:error, {:mcp_error, %{"message" => "catalog unavailable"}}} =
             Client.list_tools(connection, timeout: 500)
  end

  test "fails MCP pagination when a server repeats a cursor" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)

    Gaoxy.Test.expect(bypass, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      message = Formata.JSON.decode!(body)

      case {message["method"], get_in(message, ["params", "cursor"])} do
        {"initialize", nil} ->
          conn
          |> Plug.Conn.put_resp_header("mcp-session-id", "cursor-cycle-session")
          |> json(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "result" => %{"protocolVersion" => "2025-03-26"}
          })

        {"notifications/initialized", nil} ->
          Plug.Conn.send_resp(conn, 202, "")

        {"tools/list", nil} ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 2,
            "result" => %{"tools" => [], "nextCursor" => "repeated-cursor"}
          })

        {"tools/list", "repeated-cursor"} ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 2,
            "result" => %{"tools" => [], "nextCursor" => "repeated-cursor"}
          })
      end
    end)

    assert {:error, :mcp_cursor_cycle} = Client.list_tools(connection, timeout: 500)
  end

  test "stops MCP pagination at the configured page limit" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)
    parent = self()

    Gaoxy.Test.expect(bypass, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      message = Formata.JSON.decode!(body)
      cursor = get_in(message, ["params", "cursor"])

      case {message["method"], cursor} do
        {"initialize", nil} ->
          conn
          |> Plug.Conn.put_resp_header("mcp-session-id", "page-limit-session")
          |> json(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "result" => %{"protocolVersion" => "2025-03-26"}
          })

        {"notifications/initialized", nil} ->
          Plug.Conn.send_resp(conn, 202, "")

        {"tools/list", nil} ->
          send(parent, {:tools_cursor, nil})

          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 2,
            "result" => %{"tools" => [], "nextCursor" => "tools-2"}
          })

        {"tools/list", next_cursor} ->
          send(parent, {:tools_cursor, next_cursor})
          json(conn, %{"jsonrpc" => "2.0", "id" => 2, "result" => %{"tools" => []}})
      end
    end)

    assert {:error, :mcp_page_limit_exceeded} =
             Client.list_tools(connection, timeout: 500, max_mcp_pages: 1)

    assert_received {:tools_cursor, nil}
    refute_received {:tools_cursor, "tools-2"}
  end

  test "keeps tools and successful optional capabilities when an advertised MCP surface fails" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      json(conn, %{"models" => []})
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills", fn conn ->
      json(conn, %{"data" => []})
    end)

    Gaoxy.Test.expect(bypass, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      message = Formata.JSON.decode!(body)

      case message["method"] do
        "initialize" ->
          conn
          |> Plug.Conn.put_resp_header("mcp-session-id", "partial-session")
          |> json(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "result" => %{
              "protocolVersion" => "2025-03-26",
              "capabilities" => %{"prompts" => %{}, "resources" => %{}}
            }
          })

        "notifications/initialized" ->
          Plug.Conn.send_resp(conn, 202, "")

        "tools/list" ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 2,
            "result" => %{"tools" => [%{"name" => "memory::search"}]}
          })

        "prompts/list" ->
          case get_in(message, ["params", "cursor"]) do
            nil ->
              json(conn, %{
                "jsonrpc" => "2.0",
                "id" => 3,
                "result" => %{
                  "prompts" => [%{"name" => "cached-review"}],
                  "nextCursor" => "prompts-2"
                }
              })

            "prompts-2" ->
              json(conn, %{
                "jsonrpc" => "2.0",
                "id" => 3,
                "error" => %{"code" => -32_603, "message" => "prompt registry unavailable"}
              })
          end

        "resources/list" ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 4,
            "result" => %{"resources" => [%{"uri" => "memory://recent", "name" => "Recent"}]}
          })

        "resources/templates/list" ->
          json(conn, %{
            "jsonrpc" => "2.0",
            "id" => 5,
            "result" => %{"resourceTemplates" => []}
          })
      end
    end)

    assert {:ok, snapshot} = Client.fetch_snapshot(connection, timeout: 500)
    assert Enum.map(snapshot.mcp_tools, & &1.external_id) == ["memory::search"]

    assert Enum.map(snapshot.other_capabilities, & &1.external_id) == [
             "resource:memory://recent"
           ]

    assert %{other_capabilities: %{prompts: {:mcp_error, error}}} =
             snapshot.incomplete_surfaces

    assert error["message"] == "prompt registry unavailable"
    assert snapshot.errors == %{}
  end

  test "keeps successful surfaces when another discovery surface fails" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      Plug.Conn.send_resp(conn, 503, "offline")
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills", fn conn ->
      json(conn, %{"data" => []})
    end)

    Gaoxy.Test.expect_once(bypass, "POST", "/mcp", fn conn ->
      Plug.Conn.send_resp(conn, 503, "offline")
    end)

    assert {:ok, snapshot} = Client.fetch_snapshot(connection, timeout: 500)
    assert snapshot.skills == []
    assert snapshot.errors == %{models: {:http_status, 503}, mcp_tools: {:http_status, 503}}
  end

  test "marks an exact-limit skill catalog incomplete" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)

    skills =
      for index <- 1..100 do
        slug = "skill-#{index}"
        %{"id" => slug, "slug" => slug, "name" => slug, "source_kind" => "generated"}
      end

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      json(conn, %{"models" => []})
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills", fn conn ->
      assert conn.query_string == "limit=100"
      json(conn, %{"data" => skills})
    end)

    for %{"slug" => slug} <- skills do
      Gaoxy.Test.expect_once(bypass, "GET", "/skills/#{slug}", fn conn ->
        json(conn, %{
          "id" => slug,
          "slug" => slug,
          "name" => slug,
          "source_kind" => "generated",
          "content" => "Content for #{slug}"
        })
      end)
    end

    expect_empty_mcp(bypass)

    assert {:ok, snapshot} = Client.fetch_snapshot(connection, timeout: 500)
    assert length(snapshot.skills) == 100
    assert Map.get(snapshot, :incomplete_surfaces) == %{skills: :skills_limit_reached}
  end

  test "bounds model, skill list, and generated skill detail JSON before decoding" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      chunked_json(conn, %{"models" => [%{"slug" => String.duplicate("m", 5_000)}]})
    end)

    assert {:error, :models_response_too_large} =
             Client.fetch_models(connection, timeout: 500, max_models_response_bytes: 256)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills", fn conn ->
      chunked_json(conn, %{
        "data" => [%{"slug" => "large", "description" => String.duplicate("s", 5_000)}]
      })
    end)

    assert {:error, :skills_response_too_large} =
             Client.list_skills(connection, timeout: 500, max_skills_response_bytes: 256)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/generated", fn conn ->
      chunked_json(conn, %{
        "slug" => "generated",
        "source_kind" => "generated",
        "content" => String.duplicate("g", 5_000)
      })
    end)

    assert {:error, :skill_detail_response_too_large} =
             Client.fetch_skill(connection, "generated",
               timeout: 500,
               max_skill_detail_response_bytes: 256,
               max_skill_content_bytes: 10_000
             )

    Gaoxy.Test.verify!(bypass)
  end

  test "bounds every MCP response phase before decoding" do
    for oversized_phase <- [:initialize, :initialized, :tools] do
      bypass = Gaoxy.Test.open()
      connection = connection!(bypass)

      Gaoxy.Test.expect(bypass, "POST", "/mcp", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        method = Formata.JSON.decode!(body)["method"]

        case {oversized_phase, method} do
          {:initialize, "initialize"} ->
            conn
            |> Plug.Conn.put_resp_header("mcp-session-id", "bounded-session")
            |> oversized_mcp_response(1)

          {_phase, "initialize"} ->
            conn
            |> Plug.Conn.put_resp_header("mcp-session-id", "bounded-session")
            |> json(%{
              "jsonrpc" => "2.0",
              "id" => 1,
              "result" => %{"protocolVersion" => "2025-03-26"}
            })

          {:initialized, "notifications/initialized"} ->
            oversized_mcp_response(conn, nil)

          {_phase, "notifications/initialized"} ->
            Plug.Conn.send_resp(conn, 202, "")

          {:tools, "tools/list"} ->
            oversized_mcp_response(conn, 2)
        end
      end)

      assert {:error, :mcp_response_too_large} =
               Client.list_tools(connection, timeout: 500, max_mcp_response_bytes: 256)

      Gaoxy.Test.verify!(bypass)
    end
  end

  test "enforces a total request timeout against drip-fed response chunks" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_chunked(200)

      send_slow_chunks(
        conn,
        Formata.JSON.encode!(%{"models" => [%{"slug" => String.duplicate("m", 100)}]}),
        8,
        20
      )
    end)

    assert {:error, %{reason: :timeout}} = Client.fetch_models(connection, timeout: 60)
    Gaoxy.Test.verify!(bypass)
  end

  test "bounds decompressed models before JSON decoding" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      payload = Formata.JSON.encode!(%{"models" => [%{"slug" => String.duplicate("m", 5_000)}]})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.put_resp_header("content-encoding", "gzip")
      |> Plug.Conn.send_resp(200, :zlib.gzip(payload))
    end)

    assert {:error, :models_response_too_large} =
             Client.fetch_models(connection, timeout: 500, max_models_response_bytes: 256)
  end

  test "does not follow discovery redirects" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)
    owner = self()

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", Gaoxy.Test.url(bypass, "/redirected"))
      |> Plug.Conn.send_resp(302, "")
    end)

    Gaoxy.Test.stub(bypass, "GET", "/redirected", fn conn ->
      send(owner, :redirect_followed)
      json(conn, %{"data" => []})
    end)

    assert {:error, {:http_status, 302}} = Client.fetch_models(connection, timeout: 500)
    refute_received :redirect_followed
  end

  test "accepts more than 100 models when the bounded response is valid" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)
    models = for index <- 1..101, do: %{"id" => "model-#{index}"}

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      json(conn, %{"models" => Enum.map(models, fn model -> %{"slug" => model["id"]} end)})
    end)

    assert {:ok, ^models} =
             Client.fetch_models(connection, timeout: 500, max_models_response_bytes: 20_000)
  end

  test "retains explicit unavailable content metadata for database and github skills", %{
    test: test
  } do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)
    archive = archive!(test, "archive", "Archive body.")

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      json(conn, %{"models" => []})
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills", fn conn ->
      json(conn, %{
        "data" => [
          %{"id" => "archive-id", "slug" => "archive", "source_kind" => "archive"},
          %{"id" => "generated-id", "slug" => "generated", "source_kind" => "generated"},
          %{"id" => "database-id", "slug" => "database", "source_kind" => "database"},
          %{"id" => "github-id", "slug" => "github", "source_kind" => "github"}
        ]
      })
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/archive", fn conn ->
      json(conn, %{
        "id" => "archive-id",
        "slug" => "archive",
        "source_kind" => "archive",
        "content_hash" => sha256(archive),
        "files" => ["archive/SKILL.md"]
      })
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/archive/archive", fn conn ->
      Plug.Conn.send_resp(conn, 200, archive)
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/generated", fn conn ->
      json(conn, %{
        "id" => "generated-id",
        "slug" => "generated",
        "source_kind" => "generated",
        "content" => "Generated body."
      })
    end)

    for kind <- ~w(database github) do
      Gaoxy.Test.expect_once(bypass, "GET", "/skills/#{kind}", fn conn ->
        json(conn, %{
          "id" => "#{kind}-id",
          "slug" => kind,
          "source_kind" => kind,
          "files" => []
        })
      end)
    end

    expect_empty_mcp(bypass)

    assert {:ok, snapshot} = Client.fetch_snapshot(connection, timeout: 500)
    assert snapshot.errors == %{}
    assert length(snapshot.skills) == 4
    skills = Map.new(snapshot.skills, &{&1.external_id, &1.metadata})
    assert skills["archive-id"]["content"] == "Archive body."
    assert skills["generated-id"]["content"] == "Generated body."

    for id <- ~w(database-id github-id) do
      metadata = skills[id]
      assert metadata["content_available"] == false
      assert metadata["content_unavailable_reason"] == "source_kind_not_exportable"
      assert metadata["content_reference"]["upstream_issue"] == "gsmlg-opt/backplane#30"
      refute Map.has_key?(metadata, "content")
    end
  end

  test "verifies archive content hashes and rejects missing hashes", %{test: test} do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)
    archive = archive!(test, "hash", "Hash body.")

    for {slug, detail, expected} <- [
          {"mismatch",
           %{
             "slug" => "mismatch",
             "source_kind" => "archive",
             "content_hash" => String.duplicate("0", 64)
           }, :archive_content_hash_mismatch},
          {"invalid",
           %{
             "slug" => "invalid",
             "source_kind" => "archive",
             "content_hash" => "not-a-sha256"
           }, :invalid_archive_content_hash},
          {"missing", %{"slug" => "missing", "source_kind" => "archive"},
           :missing_archive_content_hash}
        ] do
      Gaoxy.Test.expect_once(bypass, "GET", "/skills/#{slug}", fn conn -> json(conn, detail) end)

      if expected == :archive_content_hash_mismatch do
        Gaoxy.Test.expect_once(bypass, "GET", "/skills/#{slug}/archive", fn conn ->
          Plug.Conn.send_resp(conn, 200, archive)
        end)
      end

      assert {:error, ^expected} = Client.fetch_skill(connection, slug, timeout: 500)
    end
  end

  test "redacts credentials from per-surface protocol errors" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass, credential: "never-print-this")

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      json(conn, %{"models" => []})
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills", fn conn ->
      json(conn, %{"data" => []})
    end)

    Gaoxy.Test.expect_once(bypass, "POST", "/mcp", fn conn ->
      json(conn, %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "error" => %{"code" => -32_000, "message" => "rejected never-print-this"}
      })
    end)

    assert {:ok, snapshot} = Client.fetch_snapshot(connection, timeout: 500)
    refute inspect(snapshot.errors) =~ "never-print-this"
    assert inspect(snapshot.errors) =~ "[REDACTED]"
  end

  test "rejects unsafe and over-limit archive contents", %{test: test} do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)

    for {slug, entries, expected} <- [
          {"unsafe", [{"../SKILL.md", "unsafe"}], :unsafe_archive_path},
          {"encoded", [{"%2e%2e/SKILL.md", "unsafe"}], :unsafe_archive_path},
          {"windows", [{"C:/SKILL.md", "unsafe"}], :unsafe_archive_path},
          {"large", [{"large/SKILL.md", String.duplicate("x", 2_000)}], :skill_content_too_large}
        ] do
      archive = archive_entries!(test, slug, entries)

      Gaoxy.Test.expect_once(bypass, "GET", "/skills/#{slug}", fn conn ->
        json(conn, %{
          "slug" => slug,
          "source_kind" => "archive",
          "content_hash" => sha256(archive)
        })
      end)

      Gaoxy.Test.expect_once(bypass, "GET", "/skills/#{slug}/archive", fn conn ->
        Plug.Conn.send_resp(conn, 200, archive)
      end)

      assert {:error, ^expected} =
               Client.fetch_skill(connection, slug,
                 timeout: 500,
                 max_skill_content_bytes: 1_000
               )
    end
  end

  test "reads a validated Backplane archive that contains its root directory", %{test: test} do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)
    archive = archive_with_directory!(test, "rooted", "Rooted body.")

    assert {:ok, [{_name, :directory, 0, _mtime, _mode, _uid, _gid} | _rest]} =
             :erl_tar.table({:binary, archive}, [:compressed, :verbose])

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/rooted", fn conn ->
      json(conn, %{
        "slug" => "rooted",
        "source_kind" => "archive",
        "content_hash" => sha256(archive)
      })
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/rooted/archive", fn conn ->
      Plug.Conn.send_resp(conn, 200, archive)
    end)

    assert {:ok, %{"content" => "Rooted body."}} =
             Client.fetch_skill(connection, "rooted", timeout: 500)
  end

  test "reads a GNU PAX archive accepted by Backplane archive inspection" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)
    content = valid_skill_md("pax-skill")
    archive = pax_archive!("./pax/SKILL.md", content)

    assert {:ok, [{name, :regular, size, _mtime, _mode, _uid, _gid}]} =
             :erl_tar.table({:binary, archive}, [:compressed, :verbose])

    assert IO.chardata_to_string(name) == "./pax/SKILL.md"
    assert size == byte_size(content)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/pax", fn conn ->
      json(conn, %{
        "slug" => "pax",
        "source_kind" => "archive",
        "content_hash" => sha256(archive)
      })
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/pax/archive", fn conn ->
      Plug.Conn.send_resp(conn, 200, archive)
    end)

    assert {:ok, %{"content" => ^content}} =
             Client.fetch_skill(connection, "pax", timeout: 500)
  end

  test "allows valid directory metadata below the total-entry guard", %{test: test} do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)
    regular = archive!(test, "bounded", "Bounded body.") |> :zlib.gunzip()

    directories =
      for index <- 1..257, into: "" do
        tar_directory_header("bounded/dir-#{index}/")
      end

    archive = :zlib.gzip(directories <> regular)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/bounded", fn conn ->
      json(conn, %{
        "slug" => "bounded",
        "source_kind" => "archive",
        "content_hash" => sha256(archive)
      })
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/bounded/archive", fn conn ->
      Plug.Conn.send_resp(conn, 200, archive)
    end)

    assert {:ok, %{"content" => "Bounded body."}} =
             Client.fetch_skill(connection, "bounded", timeout: 500)
  end

  test "matches Backplane's 500 regular-file archive limit", %{test: test} do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)

    for {slug, count, expected} <- [
          {"five-hundred", 500, :ok},
          {"five-hundred-one", 501, {:error, :archive_file_limit_exceeded}}
        ] do
      entries =
        [{"#{slug}/SKILL.md", "Limit body."}] ++
          for(index <- 2..count, do: {"#{slug}/file-#{index}.txt", ""})

      archive = archive_entries!(test, slug, entries)

      Gaoxy.Test.expect_once(bypass, "GET", "/skills/#{slug}", fn conn ->
        json(conn, %{
          "slug" => slug,
          "source_kind" => "archive",
          "content_hash" => sha256(archive)
        })
      end)

      Gaoxy.Test.expect_once(bypass, "GET", "/skills/#{slug}/archive", fn conn ->
        Plug.Conn.send_resp(conn, 200, archive)
      end)

      case expected do
        :ok ->
          assert {:ok, %{"content" => "Limit body."}} =
                   Client.fetch_skill(connection, slug, timeout: 500)

        {:error, reason} ->
          assert {:error, ^reason} = Client.fetch_skill(connection, slug, timeout: 500)
      end
    end
  end

  test "rejects symlink and special archive entries before extraction" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)

    for {slug, type} <- [{"symlink", "2"}, {"character-device", "3"}] do
      archive = unsafe_type_archive!(slug, type)

      Gaoxy.Test.expect_once(bypass, "GET", "/skills/#{slug}", fn conn ->
        json(conn, %{
          "slug" => slug,
          "source_kind" => "archive",
          "content_hash" => sha256(archive)
        })
      end)

      Gaoxy.Test.expect_once(bypass, "GET", "/skills/#{slug}/archive", fn conn ->
        Plug.Conn.send_resp(conn, 200, archive)
      end)

      assert {:error, :unsafe_archive_entry} =
               Client.fetch_skill(connection, slug, timeout: 500)
    end
  end

  test "rejects an archive with a corrupt tar header checksum", %{test: test} do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)
    tar = archive!(test, "checksum", "Checksum body.") |> :zlib.gunzip()
    <<header::binary-size(512), rest::binary>> = tar
    archive = :zlib.gzip(put_tar_field(header, 0, 1, "X") <> rest)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/checksum", fn conn ->
      json(conn, %{
        "slug" => "checksum",
        "source_kind" => "archive",
        "content_hash" => sha256(archive)
      })
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/checksum/archive", fn conn ->
      Plug.Conn.send_resp(conn, 200, archive)
    end)

    assert {:error, :invalid_archive} =
             Client.fetch_skill(connection, "checksum", timeout: 500)
  end

  test "stops inflating a high-ratio gzip archive at the expanded-size bound", %{test: test} do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)
    archive = archive!(test, "bomb", String.duplicate("x", 1_000_000))
    assert byte_size(archive) < 10_000

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/bomb", fn conn ->
      json(conn, %{
        "slug" => "bomb",
        "source_kind" => "archive",
        "content_hash" => sha256(archive)
      })
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/bomb/archive", fn conn ->
      Plug.Conn.send_resp(conn, 200, archive)
    end)

    assert {:error, :archive_expanded_too_large} =
             Client.fetch_skill(connection, "bomb",
               timeout: 500,
               max_expanded_bytes: 32_000,
               max_skill_content_bytes: 2_000_000
             )
  end

  test "omits authorization for blank credentials" do
    bypass = Gaoxy.Test.open()
    connection = connection!(bypass, credential: "  ")

    Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == []
      json(conn, %{"models" => []})
    end)

    assert {:ok, []} = Client.fetch_models(connection, timeout: 500)
  end

  test "paginates the Skill Protocol v1 catalog and preserves exact references" do
    bypass = Gaoxy.Test.open()

    {:ok, connection} =
      Connection.new(%{
        name: "skill-protocol",
        endpoint: String.trim_trailing(Gaoxy.Test.url(bypass), "/"),
        credential: "protocol-secret"
      })

    digest_a = "sha256:" <> String.duplicate("a", 64)
    digest_b = "sha256:" <> String.duplicate("b", 64)

    Gaoxy.Test.expect(bypass, "GET", "/skill-protocol/v1/catalog", fn conn ->
      params = URI.decode_query(conn.query_string)
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer protocol-secret"]

      case params["cursor"] do
        nil ->
          json(conn, %{
            "protocol_version" => "1",
            "data" => [protocol_descriptor("review", "rev-1", digest_a)],
            "next_cursor" => "page-2"
          })

        "page-2" ->
          json(conn, %{
            "protocol_version" => "1",
            "data" => [protocol_descriptor("deploy", "rev-2", digest_b)],
            "next_cursor" => nil
          })
      end
    end)

    assert {:ok, skills, false} =
             Client.list_protocol_skills(connection, max_skills: 3, timeout: 500)

    assert Enum.map(skills, &{&1["id"], &1["revision"], &1["artifact_digest"]}) == [
             {"review", "rev-1", digest_a},
             {"deploy", "rev-2", digest_b}
           ]

    assert Enum.all?(skills, & &1["enabled"])
    refute Enum.any?(skills, &Map.has_key?(&1, "content"))
    refute Enum.any?(skills, &Map.has_key?(&1, "disable_model_invocation"))
  end

  test "traverses more than one full Skill Protocol page by default" do
    bypass = Gaoxy.Test.open()
    {:ok, connection} = Connection.new(%{name: "many-skills", endpoint: Gaoxy.Test.url(bypass)})
    digest = "sha256:" <> String.duplicate("a", 64)

    Gaoxy.Test.expect(bypass, "GET", "/skill-protocol/v1/catalog", fn conn ->
      params = URI.decode_query(conn.query_string)
      assert params["limit"] == "100"
      {ids, cursor} = if params["cursor"], do: {[101], nil}, else: {Enum.to_list(1..100), "next"}

      json(conn, %{
        "protocol_version" => "1",
        "data" => Enum.map(ids, &protocol_descriptor("skill-#{&1}", "rev-1", digest)),
        "next_cursor" => cursor
      })
    end)

    assert {:ok, skills, false} = Client.list_protocol_skills(connection)
    assert length(skills) == 101
    assert Enum.all?(skills, & &1["enabled"])
  end

  defp connection!(bypass, opts \\ []) do
    {:ok, connection} =
      Connection.new(%{
        name: "http",
        endpoint: Keyword.get(opts, :endpoint, String.trim_trailing(Gaoxy.Test.url(bypass), "/")),
        credential: Keyword.get(opts, :credential),
        connection_options: %{"skill_protocol" => "legacy"}
      })

    connection
  end

  defp protocol_descriptor(skill_id, revision, digest) do
    %{
      "skill_id" => skill_id,
      "name" => skill_id,
      "description" => "#{skill_id} description",
      "revision" => revision,
      "artifact_digest" => digest,
      "publication_status" => "ready"
    }
  end

  defp archive!(test, slug, content) do
    archive_entries!(test, slug, [{"#{slug}/SKILL.md", content}])
  end

  defp archive_entries!(test, slug, entries) do
    path =
      Path.join(
        System.tmp_dir!(),
        "synapsis-backplane-#{test}-#{slug}-#{System.unique_integer([:positive])}.tar.gz"
      )

    tar_entries = Enum.map(entries, fn {name, content} -> {String.to_charlist(name), content} end)
    :ok = :erl_tar.create(String.to_charlist(path), tar_entries, [:compressed])
    bytes = File.read!(path)
    File.rm!(path)
    bytes
  end

  defp archive_with_directory!(test, slug, content) do
    regular = archive!(test, slug, content) |> :zlib.gunzip()
    :zlib.gzip(tar_directory_header(slug <> "/") <> regular)
  end

  defp pax_archive!(path, content) do
    record = pax_record("path", path)

    tar =
      tar_header("PaxHeaders/skill", "x", byte_size(record)) <>
        tar_payload(record) <>
        tar_header("placeholder", "0", byte_size(content)) <>
        tar_payload(content) <>
        :binary.copy(<<0>>, 1_024)

    :zlib.gzip(tar)
  end

  defp valid_skill_md(name) do
    """
    ---
    name: #{name}
    description: PAX archive compatibility test
    tags: [archive, test]
    version: "1.0.0"
    ---

    # #{name}
    """
  end

  defp unsafe_type_archive!(slug, type) do
    skill = "#{slug}/SKILL.md"

    tar =
      tar_header(skill, "0", byte_size("Body.")) <>
        tar_payload("Body.") <>
        tar_header("#{slug}/unsafe", type, 0, "#{slug}/SKILL.md") <>
        :binary.copy(<<0>>, 1_024)

    :zlib.gzip(tar)
  end

  defp pax_record(key, value, expected_size \\ 0) do
    record = "#{expected_size} #{key}=#{value}\n"
    actual_size = byte_size(record)

    if actual_size == expected_size,
      do: record,
      else: pax_record(key, value, actual_size)
  end

  defp tar_payload(content) do
    padding = rem(512 - rem(byte_size(content), 512), 512)
    content <> :binary.copy(<<0>>, padding)
  end

  defp tar_directory_header(name) do
    tar_header(name, "5", 0)
  end

  defp tar_header(name, type, size, link_name \\ "") do
    header =
      :binary.copy(<<0>>, 512)
      |> put_tar_field(0, 100, name)
      |> put_tar_field(100, 8, "0000755\0")
      |> put_tar_field(108, 8, "0000000\0")
      |> put_tar_field(116, 8, "0000000\0")
      |> put_tar_field(
        124,
        12,
        size |> Integer.to_string(8) |> String.pad_leading(11, "0") |> Kernel.<>(<<0>>)
      )
      |> put_tar_field(136, 12, "00000000000\0")
      |> put_tar_field(148, 8, "        ")
      |> put_tar_field(156, 1, type)
      |> put_tar_field(157, 100, link_name)
      |> put_tar_field(257, 6, "ustar\0")
      |> put_tar_field(263, 2, "00")

    checksum =
      header
      |> :binary.bin_to_list()
      |> Enum.sum()
      |> Integer.to_string(8)
      |> String.pad_leading(6, "0")

    put_tar_field(header, 148, 8, checksum <> <<0, 32>>)
  end

  defp put_tar_field(binary, offset, length, value) do
    value = value <> :binary.copy(<<0>>, length - byte_size(value))
    <<prefix::binary-size(offset), _old::binary-size(length), suffix::binary>> = binary
    prefix <> value <> suffix
  end

  defp json(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Formata.JSON.encode!(body))
  end

  defp chunked_json(conn, body) do
    conn =
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_chunked(200)

    send_chunks(conn, Formata.JSON.encode!(body), 73)
  end

  defp oversized_mcp_response(conn, id) do
    chunked_json(conn, %{
      "jsonrpc" => "2.0",
      "id" => id,
      "result" => %{"tools" => [%{"name" => String.duplicate("t", 5_000)}]}
    })
  end

  defp send_chunks(conn, "", _chunk_size), do: conn

  defp send_chunks(conn, body, chunk_size) do
    size = min(byte_size(body), chunk_size)
    <<chunk::binary-size(size), rest::binary>> = body

    case safe_chunk(conn, chunk) do
      {:ok, conn} -> send_chunks(conn, rest, chunk_size)
      {:error, _closed} -> conn
    end
  end

  defp send_slow_chunks(conn, "", _chunk_size, _delay_ms), do: conn

  defp send_slow_chunks(conn, body, chunk_size, delay_ms) do
    Process.sleep(delay_ms)
    size = min(byte_size(body), chunk_size)
    <<chunk::binary-size(size), rest::binary>> = body

    case safe_chunk(conn, chunk) do
      {:ok, conn} -> send_slow_chunks(conn, rest, chunk_size, delay_ms)
      {:error, _closed} -> conn
    end
  end

  defp safe_chunk(conn, chunk) do
    Plug.Conn.chunk(conn, chunk)
  catch
    :exit, _closed -> {:error, :closed}
  end

  defp expect_empty_mcp(bypass) do
    Gaoxy.Test.expect(bypass, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      case Formata.JSON.decode!(body)["method"] do
        "initialize" ->
          conn
          |> Plug.Conn.put_resp_header("mcp-session-id", "empty-session")
          |> json(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "result" => %{"protocolVersion" => "2025-03-26"}
          })

        "notifications/initialized" ->
          Plug.Conn.send_resp(conn, 202, "")

        "tools/list" ->
          json(conn, %{"jsonrpc" => "2.0", "id" => 2, "result" => %{"tools" => []}})
      end
    end)
  end

  defp sha256(bytes),
    do: bytes |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)
end
