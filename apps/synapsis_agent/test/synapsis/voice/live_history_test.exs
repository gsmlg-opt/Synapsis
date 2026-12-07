defmodule Synapsis.Voice.LiveHistoryTest do
  use ExUnit.Case, async: true

  alias Synapsis.Voice.LiveHistory

  test "adjacent captions retain the first message identity and other speakers keep their position" do
    hello = LiveHistory.transcript("chat", "a", :user, "Hello", 0, 50, "first")
    next = LiveHistory.transcript("chat", "a", :user, " there", 50, 200, "second")
    output = LiveHistory.transcript("chat", "a", :assistant, "Hi", 110, 230, "reply")
    restart = LiveHistory.transcript("chat", "b", :user, "New call", 0, 100, "first")
    messages = [hello, next, output, restart]

    assert [merged, ^output, ^restart] = LiveHistory.group_captions(messages)
    assert merged.id == hello.id
    assert hd(merged.parts).content == "Hello there"
    assert merged.input_provenance["end_ms"] == 200
    refute restart.id == hello.id

    assert [
             %{role: :user, text: "Hello there"},
             %{role: :user, text: "New call"},
             %{text: "[Prior delegated task result] Saved"}
           ] =
             LiveHistory.seed(messages, %{
               live_task_result: %{"a" => %{text: "Saved", completed_at: 42}}
             })
  end
end
