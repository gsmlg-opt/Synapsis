defmodule SynapsisServer.SessionControllerTest do
  use SynapsisServer.ConnCase

  alias Concord.Turso, as: KV
  alias Synapsis.Session.{Store, Titles}

  describe "POST /api/sessions" do
    test "creates a session", %{conn: conn} do
      conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      assert %{"data" => %{"id" => id, "status" => "idle"}} = json_response(conn, 201)
      assert is_binary(id)
    end
  end

  describe "GET /api/sessions" do
    test "lists sessions", %{conn: conn} do
      path = "/tmp/test_ctrl_list_#{:rand.uniform(100_000)}"

      post(conn, "/api/sessions", %{
        project_path: path,
        provider: "anthropic",
        model: "claude-sonnet-4-20250514"
      })

      conn = get(conn, "/api/sessions", %{project_path: path})
      assert %{"data" => sessions} = json_response(conn, 200)
      assert is_list(sessions)
    end

    test "projects official titles for current and ID-free metadata", %{conn: conn} do
      agent = "title-index-#{Ecto.UUID.generate()}"
      current_id = Ecto.UUID.generate()
      legacy_id = Ecto.UUID.generate()
      other_id = Ecto.UUID.generate()
      now = DateTime.utc_now()

      assert :ok =
               Store.put_meta(current_id, %{
                 id: current_id,
                 agent: agent,
                 title: "Current raw",
                 updated_at: now
               })

      assert :ok =
               Store.put_meta(legacy_id, %{agent: agent, title: "Legacy raw", updated_at: now})

      assert :ok =
               Store.put_meta(other_id, %{agent: "other-#{agent}", title: "Other legacy"})

      on_exit(fn ->
        for id <- [current_id, legacy_id, other_id], do: Store.delete_session(id)
      end)

      assert {:ok, _} = Titles.manual(current_id, "Current official")
      assert {:ok, _} = Titles.manual(legacy_id, "Legacy official")

      assert %{"data" => filtered} =
               conn |> get("/api/sessions", %{agent: agent}) |> json_response(200)

      expected = %{current_id => "Current official", legacy_id => "Legacy official"}
      assert Map.new(filtered, &{&1["id"], &1["title"]}) == expected

      assert %{"data" => recent} = conn |> get("/api/sessions") |> json_response(200)

      assert recent |> Map.new(&{&1["id"], &1["title"]}) |> Map.take(Map.keys(expected)) ==
               expected
    end

    test "a stored sidecar error is reported for its agent and isolated from other lists", %{
      conn: conn
    } do
      id = Ecto.UUID.generate()
      agent = "broken-title-#{id}"
      assert :ok = Store.put_meta(id, %{agent: agent, title: "Stale"})
      assert :ok = Store.put_value(id, "title", :unreadable)
      on_exit(fn -> Store.delete_session(id) end)

      assert %{"data" => []} =
               conn |> get("/api/sessions", %{agent: "other-#{id}"}) |> json_response(200)

      assert %{"error" => _} = conn |> get("/api/sessions", %{agent: agent}) |> json_response(503)
      assert %{"error" => _} = conn |> get("/api/sessions") |> json_response(503)
    end
  end

  describe "GET /api/sessions/:id" do
    test "shows a session", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_show_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => id}} = json_response(create_conn, 201)

      conn = get(conn, "/api/sessions/#{id}")
      assert %{"data" => %{"id" => ^id}} = json_response(conn, 200)
    end

    test "preserves rich tool-result projections in message history", %{conn: conn} do
      projection = rich_projection()

      part = %Synapsis.Part.ToolResult{
        tool_use_id: "rich-call",
        content: "before\nafter",
        is_error: false,
        projection: projection
      }

      {session_id, message} = append_history(part)
      response = conn |> get("/api/sessions/#{session_id}") |> json_response(200)

      assert [%{"id" => id, "parts" => [serialized]}] = response["data"]["messages"]
      assert id == message.id

      assert serialized == %{
               "type" => "tool_result",
               "tool_use_id" => "rich-call",
               "content" => "before\nafter",
               "is_error" => false,
               "projection" => projection
             }
    end

    test "preserves projected errors and their legacy identity in message history", %{conn: conn} do
      projection = %{
        "version" => 1,
        "result" => %{
          "is_error" => true,
          "error" => %{
            "class" => "execution_failure",
            "message" => "Public failure",
            "details" => %{"retryable" => false, "completed" => 2}
          }
        }
      }

      part = %Synapsis.Part.ToolResult{
        tool_use_id: "error-call",
        content: "Public failure",
        is_error: true,
        projection: projection
      }

      {session_id, _message} = append_history(part)
      response = conn |> get("/api/sessions/#{session_id}") |> json_response(200)

      assert [%{"parts" => [serialized]}] = response["data"]["messages"]

      assert serialized == %{
               "type" => "tool_result",
               "tool_use_id" => "error-call",
               "content" => "Public failure",
               "is_error" => true,
               "projection" => projection
             }
    end

    test "omits nil projections from legacy message history", %{conn: conn} do
      part = %Synapsis.Part.ToolResult{
        tool_use_id: "legacy-call",
        content: "legacy output",
        is_error: false,
        projection: nil
      }

      {session_id, _message} = append_history(part)
      response = conn |> get("/api/sessions/#{session_id}") |> json_response(200)

      assert [%{"parts" => [serialized]}] = response["data"]["messages"]
      refute Map.has_key?(serialized, "projection")

      assert serialized == %{
               "type" => "tool_result",
               "tool_use_id" => "legacy-call",
               "content" => "legacy output",
               "is_error" => false
             }
    end

    test "returns 404 for missing session", %{conn: conn} do
      conn = get(conn, "/api/sessions/#{Ecto.UUID.generate()}")
      assert json_response(conn, 404)
    end

    test "shows the current runtime failure without exposing error internals", %{conn: conn} do
      {:ok, session} = Synapsis.Sessions.create("main", %{provider: "anthropic", model: "test"})
      assert :ok = Synapsis.Sessions.ensure_running(session.id)
      [{pid, _}] = Registry.lookup(Synapsis.Session.Registry, session.id)
      reason = "Selected tools unavailable or deferred: unavailable-session-tool"

      :ok = await_worker_idle(pid)

      :sys.replace_state(pid, fn {:idle, data} ->
        {:idle,
         %{
           data
           | runtime_history_error:
               Backplane.AgentRuntime.Error.new(:unsupported_capability, reason,
                 details: %{secret: "private diagnostic details"}
               )
         }}
      end)

      response = conn |> get("/api/sessions/#{session.id}") |> json_response(200)
      assert %{"data" => %{"live_status" => "error", "error" => ^reason}} = response
      refute Formata.JSON.encode!(response) =~ "private diagnostic details"
    end
  end

  describe "DELETE /api/sessions/:id" do
    test "deletes a session", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_del_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => id}} = json_response(create_conn, 201)

      conn = delete(conn, "/api/sessions/#{id}")
      assert response(conn, 204)

      conn = get(conn, "/api/sessions/#{id}")
      assert json_response(conn, 404)
    end

    test "deletes sessions that span multiple Concord delete batches", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_large_del_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => id}} = json_response(create_conn, 201)

      values =
        for n <- 1..501 do
          {Store.value_key(id, "bulk/#{n}"), %{n: n}}
        end

      for chunk <- Enum.chunk_every(values, 500) do
        assert {:ok, _results} = KV.put_many(chunk)
      end

      conn = delete(conn, "/api/sessions/#{id}")
      assert response(conn, 204)

      conn = get(conn, "/api/sessions/#{id}")
      assert json_response(conn, 404)

      assert {:ok, []} = KV.prefix_scan(Store.session_prefix(id))
    end

    test "returns 404 for unknown session", %{conn: conn} do
      conn = delete(conn, "/api/sessions/#{Ecto.UUID.generate()}")
      assert json_response(conn, 404)
    end
  end

  describe "POST /api/sessions/:id/messages" do
    test "returns 400 when content is missing", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_msg_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => id}} = json_response(create_conn, 201)

      conn = post(conn, "/api/sessions/#{id}/messages", %{})
      assert %{"error" => "content is required"} = json_response(conn, 400)
    end
  end

  describe "POST /api/sessions/:id/steer" do
    test "returns 400 when content is missing", %{conn: conn} do
      id = Ecto.UUID.generate()

      conn = post(conn, "/api/sessions/#{id}/steer", %{})
      assert %{"error" => "content is required"} = json_response(conn, 400)
    end

    test "returns 400 when content is not a string", %{conn: conn} do
      id = Ecto.UUID.generate()

      conn = post(conn, "/api/sessions/#{id}/steer", %{content: 123})
      assert %{"error" => "content must be a string"} = json_response(conn, 400)
    end

    test "returns 413 when content is too large", %{conn: conn} do
      id = Ecto.UUID.generate()
      content = String.duplicate("x", 256_001)

      conn = post(conn, "/api/sessions/#{id}/steer", %{content: content})
      assert %{"error" => "content too large"} = json_response(conn, 413)
    end
  end

  describe "POST /api/sessions/:id/compact" do
    test "returns ok status when session has no messages", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_compact_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => id}} = json_response(create_conn, 201)

      conn = post(conn, "/api/sessions/#{id}/compact", %{})
      assert %{"status" => "ok", "compacted" => false} = json_response(conn, 200)
    end
  end

  describe "POST /api/sessions/:id/fork" do
    test "creates a new forked session", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_fork_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => original_id}} = json_response(create_conn, 201)

      original_permission = Store.get_value(original_id, "permission")
      conn = post(conn, "/api/sessions/#{original_id}/fork", %{})
      assert %{"data" => %{"id" => forked_id}} = json_response(conn, 201)
      assert forked_id != original_id

      assert %{session_id: ^forked_id, tool_contract_version: 1} =
               Store.get_value(forked_id, "permission")

      assert Store.get_value(original_id, "permission") == original_permission
    end
  end

  test "returns 422 for unknown session id", %{conn: conn} do
    unknown_id = Ecto.UUID.generate()
    conn = post(conn, "/api/sessions/#{unknown_id}/fork", %{})
    assert json_response(conn, 422)["error"] != nil
  end

  describe "GET /api/sessions/:id/export" do
    test "returns 422 for unknown session", %{conn: conn} do
      conn = get(conn, "/api/sessions/#{Ecto.UUID.generate()}/export")
      assert json_response(conn, 422)["error"] != nil
    end

    test "exports session as JSON", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_export_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => id}} = json_response(create_conn, 201)

      conn = get(conn, "/api/sessions/#{id}/export")
      assert conn.status == 200
      assert get_resp_header(conn, "content-type") |> hd() =~ "application/json"
      body = conn.resp_body |> Formata.JSON.decode!()
      assert body["version"] == "1.0"
      assert is_map(body["session"])
      assert is_list(body["messages"])
    end
  end

  describe "POST /api/sessions/:id/compact (compacted: true)" do
    test "returns compacted: true when tokens exceed threshold", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_compact_t_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => id}} = json_response(create_conn, 201)
      {:ok, session} = Synapsis.Sessions.get(id)

      # 16 messages × 12k tokens each = 192k > 180k (90% of claude-sonnet 200k limit)
      for i <- 1..16 do
        (fn a -> Synapsis.Message.append(a.session_id, a) end).(%{
          session_id: session.id,
          role: if(rem(i, 2) == 0, do: "assistant", else: "user"),
          parts: [%Synapsis.Part.Text{content: "Message #{i}"}],
          token_count: 12_000
        })
      end

      assert %{"data" => %{"messages" => before}} =
               conn |> get("/api/sessions/#{id}") |> json_response(200)

      assert length(before) == 16

      assert %{"status" => "ok", "compacted" => true, "removed" => 6, "kept" => 10} =
               conn |> post("/api/sessions/#{id}/compact", %{}) |> json_response(200)

      assert %{"data" => %{"messages" => ^before}} =
               conn |> get("/api/sessions/#{id}") |> json_response(200)

      assert %{"messages" => exported} =
               conn |> get("/api/sessions/#{id}/export") |> json_response(200)

      assert Enum.map(exported, & &1["parts"]) == Enum.map(before, & &1["parts"])

      # A message within the summarized prefix remains addressable by its original ID.
      anchor = Enum.at(before, 2)["id"]

      assert %{"data" => %{"id" => branch}} =
               conn
               |> post("/api/sessions/#{id}/fork", %{at_message: anchor})
               |> json_response(201)

      assert %{"data" => %{"messages" => forked}} =
               conn |> get("/api/sessions/#{branch}") |> json_response(200)

      assert Enum.map(forked, & &1["parts"]) == Enum.map(Enum.take(before, 3), & &1["parts"])
      assert {:ok, {0, nil}} = Store.context_prefix(branch)
    end
  end

  describe "POST /api/sessions/:id/compact (error case)" do
    test "returns error for unknown session", %{conn: conn} do
      unknown_id = Ecto.UUID.generate()
      conn = post(conn, "/api/sessions/#{unknown_id}/compact", %{})
      # compact returns 422 with error message for unknown sessions
      response = json_response(conn, 422)
      assert is_binary(response["error"])
    end
  end

  describe "input validation" do
    test "ignores legacy project_path on create", %{conn: conn} do
      long_path = String.duplicate("a", 4097)
      conn = post(conn, "/api/sessions", %{project_path: long_path})
      assert %{"data" => %{"agent" => "main", "status" => "idle"}} = json_response(conn, 201)
    end

    test "ignores legacy project_path on index", %{conn: conn} do
      long_path = String.duplicate("a", 4097)
      conn = get(conn, "/api/sessions", %{project_path: long_path})
      assert %{"data" => sessions} = json_response(conn, 200)
      assert is_list(sessions)
    end

    test "rejects content exceeding 256KB", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_big_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => id}} = json_response(create_conn, 201)
      big_content = String.duplicate("x", 256_001)

      conn = post(conn, "/api/sessions/#{id}/messages", %{content: big_content})
      assert %{"error" => "content too large"} = json_response(conn, 413)
    end

    test "rejects more than 20 images", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_imgs_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => id}} = json_response(create_conn, 201)
      images = for i <- 1..21, do: "/tmp/img_#{i}.png"

      conn =
        post(conn, "/api/sessions/#{id}/messages", %{content: "describe", images: images})

      assert %{"error" => "too many images"} = json_response(conn, 400)
    end

    test "rejects non-string images", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_imgtype_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => id}} = json_response(create_conn, 201)

      conn =
        post(conn, "/api/sessions/#{id}/messages", %{content: "describe", images: [123]})

      assert %{"error" => "each image must be a file path string"} = json_response(conn, 400)
    end

    test "rejects non-string at_message in fork", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_fork_v_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => id}} = json_response(create_conn, 201)

      conn = post(conn, "/api/sessions/#{id}/fork", %{at_message: 123})
      assert %{"error" => "at_message must be a string"} = json_response(conn, 400)
    end
  end

  describe "POST /api/sessions/:id/messages with images" do
    test "accepts images list and returns ok", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_img_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => id}} = json_response(create_conn, 201)

      conn = post(conn, "/api/sessions/#{id}/messages", %{content: "describe this", images: []})
      assert %{"status" => "ok"} = json_response(conn, 200)
    end
  end

  describe "POST /api/sessions/:id/fork with at_message" do
    test "returns error for non-existent at_message", %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_fork_atm_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => original_id}} = json_response(create_conn, 201)
      fake_msg_id = Ecto.UUID.generate()

      conn =
        post(conn, "/api/sessions/#{original_id}/fork", %{at_message: fake_msg_id})

      assert %{"error" => _} = json_response(conn, 422)
    end
  end

  describe "GET /api/sessions/:id (serialize_part types)" do
    setup %{conn: conn} do
      create_conn =
        post(conn, "/api/sessions", %{
          project_path: "/tmp/test_ctrl_parts_#{:rand.uniform(100_000)}",
          provider: "anthropic",
          model: "claude-sonnet-4-20250514"
        })

      %{"data" => %{"id" => session_id}} = json_response(create_conn, 201)
      {:ok, session} = Synapsis.Sessions.get(session_id)
      %{session: session}
    end

    test "serializes ToolUse parts", %{conn: conn, session: session} do
      (fn a -> Synapsis.Message.append(a.session_id, a) end).(%{
        session_id: session.id,
        role: "assistant",
        parts: [
          %Synapsis.Part.ToolUse{
            tool: "bash",
            tool_use_id: "tool_abc_123",
            input: %{"command" => "ls"},
            status: "pending"
          }
        ],
        token_count: 10
      })

      conn = get(conn, "/api/sessions/#{session.id}")
      %{"data" => %{"messages" => messages}} = json_response(conn, 200)

      part = messages |> List.last() |> Map.get("parts") |> hd()
      assert part["type"] == "tool_use"
      assert part["tool"] == "bash"
      assert part["tool_use_id"] == "tool_abc_123"
      assert part["status"] == "pending"
    end

    test "serializes ToolResult parts", %{conn: conn, session: session} do
      (fn a -> Synapsis.Message.append(a.session_id, a) end).(%{
        session_id: session.id,
        role: "user",
        parts: [
          %Synapsis.Part.ToolResult{
            tool_use_id: "tool_abc_123",
            content: "files: a.txt b.txt",
            is_error: false
          }
        ],
        token_count: 10
      })

      conn = get(conn, "/api/sessions/#{session.id}")
      %{"data" => %{"messages" => messages}} = json_response(conn, 200)

      part = messages |> List.last() |> Map.get("parts") |> hd()
      assert part["type"] == "tool_result"
      assert part["tool_use_id"] == "tool_abc_123"
      assert part["content"] == "files: a.txt b.txt"
      assert part["is_error"] == false
    end

    test "serializes Reasoning parts", %{conn: conn, session: session} do
      (fn a -> Synapsis.Message.append(a.session_id, a) end).(%{
        session_id: session.id,
        role: "assistant",
        parts: [%Synapsis.Part.Reasoning{content: "Thinking step by step..."}],
        token_count: 5
      })

      conn = get(conn, "/api/sessions/#{session.id}")
      %{"data" => %{"messages" => messages}} = json_response(conn, 200)

      part = messages |> List.last() |> Map.get("parts") |> hd()
      assert part["type"] == "reasoning"
      assert part["content"] == "Thinking step by step..."
    end

    test "serializes File parts", %{conn: conn, session: session} do
      (fn a -> Synapsis.Message.append(a.session_id, a) end).(%{
        session_id: session.id,
        role: "assistant",
        parts: [%Synapsis.Part.File{path: "/tmp/hello.txt", content: "hello world"}],
        token_count: 5
      })

      conn = get(conn, "/api/sessions/#{session.id}")
      %{"data" => %{"messages" => messages}} = json_response(conn, 200)

      part = messages |> List.last() |> Map.get("parts") |> hd()
      assert part["type"] == "file"
      assert part["path"] == "/tmp/hello.txt"
      assert part["content"] == "hello world"
    end

    test "serializes Agent parts", %{conn: conn, session: session} do
      (fn a -> Synapsis.Message.append(a.session_id, a) end).(%{
        session_id: session.id,
        role: "assistant",
        parts: [%Synapsis.Part.Agent{agent: "build", message: "Starting build..."}],
        token_count: 5
      })

      conn = get(conn, "/api/sessions/#{session.id}")
      %{"data" => %{"messages" => messages}} = json_response(conn, 200)

      part = messages |> List.last() |> Map.get("parts") |> hd()
      assert part["type"] == "agent"
      assert part["agent"] == "build"
      assert part["message"] == "Starting build..."
    end

    test "serializes Image parts as Base64 JSON", %{
      conn: conn,
      session: session
    } do
      (fn a -> Synapsis.Message.append(a.session_id, a) end).(%{
        session_id: session.id,
        role: "user",
        parts: [%Synapsis.Part.Image{media_type: "image/png", data: "base64data"}],
        token_count: 5
      })

      conn = get(conn, "/api/sessions/#{session.id}")
      %{"data" => %{"messages" => messages}} = json_response(conn, 200)

      part = messages |> List.last() |> Map.get("parts") |> hd()

      assert part == %{
               "type" => "image",
               "media_type" => "image/png",
               "data" => "base64data"
             }
    end
  end

  defp append_history(part) do
    session = %Synapsis.Session{
      id: Ecto.UUID.generate(),
      provider: "transport-test",
      model: "test"
    }

    :ok = Store.put_meta(session.id, Synapsis.Session.to_meta(session))
    on_exit(fn -> Store.delete_session(session.id) end)
    {:ok, message} = Synapsis.Message.append(session.id, %{role: "assistant", parts: [part]})
    {session.id, message}
  end

  defp rich_projection do
    %{
      "version" => 1,
      "result" => %{
        "content" => [
          %{"type" => "text", "text" => "before"},
          %{
            "type" => "image",
            "data" => %{
              "source" => "base64",
              "media_type" => "image/png",
              "data" => "aW1hZ2U="
            }
          },
          %{"type" => "text", "text" => "after"}
        ],
        "is_error" => false,
        "structured" => %{"rows" => [%{"value" => 3}]},
        "artifacts" => [%{"uri" => "workspace://report", "name" => "report"}],
        "details" => %{"count" => 1},
        "progress" => %{"status" => "completed", "completed" => 1},
        "pagination" => %{"cursor" => "page-2", "truncated" => true},
        "metadata" => %{"opaque" => [nil, false, 4]}
      }
    }
  end

  # The Worker briefly reconciles its durable input queue after boot.
  defp await_worker_idle(pid, attempts \\ 200) do
    case :sys.get_state(pid) do
      {:idle, _data} ->
        :ok

      _busy when attempts > 0 ->
        Process.sleep(10)
        await_worker_idle(pid, attempts - 1)

      {state, _data} ->
        flunk("session worker stayed #{inspect(state)}")
    end
  end
end
