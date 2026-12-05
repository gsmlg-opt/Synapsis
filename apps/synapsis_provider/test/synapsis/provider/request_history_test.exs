defmodule Synapsis.Provider.RequestHistoryTest do
  use ExUnit.Case, async: true

  alias Synapsis.Part
  alias Synapsis.Provider.MessageMapper

  @origin %{model: "old-model", provider_name: "primary", endpoint: "https://api.example"}

  test "explicit model switching projects portable content and preserves original history" do
    messages = history()
    original = :erlang.term_to_binary(messages)

    assert {:ok, wire} =
             MessageMapper.build_request(:openai_responses, messages, [], %{
               model: "new-model",
               provider_name: "secondary",
               endpoint: "https://other.example/v1",
               history_projection: :portable
             })

    assert [
             %{"role" => "user", "content" => [%{"text" => "Find it"}]},
             %{"role" => "assistant", "content" => [%{"text" => "Searching"}]},
             %{
               "type" => "function_call",
               "call_id" => "call-1",
               "arguments" => ~s({"q":"query"})
             },
             %{"type" => "function_call_output", "call_id" => "call-1", "output" => "Found it"}
           ] = wire["input"]

    assert :erlang.term_to_binary(messages) == original
    refute inspect(wire) =~ "private reasoning"
    refute inspect(wire) =~ "opaque-signature"
  end

  test "compatible signed state survives the portable projection unchanged" do
    opts = Map.put(@origin, :history_projection, :portable)
    assert {:ok, wire} = MessageMapper.build_request(:anthropic, history(), [], opts)
    assistant = Enum.find(wire["messages"], &(&1["role"] == "assistant"))

    assert %{
             "type" => "thinking",
             "thinking" => "private reasoning",
             "signature" => "opaque-signature"
           } in assistant["content"]
  end

  test "strict requests still reject a model-bound state at a changed origin" do
    assert {:error, %Backplane.AiProtocol.Error{kind: :incompatible}} =
             MessageMapper.build_request(:anthropic, history(), [], %{
               @origin
               | model: "new-model"
             })
  end

  test "portable projection still rejects signatures missing their origin" do
    messages = [
      %{
        role: "assistant",
        parts: [%Part.Reasoning{content: "private", signature: "unattributed"}]
      }
    ]

    assert {:error, %Backplane.AiProtocol.Error{kind: :incompatible}} =
             MessageMapper.build_request(:openai_responses, messages, [], %{
               model: "new-model",
               history_projection: :portable
             })
  end

  test "messages made empty by removing incompatible state are omitted" do
    messages = [
      %{role: "assistant", parts: [%Part.Reasoning{provider_states: [provider_state()]}]},
      %{role: "user", parts: [%Part.Text{content: "Continue"}]}
    ]

    assert {:ok, %{"input" => [%{"role" => "user", "content" => [%{"text" => "Continue"}]}]}} =
             MessageMapper.build_request(:openai_responses, messages, [], %{
               model: "new-model",
               history_projection: :portable
             })
  end

  test "responses history supplies an output for a tool call that never returned" do
    messages = [
      %{role: "user", parts: [%Part.Text{content: "Search"}]},
      %{
        role: "assistant",
        parts: [
          %Part.ToolUse{
            tool: "web::x_search",
            tool_use_id: "call-x",
            input: %{"query" => "q"}
          },
          %Part.ToolUse{tool: "web::search", tool_use_id: "call-s", input: %{}}
        ]
      },
      %{role: "user", parts: [%Part.ToolResult{tool_use_id: "call-s", content: "found"}]},
      %{role: "user", parts: [%Part.Text{content: "go ahead"}]}
    ]

    assert {:ok, wire} =
             MessageMapper.build_request(:openai_responses, messages, [], %{model: "gpt"})

    input = wire["input"]
    call = Enum.find_index(input, &(&1["type"] == "function_call" and &1["call_id"] == "call-x"))

    output =
      Enum.find_index(
        input,
        &(&1["type"] == "function_call_output" and &1["call_id"] == "call-x")
      )

    follow_up =
      Enum.find_index(input, fn item ->
        item["role"] == "user" and Enum.any?(item["content"] || [], &(&1["text"] == "go ahead"))
      end)

    assert is_integer(call) and is_integer(output) and is_integer(follow_up)
    assert call < output and output < follow_up

    assert Enum.find(input, &(&1["call_id"] == "call-x" and &1["type"] == "function_call_output"))[
             "output"
           ] == Synapsis.Provider.RequestHistory.interrupted_tool_result_text()
  end

  test "portable projection rejects an orphan tool result rather than inventing a call" do
    assert {:error, %Backplane.AiProtocol.Error{kind: :invalid_request}} =
             MessageMapper.build_request(
               :openai_responses,
               [
                 %{role: "user", parts: [%Part.ToolResult{tool_use_id: "missing", content: "ok"}]}
               ],
               [],
               %{model: "new-model", history_projection: :portable}
             )
  end

  defp history do
    [
      %{role: "user", parts: [%Part.Text{content: "Find it"}]},
      %{
        role: "assistant",
        parts: [
          %Part.Reasoning{content: "private reasoning", provider_states: [provider_state()]},
          %Part.Text{content: "Searching"},
          %Part.ToolUse{tool: "search", tool_use_id: "call-1", input: %{"q" => "query"}}
        ]
      },
      %{role: "user", parts: [%Part.ToolResult{tool_use_id: "call-1", content: "Found it"}]}
    ]
  end

  defp provider_state do
    %{
      source_profile: "primary",
      source_protocol: "anthropic",
      kind: "anthropic_signed_thinking",
      affinity: %{
        profile: "primary",
        protocol: "anthropic",
        endpoint: "https://api.example",
        model: "old-model"
      },
      payload: %{
        "type" => "thinking",
        "thinking" => "private reasoning",
        "signature" => "opaque-signature"
      }
    }
  end
end
