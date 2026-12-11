defmodule SynapsisSamgita.ExecutionReceiptsTest do
  use ExUnit.Case, async: true

  alias SynapsisSamgita.Execution.Receipts
  alias SynapsisSamgita.Test.SamgitaStub

  setup do
    server = Gaoxy.Test.open()

    conn = %{
      base_url: String.trim_trailing(Gaoxy.Test.url(server), "/"),
      credential: "test",
      connection_id: "current",
      agent_id: "worker"
    }

    entry = %{
      "phase" => "recovery_required",
      "recovery_from" => "claim_requested",
      "task_id" => "task",
      "project_id" => "project",
      "commands" => %{"claim" => "operation"}
    }

    event = %{
      "type" => "attempt.claimed",
      "actor" => "agent:worker",
      "resource_type" => "attempt",
      "resource_id" => "original",
      "command_id" => "operation",
      "project_id" => "project",
      "data" => %{"task_id" => "task"}
    }

    %{server: server, conn: conn, entry: entry, event: event}
  end

  test "a lost claim is identified by its committed event on a later page", c do
    Gaoxy.Test.stub(c.server, "GET", "/api/agent/projects/project/events", fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      events =
        case conn.query_params["after"] do
          "0" ->
            Enum.map(1..100, &Map.merge(c.event, %{"sequence" => &1, "actor" => "agent:other"}))

          "100" ->
            [Map.put(c.event, "sequence", 101)]
        end

      SamgitaStub.json(conn, 200, %{"data" => events})
    end)

    assert %{operation: "claim", status: :observed, attempt_id: "original"} =
             Receipts.observe(c.conn, c.entry)
  end

  test "nearby events and a different Attempt cannot resolve an uncertain report", c do
    entry =
      Map.merge(c.entry, %{
        "recovery_from" => "report_requested",
        "attempt_id" => "original",
        "commands" => %{"report" => "operation"}
      })

    report = Map.put(c.event, "type", "attempt.reported")

    events = [
      c.event,
      Map.put(report, "project_id", "other"),
      Map.put(report, "resource_id", "other"),
      Map.put(report, "command_id", "other"),
      put_in(report, ["data", "task_id"], "other")
    ]

    Gaoxy.Test.expect_once(c.server, "GET", "/api/agent/projects/project/events", fn conn ->
      SamgitaStub.json(conn, 200, %{"data" => events})
    end)

    assert %{operation: "report", status: :unconfirmed} = Receipts.observe(c.conn, entry)
    assert nil == Receipts.observe(c.conn, %{entry | "recovery_from" => "running"})
  end
end
