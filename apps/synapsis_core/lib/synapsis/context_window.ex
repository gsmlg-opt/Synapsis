defmodule Synapsis.ContextWindow do
  @moduledoc "Pure functions for context window management."

  alias Synapsis.Part

  def needs_compaction?(messages, model_context_limit, opts_or_threshold \\ 0.8)

  def needs_compaction?(messages, model_context_limit, threshold) when is_float(threshold) do
    needs_compaction?(messages, model_context_limit, threshold: threshold)
  end

  def needs_compaction?(messages, model_context_limit, opts) when is_list(opts) do
    threshold = Keyword.get(opts, :threshold, 0.8)
    extra_tokens = Keyword.get(opts, :extra_tokens, 0)
    total = total_tokens(messages) + extra_tokens
    total > model_context_limit * threshold
  end

  def partition_for_compaction(messages, opts \\ []) do
    keep_recent = Keyword.get(opts, :keep_recent, 10)
    count = length(messages)

    if count <= keep_recent do
      {[], messages}
    else
      split_at = count - keep_recent
      Enum.split(messages, split_at)
    end
  end

  def estimate_tokens(text) when is_binary(text) do
    # Rough estimate: ~4 chars per token for English
    max(div(String.length(text), 4), 1)
  end

  def estimate_tokens(_), do: 0

  # Older Conversation output and tool replies were saved with zero tokens.
  # Account for them without rewriting the original messages.
  def estimate_parts(parts) do
    Enum.sum_by(parts, fn
      %Part.Image{} -> 1_000
      %Part.Text{content: content} -> estimate_tokens(content)
      %Part.Reasoning{content: content} -> estimate_tokens(content)
      %Part.ToolResult{content: content} when is_binary(content) -> estimate_tokens(content)
      part -> max(div(:erlang.external_size(part), 4), 1)
    end)
  end

  def total_tokens(messages) do
    Enum.sum_by(messages, fn
      %{token_count: count} when is_integer(count) and count > 0 -> count
      message -> estimate_parts(Map.get(message, :parts, []))
    end)
  end
end
