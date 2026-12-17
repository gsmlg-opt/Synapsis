defmodule Synapsis.Session.CompactorTest do
  use ExUnit.Case, async: false

  alias Synapsis.{ContextWindow, Message, Part}
  alias Synapsis.Session.{Compactor, Store}

  setup do
    :ok = Store.ensure_started()
    id = Ecto.UUID.generate()
    on_exit(fn -> Store.delete_session(id) end)
    %{id: id}
  end

  test "compacting twice only checkpoints the model view and preserves every original turn", %{
    id: id
  } do
    messages = Enum.map(1..32, &message(id, &1))
    :ok = Message.persist_list(id, messages)

    assert {:ok, %{removed: 22, kept: 10}} =
             Compactor.maybe_compact(id, "test", context_window: 4096)

    assert Message.list_by_session(id) == messages

    assert {:ok, %{messages: [summary | suffix], offset: 32, compaction: :no_compaction_needed}} =
             Compactor.prepare(id, "test", context_window: 4096)

    assert suffix == Enum.take(messages, -10)
    assert text(summary) =~ "first-fact"
    assert text(summary) =~ "middle-decision-739"
    assert text(summary) =~ "未完成"
    assert String.length(text(summary)) <= 4_000
    assert {:ok, twenty} = Message.get_by_index(id, 19)
    assert twenty == Enum.at(messages, 19)

    additional = Enum.map(33..64, &message(id, &1))
    :ok = Store.commit_turns(id, 32, Enum.map(additional, &Message.encode/1), %{id: id})

    assert {:ok, %{messages: [second | recent], offset: 64, compaction: %{removed: 54}}} =
             Compactor.prepare(id, "test", context_window: 4096)

    assert recent == Enum.take(additional, -10)
    assert text(second) =~ "middle-decision-739"
    assert length(String.split(text(second), "[Context Summary")) == 2
    assert Message.list_by_session(id) == messages ++ additional
  end

  test "old summary is invalid after a prefix edit, rollback or session deletion", %{id: id} do
    messages = Enum.map(1..32, &message(id, &1))
    :ok = Message.persist_list(id, messages)
    assert {:ok, %{removed: 22}} = Compactor.maybe_compact(id, "test", context_window: 4096)
    edited = %{hd(messages) | parts: [%Part.Text{content: "corrected"}]}
    :ok = Store.commit_turn(id, 0, Message.encode(edited), %{id: id})

    assert {:ok, %{messages: [^edited | _], offset: 32}} =
             Compactor.prepare(id, "test", context_window: 100_000)

    assert {:ok, %{removed: 22}} = Compactor.maybe_compact(id, "test", context_window: 4096)
    :ok = Message.persist_list(id, [edited])

    assert {:ok, %{messages: [^edited], offset: 1}} =
             Compactor.prepare(id, "test", context_window: 4096)

    :ok = Store.delete_session(id)
    assert {:ok, %{messages: [], offset: 0}} = Compactor.prepare(id, "test", context_window: 4096)
  end

  test "the boundary never leaves tool replies without their calls", %{id: id} do
    call = %{
      message(id, 12)
      | parts: [
          %Part.ToolUse{tool: "read", tool_use_id: "a"},
          %Part.ToolUse{tool: "read", tool_use_id: "b"}
        ]
    }

    result = fn name ->
      %{message(id, 13) | parts: [%Part.ToolResult{tool_use_id: name, content: "done"}]}
    end

    group = [call, result.("a"), result.("b")]
    messages = Enum.map(1..11, &message(id, &1)) ++ group ++ Enum.map(15..23, &message(id, &1))
    :ok = Message.persist_list(id, messages)
    assert {:ok, %{messages: [_ | kept]}} = Compactor.prepare(id, "test", context_window: 3000)
    assert Enum.take(kept, 3) == group
    assert Message.list_by_session(id) == messages
  end

  test "a decision inside a long message retains its exact reference and source", %{id: id} do
    filler = String.duplicate("background ", 100)
    reference = Ecto.UUID.generate()
    content = filler <> "\n决定保留项目 #{reference}，不要改名字。\n" <> filler
    decision = %{message(id, 3) | parts: [%Part.Text{content: content}]}
    messages = Enum.map(1..32, &message(id, &1)) |> List.replace_at(2, decision)
    :ok = Message.persist_list(id, messages)
    assert {:ok, %{messages: [summary | _]}} = Compactor.prepare(id, "test", context_window: 4096)
    assert text(summary) =~ "[3 user"
    assert text(summary) =~ "决定保留项目 #{reference}，不要改名字。"
    assert String.length(text(summary)) <= 4_000
    assert {:ok, ^decision} = Message.get_by_index(id, 2)
  end

  test "a prompt between a call and a late tool result cannot separate the pair", %{id: id} do
    call = %{message(id, 12) | parts: [%Part.ToolUse{tool: "read", tool_use_id: "late"}]}
    prompt = %{message(id, 13) | parts: [%Part.Text{content: "next question"}]}

    result = %{
      message(id, 13)
      | parts: [%Part.ToolResult{tool_use_id: "late", content: "answer"}]
    }

    messages =
      Enum.map(1..11, &message(id, &1)) ++
        [call, prompt, result] ++ Enum.map(15..23, &message(id, &1))

    :ok = Message.persist_list(id, messages)

    assert {:ok, %{messages: [_summary | tail]}} =
             Compactor.prepare(id, "test", context_window: 3000)

    assert Enum.take(tail, 3) == [call, prompt, result]

    assert [
             ^call,
             %{parts: [%Part.ToolResult{content: "answer"}, %Part.Text{content: "next question"}]}
             | _
           ] =
             Synapsis.Agent.ResponseFlusher.for_request(tail, id)

    assert Message.list_by_session(id) == messages
  end

  test "a stale caller cannot checkpoint an old copy over a same-length edit", %{id: id} do
    messages = Enum.map(1..32, &message(id, &1))
    :ok = Message.persist_list(id, messages)
    edited = %{hd(messages) | parts: [%Part.Text{content: "updated goal"}]}
    :ok = Store.commit_turn(id, 0, Message.encode(edited), %{id: id})
    assert {:error, :conflict} = Compactor.compact(id, messages)
    assert {:ok, %{covered: 0}} = Store.context_snapshot(id)
    assert {:ok, %{messages: [summary | _]}} = Compactor.prepare(id, "test", context_window: 4096)
    assert text(summary) =~ "updated goal"
    refute text(summary) =~ "first-fact"
  end

  test "uncounted assistant output triggers compaction without copying private reasoning", %{
    id: id
  } do
    long = String.duplicate("long answer ", 2000)

    output = %{
      message(id, 2)
      | token_count: 0,
        parts: [%Part.Reasoning{content: "private reasoning"}, %Part.Text{content: long}]
    }

    messages = [message(id, 1), output | Enum.map(3..12, &message(id, &1))]
    :ok = Message.persist_list(id, messages)

    assert {:ok, %{messages: [summary | _], compaction: %{removed: 2}}} =
             Compactor.prepare(id, "test", context_window: 4096)

    refute text(summary) =~ "private reasoning"
    assert Message.list_by_session(id) == messages
  end

  defp text(message), do: hd(message.parts).content

  defp message(id, n) do
    content =
      case n do
        1 -> "first-fact"
        20 -> "决定保留 middle-decision-739"
        21 -> "未完成的任务，请继续验证"
        32 -> "last-instruction"
        _ -> String.duplicate("normal text for a long conversation ", 16)
      end

    %Message{
      id: Ecto.UUID.generate(),
      session_id: id,
      role: if(rem(n, 2) == 1, do: "user", else: "assistant"),
      parts: [%Part.Text{content: content}],
      token_count: ContextWindow.estimate_tokens(content)
    }
  end
end
