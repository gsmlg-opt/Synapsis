defmodule Synapsis.Voice.LiveDelegation do
  @moduledoc "Dispatches a Live client delegation through the native spawn_agent tool."
  @behaviour Backplane.AgentRuntime.ConversationAdapter

  def submit(context, generation, id, content, images, reply_to) do
    target = context.agent.voice_delegate

    if is_binary(target) and target != "" and "spawn_agent" in context.agent.tools do
      blocks = if is_binary(content), do: [%{type: :text, text: content}], else: content
      text = Enum.join(for(%{type: :text, text: text} <- blocks, do: text), "\n")
      attachments = Enum.filter(blocks, &(&1.type == :image))

      if String.trim(text) == "" and attachments == [] do
        {:error, :voice_delegate_missing_context}
      else
        digest = :crypto.hash(:sha256, generation <> ":" <> id) |> Base.encode16(case: :lower)

        task = %{
          name: "live_" <> binary_part(digest, 0, 24),
          target: target,
          text: if(text == "", do: "Describe the attached image.", else: text),
          images: attachments,
          payloads: images,
          correlation: {reply_to, generation, id}
        }

        GenServer.cast(context.live_adapter, {:live_delegation, context, task})
      end
    else
      {:error, :voice_delegate_unavailable}
    end
  end

  # The parent issues one explicit native call. The selected child runs its
  # own model and tools under the parent authority, just as for Realtime.
  @impl true
  def stream(request, %{live_delegation: task}) do
    terminal = %{type: :response_completed, message: %{role: :assistant, content: []}}

    if match?(%{role: :user}, List.last(request.messages)) do
      call = %{
        id: task.name,
        name: "spawn_agent",
        arguments: %{
          "task_name" => task.name,
          "agent_type" => task.target,
          "message" => task.text,
          "fork_turns" => "none"
        }
      }

      [%{type: :tool_call_completed, tool_call: call}, terminal]
    else
      [terminal]
    end
  end

  def provider_options(%{live_delegation: task}, false),
    do: %{live_delegation: Map.take(task, [:name, :target, :text])}

  def provider_options(%{live_delegation: task}, true), do: %{image_payloads: task.payloads}
  def provider_options(_, _), do: %{}

  def saved_result(session_id, namespace, run_id, name) do
    with text when is_binary(text) and text != "" <-
           Synapsis.Voice.History.final_result(namespace, run_id),
         :ok <-
           Synapsis.Runtime.Store.put_fact(session_id, :live_task_result, name, %{
             text: text,
             completed_at: System.system_time(:millisecond)
           }) do
      {:ok, text}
    else
      _ -> {:error, :voice_delegate_failed}
    end
  end

  def reply({owner, generation, id}, result) do
    send(owner, {:live_delegation_result, generation, id, result})
  end
end
