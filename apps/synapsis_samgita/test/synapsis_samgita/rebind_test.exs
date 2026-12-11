defmodule SynapsisSamgita.RebindTest do
  use ExUnit.Case, async: false

  alias Synapsis.Samgita.{Devices, Executions}
  alias SynapsisSamgita.{Events, Execution, Inbound}
  alias SynapsisSamgita.Test.{IngressHost, SamgitaStub}

  @agent Ecto.UUID.generate()
  @project Ecto.UUID.generate()
  @task Ecto.UUID.generate()
  @attempt Ecto.UUID.generate()
  @session Ecto.UUID.generate()
  @old_connection Ecto.UUID.generate()
  @connection Ecto.UUID.generate()
  @old_proof "synthetic-original-lease-proof"
  @new_proof "synthetic-rebound-lease-proof"
  @project_path "/api/agent/projects/#{@project}"
  @attempt_path "#{@project_path}/attempts/#{@attempt}"

  defmodule Host do
    def init(opts), do: opts

    def call(%{request_path: "/app-server"} = conn, opts), do: IngressHost.call(conn, opts)

    def call(conn, opts) do
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw != "", do: JSON.decode!(raw)

      send(
        opts[:test],
        {:request, self(), conn.method, conn.request_path, conn.req_headers, body}
      )

      receive do
        {:reply, status, response} ->
          SamgitaStub.json(conn, status, response)

        :lose_response ->
          # Close mid-response after the test has observed the full incoming command.
          conn = Plug.Conn.send_chunked(conn, 200)
          {:ok, conn} = Gaoxy.HTTP.abort(conn)
          conn
      after
        4_000 -> Plug.Conn.send_resp(conn, 504, "")
      end
    end
  end

  setup do
    listener =
      start_supervised!(
        {Gaoxy.HTTP, id: :rebind_host, plug: {Host, [test: self()]}, ip: {127, 0, 0, 1}, port: 0}
      )

    %{local: {:ok, {_, port}}} = Gaoxy.info(listener, :rebind_host)
    url = "http://127.0.0.1:#{port}"

    {:ok, %{"id" => id}} =
      Devices.select("agent", Ecto.UUID.generate(), "Rebind", "synapsis", url)

    on_exit(fn ->
      Synapsis.DataCase.clear_coord(
        "coord/samgita/executions/#{Base.url_encode64(id, padding: false)}/"
      )

      Inbound.disconnect(id)
      Synapsis.Config.Store.delete(:samgita, id)
    end)

    event = %{"project_ref" => @project, "task_ref" => @task, "event_id" => Ecto.UUID.generate()}
    {:ok, :new, entry} = Executions.enqueue(id, event)
    owner = Ecto.UUID.generate()
    {:ok, _} = Executions.start(entry["id"], owner)
    :ok = Executions.save_proof(entry["id"], @old_proof, owner)

    {:ok, _} =
      Executions.update_owned(entry["id"], owner, "running", %{
        "session_id" => @session,
        "attempt_id" => @attempt,
        "attempt_version" => 7,
        "connection_id" => @old_connection
      })

    {:ok, _} = Executions.revoke(entry["id"], "connection_changed")
    Events.subscribe_devices()
    {:ok, _} = Inbound.connect(id)
    assert_receive {:bootstrap, socket, %{"device_token" => token}}, 3_000
    send(socket, {:approve, %{"id" => @connection, "agent_id" => @agent, "generation" => 2}})
    assert_receive {:samgita_device_status, %{device_id: ^id, state: :connected}}, 3_000
    %{id: id, entry_id: entry["id"], token: token}
  end

  test "one explicit rebind persists the command before sending it, rotates proof and keeps execution stopped",
       ctx do
    first = Task.async(fn -> Execution.rebind(ctx.id, @project, @task) end)
    {request, command} = receive_rebind(ctx)
    assert {:error, _} = Execution.rebind(ctx.id, @project, @task)
    send(request, {:reply, 200, %{"data" => attempt_response()}})
    reply_proof(ctx)

    assert {:ok, entry} = Task.await(first)
    assert_confirmed(entry, command)
    assert {:ok, stored} = Executions.get(ctx.entry_id)
    assert {:ok, ciphertext} = Base.decode64(stored["proof_encrypted"])
    assert {:ok, @new_proof} = Synapsis.Encrypted.Binary.load(ciphertext)
    assert {:error, _} = Execution.rebind(ctx.id, @project, @task)
    refute_receive {:request, _, "POST", _, _, _}
  end

  test "a lost response stays uncertain until the exact rebound event and current proof are read",
       ctx do
    first = Task.async(fn -> Execution.rebind(ctx.id, @project, @task) end)
    {request, command} = receive_rebind(ctx)
    send(request, :lose_response)
    assert {:error, :rebind_uncertain} = Task.await(first)
    assert {:ok, %{"rebind" => %{"status" => "uncertain"}}} = Executions.get(ctx.entry_id)
    assert {:error, _} = Execution.rebind(ctx.id, @project, @task)

    event = rebound_event(command)

    for unrelated <- [
          Map.put(event, "actor", "agent:" <> Ecto.UUID.generate()),
          put_in(event, ["data", "task_id"], Ecto.UUID.generate())
        ] do
      checking = start_reconcile(ctx, unrelated)

      assert {:ok, %{execution: %{"rebind" => %{"status" => "uncertain"}}}} =
               Task.await(checking)
    end

    checking = start_reconcile(ctx, event)
    {proof_read, nil} = request(ctx, "GET", @attempt_path <> "/proof")
    other_proof = %{"attempt_id" => Ecto.UUID.generate(), "proof" => @new_proof}
    send(proof_read, {:reply, 200, %{"data" => other_proof}})

    assert {:ok, %{execution: %{"rebind" => %{"status" => "uncertain"}}}} =
             Task.await(checking)

    checking = start_reconcile(ctx, event)
    reply_proof(ctx)
    assert {:ok, %{execution: entry, task: %{"id" => @task}}} = Task.await(checking)
    assert_confirmed(entry, command)
    refute_receive {:request, _, "POST", _, _, _}
  end

  test "a different device, an unknown Attempt and a missing proof cannot dispatch rebind", ctx do
    assert {:error, _} = Execution.rebind(Ecto.UUID.generate(), @project, @task)

    for missing <- ["attempt_id", "proof_encrypted"] do
      assert {:ok, entry} = Executions.get(ctx.entry_id)
      assert {:ok, _} = Executions.update(ctx.entry_id, "recovery_required", %{missing => nil})
      assert {:error, _} = Execution.rebind(ctx.id, @project, @task)

      assert {:ok, _} =
               Executions.update(ctx.entry_id, "recovery_required", %{missing => entry[missing]})
    end

    refute_receive {:request, _, _, _, _, _}
  end

  test "a server ownership rejection keeps the former binding and records the command", ctx do
    first = Task.async(fn -> Execution.rebind(ctx.id, @project, @task) end)
    {request, command} = receive_rebind(ctx)
    send(request, {:reply, 409, %{"errors" => %{"code" => "ownership_lost"}}})
    assert {:error, :rebind_rejected} = Task.await(first)

    assert {:ok,
            %{
              "phase" => "recovery_required",
              "connection_id" => @old_connection,
              "attempt_version" => 7,
              "rebind" => %{"status" => "rejected", "command_id" => ^command}
            }} = Executions.get(ctx.entry_id)

    refute_receive {:request, _, _, _, _, _}
  end

  defp receive_rebind(ctx) do
    {pid, body} = request(ctx, "POST", @attempt_path <> "/rebind")
    assert %{"command_id" => command, "expected_version" => 7, "proof" => @old_proof} = body
    assert map_size(body) == 3
    assert {:ok, ^command} = Ecto.UUID.cast(command)

    assert {:ok, %{"rebind" => %{"status" => "requested", "command_id" => ^command}}} =
             Executions.get(ctx.entry_id)

    {pid, command}
  end

  defp request(ctx, method, path) do
    assert_receive {:request, pid, ^method, ^path, headers, body}, 3_000
    headers = Map.new(headers)
    assert headers["x-agent-connection"] == @connection
    assert headers["authorization"] == "Bearer " <> ctx.token
    {pid, body}
  end

  defp reply_proof(ctx) do
    {pid, nil} = request(ctx, "GET", @attempt_path <> "/proof")
    send(pid, {:reply, 200, %{"data" => %{"attempt_id" => @attempt, "proof" => @new_proof}}})
  end

  defp start_reconcile(ctx, event) do
    checking = Task.async(fn -> Execution.reconcile(ctx.id, @project, @task) end)
    {task_read, nil} = request(ctx, "GET", @project_path <> "/tasks/" <> @task)

    task = %{
      "id" => @task,
      "project_id" => @project,
      "assignee_agent_id" => @agent,
      "state" => "in_progress",
      "version" => 10
    }

    send(task_read, {:reply, 200, %{"data" => task}})
    {events_read, nil} = request(ctx, "GET", @project_path <> "/events")

    send(
      events_read,
      {:reply, 200, %{"data" => [event], "cursor" => 12, "high_watermark" => 12, "limit" => 100}}
    )

    checking
  end

  defp rebound_event(command) do
    %{
      "id" => Ecto.UUID.generate(),
      "project_id" => @project,
      "sequence" => 12,
      "type" => "attempt.rebound",
      "actor" => "agent:" <> @agent,
      "command_id" => command,
      "resource_type" => "attempt",
      "resource_id" => @attempt,
      "before_state" => %{"state" => "running", "version" => 7},
      "after_state" => %{"state" => "running", "version" => 8},
      "data" => %{"task_id" => @task, "fence" => 4, "state" => "running"}
    }
  end

  defp attempt_response do
    %{
      "id" => @attempt,
      "task_id" => @task,
      "project_id" => @project,
      "agent_id" => @agent,
      "session_id" => @session,
      "state" => "running",
      "version" => 8,
      "fence" => 4,
      "connection_id" => @connection,
      "connection_generation" => 2
    }
  end

  defp assert_confirmed(entry, command) do
    assert entry["phase"] == "recovery_required"
    assert entry["rebind"]["command_id"] == command
    assert entry["rebind"]["status"] == "confirmed"
    assert entry["rebind"]["proof_refreshed"] == true
    assert entry["connection_id"] == @connection
    assert entry["attempt_id"] == @attempt
    assert entry["attempt_version"] == 8
    refute Map.has_key?(entry, "proof_encrypted")
    refute inspect(entry) =~ @old_proof
    refute inspect(entry) =~ @new_proof
  end
end
