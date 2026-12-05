defmodule Synapsis.Provider.RequestHistory do
  @moduledoc "Projects canonical session history onto the target provider protocol."

  alias Backplane.AiProtocol.Error

  @affinity_keys [
    :profile,
    :endpoint,
    :account,
    :workspace,
    :model,
    :credential_scope,
    :credential_version
  ]

  @interrupted_tool_result "Tool call interrupted before a result was recorded; its outcome is unknown. Retry only if the operation is read-only or safe to repeat. If it may have had side effects, verify the current state first instead of repeating it."

  @doc "Text used for a tool call that ended without a stored result."
  def interrupted_tool_result_text, do: @interrupted_tool_result

  @doc "True for the synthetic result inserted when a tool call has no stored result."
  def synthetic_tool_result?(%{content: content}) when content == @interrupted_tool_result,
    do: true

  def synthetic_tool_result?(_result), do: false

  def project(messages, protocol, opts, validate_pairs?) do
    messages =
      messages
      |> Enum.flat_map(&project_message(&1, Atom.to_string(protocol), opts))
      |> close_unanswered_tool_calls()

    if validate_pairs? do
      with :ok <- validate_tool_pairs(messages), do: {:ok, messages}
    else
      {:ok, messages}
    end
  end

  defp project_message(message, protocol, opts) do
    incompatible? = fn
      %{type: :provider_state, state: state} -> incompatible_origin?(state, protocol, opts)
      _block -> false
    end

    changed_origin? = Enum.any?(message.content, incompatible?)

    content =
      Enum.reject(message.content, fn block ->
        incompatible?.(block) or
          (block.type == :reasoning and (changed_origin? or protocol == "openai_responses"))
      end)

    if content == [], do: [], else: [%{message | content: content}]
  end

  defp incompatible_origin?(state, protocol, opts) do
    affinity = state.affinity

    # Missing or inconsistent origins remain in the request so the strict codec
    # rejects them. Only a valid, explicitly different origin is projected out.
    complete? =
      Enum.all?([affinity.profile, affinity.endpoint, affinity.model], fn value ->
        is_binary(value) and value != ""
      end)

    consistent? =
      state.source_profile == affinity.profile and
        (is_nil(affinity.protocol) or state.source_protocol == affinity.protocol)

    complete? and consistent? and
      (state.source_protocol != protocol or
         Enum.any?(@affinity_keys, fn key ->
           expected = Map.get(affinity, key)
           not is_nil(expected) and expected != Keyword.get(opts, key)
         end))
  end

  defp validate_tool_pairs(messages) do
    Enum.reduce_while(messages, {:ok, MapSet.new(), MapSet.new()}, fn message, acc ->
      case validate_message(message, acc) do
        {:ok, _seen, _pending} = next -> {:cont, next}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, _seen, pending} ->
        if MapSet.size(pending) == 0,
          do: :ok,
          else: Error.invalid("Model-switch history has a tool call without its result")

      {:error, _} = error ->
        error
    end
  end

  # A cancelled or interrupted call has no stored result. Responses rejects that
  # request, so the missing output is filled before encoding. An orphan result
  # is still rejected: inventing the call would hide a different history error.
  defp close_unanswered_tool_calls(messages) do
    answered =
      MapSet.new(for %{role: :tool, tool_call_id: id} <- messages, is_binary(id), do: id)

    Enum.flat_map(messages, fn
      %{role: :assistant} = message ->
        missing = message |> tool_call_ids() |> Enum.reject(&MapSet.member?(answered, &1))
        [message | Enum.map(missing, &interrupted_tool_result/1)]

      message ->
        [message]
    end)
  end

  defp tool_call_ids(%{content: content}) when is_list(content) do
    Enum.flat_map(content, fn
      %{type: :tool_call, tool_call: %{id: id}} when is_binary(id) -> [id]
      _ -> []
    end)
  end

  defp tool_call_ids(_message), do: []

  defp interrupted_tool_result(id) do
    %{
      role: :tool,
      tool_call_id: id,
      status: :error,
      content: [%{type: :text, text: @interrupted_tool_result}]
    }
  end

  defp validate_message(%{role: :tool, tool_call_id: id}, {:ok, seen, pending}) do
    if MapSet.member?(pending, id),
      do: {:ok, seen, MapSet.delete(pending, id)},
      else: Error.invalid("Model-switch history has an orphan tool result")
  end

  defp validate_message(%{content: content}, acc) do
    Enum.reduce_while(content, acc, fn
      %{type: :tool_call, tool_call: %{id: id}}, {:ok, seen, pending} ->
        if MapSet.member?(seen, id),
          do: {:halt, Error.invalid("Model-switch history has a duplicate tool call ID")},
          else: {:cont, {:ok, MapSet.put(seen, id), MapSet.put(pending, id)}}

      _block, state ->
        {:cont, state}
    end)
  end
end
