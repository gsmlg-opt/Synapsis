defmodule Synapsis.Session.ModelContextTest do
  use ExUnit.Case, async: false

  alias Synapsis.{Message, Models, Part, Providers, Session}
  alias Synapsis.Agent.ContextBuilder
  alias Synapsis.Agent.TestSupport.SessionHarness
  alias Synapsis.Session.{Compactor, DynamicSupervisor, Store, Worker}

  setup do
    Synapsis.Session.Store.ensure_started()
    :ok
  end

  @tag :functional
  @tag :tmp_dir
  test "native turns replay only the checkpoint and append after the full transcript across restart",
       %{tmp_dir: root} do
    h = SessionHarness.setup_session!(tmp_dir: root, text: "new response")
    on_exit(fn -> SessionHarness.cleanup!(h) end)
    id = h.session.id
    SessionHarness.subscribe!(id)
    SessionHarness.ensure_running!(id)

    messages =
      for n <- 1..32 do
        content = if n == 20, do: "Decision: keep project-739", else: "Original #{n}"

        %Message{
          id: Ecto.UUID.generate(),
          session_id: id,
          role: if(rem(n, 2) == 1, do: "user", else: "assistant"),
          parts: [%Part.Text{content: content}],
          token_count: if(n == 1, do: 2_000_000, else: 5)
        }
      end

    :ok = Message.persist_list(id, messages)
    assert :ok = Worker.send_message(id, "first followup")
    assert_receive {:run_event, %{type: "session.completed"}}, 10_000
    SessionHarness.await_waiting!(id)
    assert {:ok, 34} = Store.count_turns(id)
    assert {:ok, %{covered: 22, revision: revision}} = Store.context_snapshot(id)
    assert {:ok, %{token_count: tokens}} = Store.get_turn(id, 33)
    assert tokens > 0

    assert :ok = DynamicSupervisor.stop_session(id)
    SessionHarness.ensure_running!(id)
    assert :ok = Worker.send_message(id, "second followup")
    assert_receive {:run_event, %{type: "session.completed"}}, 10_000
    SessionHarness.await_waiting!(id)

    assert {:ok, %{revision: ^revision, offset: 36}} = Store.context_snapshot(id)
    assert [first, second] = Agent.get(h.counter, & &1.provider_requests)

    for request <- [first, second] do
      turns = Enum.filter(request["input"], &(&1["role"] in ["assistant", "user"]))
      assert length(turns) == if(request == first, do: 12, else: 14)
      assert Formata.JSON.encode!(hd(turns)) =~ "[Context Summary - 22 messages compacted]"
      assert Formata.JSON.encode!(hd(turns)) =~ "project-739"
    end

    {originals, appended} = Enum.split(Message.list_by_session(id), 32)
    assert originals == messages

    assert Enum.map(appended, &hd(&1.parts).content) ==
             ["first followup", "new response", "second followup", "new response"]
  end

  test "the configured provider context controls skill, memory and compaction budgets" do
    suffix = System.unique_integer([:positive])
    {:ok, small} = Providers.create(%{name: "small-#{suffix}", type: "openai"})
    {:ok, large} = Providers.create(%{name: "large-#{suffix}", type: "openai"})

    {:ok, smaller} =
      Models.create(%{provider_id: small.id, model: "same-model", context_window: 8_000})

    {:ok, larger} =
      Models.create(%{provider_id: large.id, model: "same-model", context_window: 80_000})

    id = Ecto.UUID.generate()

    :ok =
      Synapsis.Session.Store.put_meta(
        id,
        Session.to_meta(%Session{id: id, provider: small.name, model: "same-model"})
      )

    on_exit(fn ->
      Synapsis.Session.Store.delete_session(id)
      Models.delete(smaller)
      Models.delete(larger)
      Providers.delete(small.id)
      Providers.delete(large.id)
    end)

    small_window =
      ContextBuilder.skill_context_window([], %{provider: small.name, model: "same-model"})

    large_window =
      ContextBuilder.skill_context_window([], %{provider: large.name, model: "same-model"})

    assert small_window == 8_000
    assert large_window == 80_000
    assert ContextBuilder.memory_budget(small_window).max_tokens == 400
    assert ContextBuilder.memory_budget(large_window).max_tokens == 4_000

    messages =
      for n <- 1..14,
          do: %Message{
            session_id: id,
            role: "user",
            parts: [%Part.Text{content: "message #{n}"}],
            token_count: 1_000
          }

    :ok = Message.persist_list(id, messages)

    assert {:ok, :no_compaction_needed} =
             Compactor.maybe_compact(id, "same-model", provider: large.name)

    assert {:ok, :no_compaction_needed} =
             Compactor.maybe_compact(id, "same-model", context_window: 16_000)

    assert {:ok, %{removed: 4, kept: 10}} =
             Compactor.maybe_compact(id, "same-model",
               context_window: 16_000,
               compact_ratio: 0.85
             )

    :ok = Message.persist_list(id, messages)

    assert {:ok, %{removed: 4, kept: 10}} =
             Compactor.maybe_compact(id, "same-model", provider: small.name)
  end

  @tag :functional
  @tag :tmp_dir
  test "interrupted calls are repaired for each request without inserting a synthetic turn", %{
    tmp_dir: root
  } do
    h = SessionHarness.setup_session!(tmp_dir: root, text: "resumed")
    on_exit(fn -> SessionHarness.cleanup!(h) end)
    id = h.session.id
    SessionHarness.subscribe!(id)
    SessionHarness.ensure_running!(id)

    call = %Part.ToolUse{
      tool: "read",
      tool_use_id: "call_interrupted",
      input: %{"path" => "README.md"},
      status: :pending
    }

    messages = [
      %Message{
        id: Ecto.UUID.generate(),
        session_id: id,
        role: "user",
        parts: [%Part.Text{content: "check"}]
      },
      %Message{id: Ecto.UUID.generate(), session_id: id, role: "assistant", parts: [call]}
    ]

    assert :ok = Message.persist_list(id, messages)

    for followup <- ["continue", "one more"] do
      assert :ok = Worker.send_message(id, followup)
      assert_receive {:run_event, %{type: "session.completed"}}, 10_000
      SessionHarness.await_waiting!(id)
    end

    assert [first, second] = Agent.get(h.counter, & &1.provider_requests)

    for request <- [first, second] do
      outputs = Enum.filter(request["input"], &(&1["type"] == "function_call_output"))
      assert [%{"call_id" => "call_interrupted", "output" => output}] = outputs
      assert output == Synapsis.Provider.RequestHistory.interrupted_tool_result_text()
      call_index = Enum.find_index(request["input"], &(&1["type"] == "function_call"))
      assert Enum.at(request["input"], call_index + 1) == hd(outputs)
    end

    assert {^messages, appended} = Enum.split(Message.list_by_session(id), 2)

    assert Enum.map(appended, &hd(&1.parts).content) == [
             "continue",
             "resumed",
             "one more",
             "resumed"
           ]
  end
end
