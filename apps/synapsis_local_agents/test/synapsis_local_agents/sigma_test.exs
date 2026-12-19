defmodule SynapsisLocalAgents.SigmaTest do
  use ExUnit.Case, async: false

  alias Synapsis.LocalAgentConfigs
  alias SynapsisLocalAgents.{Event, Sigma}
  alias SynapsisLocalAgents.Test.SigmaHost

  @repository "/home/me/repo"

  setup do
    Synapsis.DataCase.clear_config_store(:local_agent)
    Synapsis.DataCase.clear_coord("coord/local_agents/threads/")
    on_exit(fn -> Synapsis.DataCase.clear_coord("coord/local_agents/threads/") end)
    Process.flag(:trap_exit, true)
    :ok
  end

  defp replies(method, params) do
    case method do
      "thread/start" ->
        {:ok, %{"thread_id" => "th-1", "thread" => %{"messages" => []}}}

      "thread/resume" ->
        {:ok, %{"thread_id" => params["thread_id"], "thread" => %{}}}

      "turn/start" ->
        {:ok, %{"thread_id" => params["thread_id"], "turn_id" => "tu-1", "status" => "running"}}

      "turn/interrupt" ->
        {:ok, Map.put(params, "status", "requested")}

      "thread/read" ->
        {:ok, %{"thread_id" => params["thread_id"], "thread" => history()}}
    end
  end

  defp history do
    %{
      "messages" => [
        %{"id" => "m1", "role" => "user", "text" => "hello"},
        %{"id" => "m2", "role" => "assistant", "text" => "hi", "tools" => ["read"]},
        %{"id" => "m3", "role" => "assistant", "text" => ""}
      ],
      "messages_truncated" => false
    }
  end

  defp sigma(url) do
    {:ok, config} =
      LocalAgentConfigs.create(%{name: "Sigma", kind: "sigma", url: url, repository: @repository})

    config
  end

  defp connected(replies \\ &replies/2) do
    {:ok, token} = LocalAgentConfigs.rotate_token(sigma("ws://127.0.0.1:1/app-server").id)
    {listener, url} = SigmaHost.start(token, replies)
    [config] = LocalAgentConfigs.list()
    {:ok, config} = LocalAgentConfigs.update(config, %{url: url})

    {:ok, pid} = Sigma.start_link(config, self())
    assert_receive {:host_socket, socket}, 2_000
    assert_receive {:local_agent_event, %Event{type: :status, data: %{state: :running}}}, 2_000
    %{pid: pid, socket: socket, config: config, listener: listener}
  end

  test "connects with the agent token and stops when it is rejected" do
    %{pid: pid} = connected()
    assert Process.alive?(pid)

    config = sigma("ws://127.0.0.1:1/app-server")
    {:ok, token} = LocalAgentConfigs.rotate_token(config.id)
    {_listener, url} = SigmaHost.start(token <> "-other", &replies/2)
    {:ok, config} = LocalAgentConfigs.update(config, %{url: url})

    {:ok, pid} = Sigma.start_link(config, self())
    assert_receive {:EXIT, ^pid, {:sigma_connect_failed, "unauthorized"}}, 5_000
  end

  test "a thread is started in the configured repository and listed", %{} do
    %{pid: pid, config: config} = connected()

    assert {:ok, %{id: "th-1"}} = Sigma.start_thread(pid)

    assert_receive {:host_request, "thread/start",
                    %{"metadata" => %{"repository" => @repository}}, %{"command_id" => _}, _}

    assert {:ok, [%{id: "th-1"}]} = Sigma.list_threads(pid)
    assert {:ok, [%{id: "th-1"}]} = Synapsis.LocalAgentThreads.list(config.id, 10)
  end

  test "thread history becomes one turn of user and agent items" do
    %{pid: pid} = connected()

    assert {:ok, %{id: "th-1", turns: [%{items: items}]}} = Sigma.read_thread(pid, "th-1")

    assert [
             %{id: "m1", role: :user, text: "hello"},
             %{id: "m2", role: :agent, text: "hi\n\n(tools: read)"}
           ] = items
  end

  test "recovery reads the original stream even when the client already saw its events" do
    ids = %{"thread_id" => "th-1", "turn_id" => "tu-1"}
    message = %{"type" => "message", "role" => "assistant", "content" => "Result"}

    events = [
      SigmaHost.notification("turn/started", ids, {"tu-1", 1}),
      SigmaHost.notification(
        "item/completed",
        Map.merge(ids, %{"item_id" => "i", "item" => message}),
        {"tu-1", 2}
      ),
      SigmaHost.notification("turn/completed", Map.put(ids, "status", "completed"), {"tu-1", 3})
    ]

    %{pid: pid} =
      connected(fn
        "stream/resume", %{"stream_id" => "tu-1", "cursor" => 0} ->
          {:ok, %{"stream_id" => "tu-1", "events" => events, "cursor" => 3}}

        "thread/resume", _ ->
          {:ok, %{"thread_id" => "th-1", "thread" => history()}}

        method, params ->
          replies(method, params)
      end)

    for _ <- 1..2 do
      assert {:ok, %{status: "completed", text: "Result"}} =
               Sigma.recover_turn(pid, "th-1", "tu-1")
    end

    assert_receive {:local_agent_event, %Event{type: :turn_completed}}
    refute_receive {:local_agent_event, %Event{type: :turn_completed}}
    refute_receive {:host_request, "turn/start", _, _, _}
  end

  test "recovery requires exact replay evidence, never the synthetic history turn" do
    %{pid: pid} =
      connected(fn
        "thread/resume", _ ->
          {:ok, %{"thread_id" => "th-1", "thread" => history()}}

        "stream/resume", %{"stream_id" => "expired"} ->
          {:error, SamgitaProtocol.Error.new("replay_gap")}

        "stream/resume", %{"stream_id" => id} ->
          wrong = %{"thread_id" => "other", "turn_id" => id, "status" => "completed"}
          event = SigmaHost.notification("turn/completed", wrong, {id, 1})
          {:ok, %{"stream_id" => id, "events" => [event], "cursor" => 1}}
      end)

    assert {:error, :unconfirmed} = Sigma.recover_turn(pid, "th-1", "expired")
    assert {:error, :unconfirmed} = Sigma.recover_turn(pid, "th-1", "wrong-thread")
    assert {:error, :unconfirmed} = Sigma.recover_turn(pid, "other", "tu-1")
    refute_receive {:host_request, "turn/start", _, _, _}
  end

  test "a replay behind the observed stream cursor cannot prove the turn is still running" do
    %{pid: pid} =
      connected(fn
        "thread/resume", _ ->
          active = %{"stream_id" => "tu-1", "cursor" => 2}
          {:ok, %{"thread_id" => "th-1", "thread" => %{"active_stream" => active}}}

        "stream/resume", _ ->
          {:ok, %{"stream_id" => "tu-1", "events" => [], "cursor" => 0}}
      end)

    assert {:error, :unconfirmed} = Sigma.recover_turn(pid, "th-1", "tu-1")
    refute_receive {:host_request, "turn/start", _, _, _}
  end

  test "recovered active stream remains followed after another disconnect" do
    stream = %{"stream_id" => "tu-1", "cursor" => 0}

    %{pid: pid, socket: socket} =
      connected(fn
        "thread/resume", _ ->
          {:ok, %{"thread_id" => "th-1", "thread" => %{"active_stream" => stream}}}

        "stream/resume", ^stream ->
          {:ok, Map.put(stream, "events", [])}
      end)

    assert {:ok, %{status: "running"}} = Sigma.recover_turn(pid, "th-1", "tu-1")
    send(socket, :protocol_close)
    assert_receive {:host_socket, socket2}, 2_000
    assert_receive {:host_request, "stream/resume", ^stream, _, ^socket2}, 2_000
    refute_receive {:host_request, "turn/start", _, _, _}
  end

  test "turns and streamed items become domain events", %{} do
    %{pid: pid, socket: socket} = connected()

    assert {:ok, %{turn_id: "tu-1"}} = Sigma.start_turn(pid, "th-1", "do it")

    assert_receive {:host_request, "turn/start",
                    %{"input" => [%{"type" => "text", "text" => "do it"}]}, _, _}

    ids = %{"thread_id" => "th-1", "turn_id" => "tu-1"}

    for {message, cursor} <-
          Enum.with_index(
            [
              SigmaHost.notification("turn/started", ids),
              SigmaHost.notification(
                "item/delta",
                Map.merge(ids, %{"item_id" => "m9", "delta" => "Hel"})
              ),
              SigmaHost.notification(
                "item/completed",
                Map.merge(ids, %{
                  "item_id" => "m9",
                  "item" => %{
                    "type" => "message",
                    "role" => "assistant",
                    "content" => [%{"type" => "text", "text" => "Hello"}]
                  }
                })
              ),
              SigmaHost.notification(
                "item/completed",
                Map.merge(ids, %{
                  "item_id" => "c1",
                  "item" => %{"type" => "tool", "name" => "bash"}
                })
              ),
              SigmaHost.notification("turn/completed", Map.put(ids, "status", "interrupted"))
            ],
            1
          ),
        do:
          send(
            socket,
            {:protocol_notification,
             Map.merge(message, %{"stream_id" => "tu-1", "cursor" => cursor})}
          )

    assert_receive {:local_agent_event,
                    %Event{type: :turn_started, thread_id: "th-1", turn_id: "tu-1"}}

    assert_receive {:local_agent_event,
                    %Event{type: :item_delta, item_id: "m9", data: %{delta: "Hel"}}}

    assert_receive {:local_agent_event,
                    %Event{
                      type: :item_completed,
                      item_id: "m9",
                      data: %{item: %{type: "agentMessage", text: "Hello"}}
                    }}

    assert_receive {:local_agent_event,
                    %Event{type: :item_completed, data: %{item: %{type: "tool", text: "bash"}}}}

    assert_receive {:local_agent_event,
                    %Event{type: :turn_completed, data: %{status: "interrupted"}}}

    assert :ok = Sigma.interrupt_turn(pid, "th-1", "tu-1")
  end

  test "a closed connection is reconnected, followed threads resumed and the request retried" do
    %{pid: pid, socket: socket} = connected()
    assert {:ok, %{id: "th-1"}} = Sigma.resume_thread(pid, "th-1")
    assert_receive {:host_request, "thread/resume", _, _, ^socket}

    ref = Process.monitor(socket)
    send(socket, :protocol_close)
    assert_receive {:DOWN, ^ref, :process, ^socket, _}, 2_000

    assert {:ok, %{turn_id: "tu-1"}} = Sigma.start_turn(pid, "th-1", "again")
    assert_receive {:host_socket, socket2}, 2_000
    assert_receive {:host_request, "turn/start", _, _, ^socket2}, 2_000
    assert_receive {:host_request, "thread/resume", %{"thread_id" => "th-1"}, _, ^socket2}, 2_000
    assert Process.alive?(pid)
  end

  test "an idle disconnect reconnects and resumes followed threads without another request" do
    %{pid: pid, socket: socket} = connected()
    assert {:ok, %{id: "th-1"}} = Sigma.resume_thread(pid, "th-1")
    assert_receive {:host_request, "thread/resume", _, _, ^socket}

    ref = Process.monitor(socket)
    send(socket, :protocol_close)
    assert_receive {:DOWN, ^ref, :process, ^socket, _}, 2_000

    assert_receive {:host_socket, socket2}, 2_000
    assert_receive {:local_agent_event, %Event{type: :status, data: %{state: :running}}}, 2_000
    assert_receive {:host_request, "thread/resume", %{"thread_id" => "th-1"}, _, ^socket2}, 2_000

    send(
      socket2,
      {:protocol_notification,
       SigmaHost.notification("turn/started", %{"thread_id" => "th-1", "turn_id" => "tu-2"})}
    )

    assert_receive {:local_agent_event,
                    %Event{type: :turn_started, thread_id: "th-1", turn_id: "tu-2"}},
                   2_000

    send(pid, {:connection_lost, 0})
    send(pid, {:samgita_protocol, self(), :disconnected})
    assert %{generation: 1} = :sys.get_state(pid)
    refute_receive {:host_socket, _}, 100
  end

  test "recovery replays missed stream completion from the last processed cursor" do
    ids = %{"thread_id" => "th-1", "turn_id" => "tu-1"}

    events = [
      SigmaHost.notification(
        "item/completed",
        Map.merge(ids, %{
          "item_id" => "m9",
          "item" => %{"type" => "message", "role" => "assistant", "content" => "Done"}
        }),
        {"tu-1", 2}
      ),
      SigmaHost.notification("turn/completed", Map.put(ids, "status", "completed"), {"tu-1", 3})
    ]

    %{pid: pid, socket: socket} =
      connected(fn
        "stream/resume", %{"stream_id" => "tu-1", "cursor" => 1} ->
          {:ok, %{"stream_id" => "tu-1", "cursor" => 3, "events" => events}}

        method, params ->
          replies(method, params)
      end)

    assert {:ok, %{id: "th-1"}} = Sigma.resume_thread(pid, "th-1")
    assert_receive {:host_request, "thread/resume", _, _, ^socket}

    send(
      socket,
      {:protocol_notification, SigmaHost.notification("turn/started", ids, {"tu-1", 1})}
    )

    assert_receive {:local_agent_event, %Event{type: :turn_started, turn_id: "tu-1"}}, 2_000
    assert %{active_turns: %{"th-1" => "tu-1"}} = :sys.get_state(pid)

    send(socket, :protocol_close)
    assert_receive {:host_socket, socket2}, 2_000

    assert_receive {:host_request, "stream/resume", %{"stream_id" => "tu-1", "cursor" => 1}, _,
                    ^socket2},
                   2_000

    assert_receive {:local_agent_event,
                    %Event{
                      type: :item_completed,
                      item_id: "m9",
                      data: %{item: %{type: "agentMessage", text: "Done"}}
                    }},
                   2_000

    assert_receive {:local_agent_event,
                    %Event{type: :turn_completed, turn_id: "tu-1", data: %{status: "completed"}}},
                   2_000

    assert %{active_turns: active_turns} = :sys.get_state(pid)
    assert active_turns == %{}
    refute_receive {:host_request, "turn/start", _, _, _}, 100
  end

  test "a mutation whose reply was lost is not replayed during automatic recovery" do
    %{pid: pid, socket: socket} =
      connected(fn
        "turn/start", _params ->
          receive do
            :release ->
              {:ok, %{"thread_id" => "th-1", "turn_id" => "tu-1", "status" => "running"}}
          after
            5_000 -> {:error, SamgitaProtocol.Error.new("timeout")}
          end

        method, params ->
          replies(method, params)
      end)

    test = self()
    spawn(fn -> send(test, {:turn_result, Sigma.start_turn(pid, "th-1", "once")}) end)
    assert_receive {:host_request, "turn/start", _, %{"command_id" => _}, ^socket}, 2_000
    Process.exit(socket, :kill)

    assert_receive {:turn_result, {:error, %{code: "ambiguous_disconnect"}}}, 2_000
    assert_receive {:host_socket, _socket2}, 2_000
    assert %{generation: 1} = :sys.get_state(pid)
    refute_receive {:host_request, "turn/start", _, _, _}, 100
    assert Process.alive?(pid)
  end

  test "a turn acknowledged just before disconnect resumes even before its first event" do
    ids = %{"thread_id" => "th-1", "turn_id" => "tu-1"}

    events = [
      SigmaHost.notification("turn/started", ids, {"tu-1", 1}),
      SigmaHost.notification("turn/completed", Map.put(ids, "status", "completed"), {"tu-1", 2})
    ]

    %{pid: pid, socket: socket} =
      connected(fn
        "stream/resume", %{"stream_id" => "tu-1", "cursor" => 0} ->
          {:ok, %{"stream_id" => "tu-1", "cursor" => 2, "events" => events}}

        method, params ->
          replies(method, params)
      end)

    assert {:ok, _} = Sigma.resume_thread(pid, "th-1")
    assert {:ok, %{turn_id: "tu-1"}} = Sigma.start_turn(pid, "th-1", "once")
    assert_receive {:host_request, "turn/start", _, _, ^socket}
    send(socket, :protocol_close)
    assert_receive {:host_socket, next}, 2_000
    assert_receive {:host_request, "stream/resume", %{"cursor" => 0}, _, ^next}, 2_000
    assert_receive {:local_agent_event, %Event{type: :turn_started, turn_id: "tu-1"}}, 2_000
    assert_receive {:local_agent_event, %Event{type: :turn_completed, turn_id: "tu-1"}}, 2_000
    send(next, :protocol_close)
    assert_receive {:host_socket, last}, 2_000
    assert_receive {:host_request, "thread/resume", _, _, ^last}, 2_000
    refute_receive {:host_request, "stream/resume", _, _, ^last}, 100
    refute_receive {:host_request, "turn/start", _, _, _}, 100
  end

  test "a replay gap leaves the turn unresolved instead of reporting success" do
    %{pid: pid, socket: socket} =
      connected(fn
        "stream/resume", _params ->
          {:error, SamgitaProtocol.Error.new("replay_gap")}

        method, params ->
          replies(method, params)
      end)

    assert {:ok, %{id: "th-1"}} = Sigma.resume_thread(pid, "th-1")
    assert_receive {:host_request, "thread/resume", _, _, ^socket}

    send(
      socket,
      {:protocol_notification,
       SigmaHost.notification(
         "turn/started",
         %{"thread_id" => "th-1", "turn_id" => "tu-1"},
         {"tu-1", 1}
       )}
    )

    assert_receive {:local_agent_event, %Event{type: :turn_started, turn_id: "tu-1"}}, 2_000
    assert %{active_turns: %{"th-1" => "tu-1"}} = :sys.get_state(pid)

    send(socket, :protocol_close)
    assert_receive {:host_socket, socket2}, 2_000
    assert_receive {:host_request, "stream/resume", _, _, ^socket2}, 2_000

    assert_receive {:local_agent_event,
                    %Event{
                      type: :turn_recovery_required,
                      thread_id: "th-1",
                      turn_id: "tu-1",
                      data: %{reason: "replay_gap"}
                    }},
                   2_000

    refute_receive {:local_agent_event, %Event{type: :turn_completed}}, 100
    assert %{active_turns: %{"th-1" => "tu-1"}} = :sys.get_state(pid)
    assert {:error, :thread_resume_required} = Sigma.start_turn(pid, "th-1", "blocked")
    refute_receive {:host_request, "turn/start", _, _, _}, 100
    completed = %{"thread_id" => "th-1", "turn_id" => "tu-1", "status" => "completed"}

    send(
      socket2,
      {:protocol_notification, SigmaHost.notification("turn/completed", completed, {"tu-1", 2})}
    )

    assert_receive {:local_agent_event, %Event{type: :turn_completed, turn_id: "tu-1"}}, 2_000
    assert {:ok, _} = Sigma.start_turn(pid, "th-1", "next")
    assert_receive {:host_request, "turn/start", _, _, ^socket2}, 2_000
    assert Process.alive?(pid)
  end

  test "an unreachable Sigma stops the adapter without another request" do
    %{pid: pid, socket: socket, listener: listener} = connected()

    ref = Process.monitor(socket)
    Supervisor.stop(listener)
    assert_receive {:DOWN, ^ref, :process, ^socket, _}, 2_000

    assert_receive {:EXIT, ^pid, {:sigma_disconnected, _}}, 15_000
  end

  test "stop disconnects normally" do
    %{pid: pid, socket: socket} = connected()
    ref = Process.monitor(socket)

    assert :ok = Sigma.stop(pid)
    assert_receive {:EXIT, ^pid, :normal}, 2_000
    assert_receive {:DOWN, ^ref, :process, ^socket, _}, 2_000
  end

  test "a new turn waits for its thread subscription when two threads reconnect" do
    counter = start_supervised!({Agent, fn -> 0 end})

    %{pid: pid, socket: socket} =
      connected(fn
        "thread/resume" = method, params ->
          if Agent.get_and_update(counter, &{&1, &1 + 1}) == 2 do
            receive do
              :continue_resume -> :ok
            after
              3_000 -> raise "resume fixture was not released"
            end
          end

          replies(method, params)

        method, params ->
          replies(method, params)
      end)

    for id <- ["th-1", "th-2"] do
      assert {:ok, _} = Sigma.resume_thread(pid, id)
      assert_receive {:host_request, "thread/resume", _, _, ^socket}
    end

    send(socket, :protocol_close)
    assert_receive {:host_socket, next}, 2_000
    assert_receive {:host_request, "thread/resume", %{"thread_id" => first}, _, ^next}, 2_000
    other = if first == "th-1", do: "th-2", else: "th-1"
    task = Task.async(fn -> Sigma.start_turn(pid, other, "after reconnect") end)
    assert Task.yield(task, 100) == nil
    send(next, :continue_resume)
    assert_receive {:host_request, method, %{"thread_id" => ^other}, _, ^next}, 2_000
    assert method == "thread/resume"
    assert_receive {:host_request, "turn/start", %{"thread_id" => ^other}, _, ^next}, 2_000
    assert {:ok, %{turn_id: "tu-1"}} = Task.await(task, 2_000)
  end

  test "a start acknowledgement processed after reconnect still resumes the admitted turn" do
    completed = %{"thread_id" => "th-1", "turn_id" => "tu-1", "status" => "completed"}
    event = SigmaHost.notification("turn/completed", completed, {"tu-1", 1})

    %{pid: pid, socket: socket} =
      connected(fn
        "turn/start" = method, params ->
          receive do
            :ack -> replies(method, params)
          after
            3_000 -> raise "turn fixture was not released"
          end

        "stream/resume", %{"stream_id" => "tu-1", "cursor" => 0} ->
          {:ok, %{"stream_id" => "tu-1", "cursor" => 1, "events" => [event]}}

        method, params ->
          replies(method, params)
      end)

    assert {:ok, _} = Sigma.resume_thread(pid, "th-1")
    assert_receive {:host_request, "thread/resume", _, _, ^socket}
    task = Task.async(fn -> Sigma.start_turn(pid, "th-1", "only once") end)
    assert_receive {:host_request, "turn/start", _, _, ^socket}, 2_000
    true = :erlang.suspend_process(task.pid)

    try do
      send(socket, :ack)
      send(socket, :protocol_close)
      assert_receive {:host_socket, next}, 2_000
      assert_receive {:host_request, "thread/resume", _, _, ^next}, 2_000
    after
      :erlang.resume_process(task.pid)
    end

    assert {:ok, %{turn_id: "tu-1"}} = Task.await(task, 2_000)
    assert_receive {:host_request, "stream/resume", %{"cursor" => 0}, _, _}, 2_000
    assert_receive {:local_agent_event, %Event{type: :turn_completed, turn_id: "tu-1"}}, 2_000
    refute_receive {:host_request, "turn/start", _, _, _}, 100
  end
end
