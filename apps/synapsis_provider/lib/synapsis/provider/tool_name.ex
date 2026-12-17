defmodule Synapsis.Provider.ToolName do
  @moduledoc """
  Encodes Synapsis tool names for provider APIs with restricted function names.
  """

  @prefix "syn_"
  @hash_prefix "synh_"
  @aliases_key :__synapsis_tool_name_aliases__
  @skill_tools ~w(skill skill_workshop skills_create skills_read skills_search)
  @memory_tools ~w(search get recent remember forget)
  @max_length 64
  @openai_safe ~r/^[A-Za-z0-9_-]+$/

  def encode("synapsis::" <> skill) when skill in @skill_tools, do: "synapsis__" <> skill
  def encode("memory::" <> tool) when tool in @memory_tools, do: "memory__" <> tool

  def encode(name) when is_binary(name) do
    if passthrough?(name) do
      name
    else
      encoded = @prefix <> Base.url_encode64(name, padding: false)

      if byte_size(encoded) <= @max_length do
        encoded
      else
        @hash_prefix <> Base.url_encode64(:crypto.hash(:sha256, name), padding: false)
      end
    end
  end

  def encode(name), do: encode(to_string(name))

  @doc "Freeze provider-safe names for a catalog and its replayed tool calls."
  def wire_names(names, fallback \\ &encode/1) do
    names = Enum.uniq(names)
    configs = Synapsis.MCPConfigs.list()
    resolved = Map.new(names, &{&1, mcp_identity(&1, configs)})

    desired =
      Map.new(names, fn name ->
        wire =
          case resolved[name] do
            {:ok, _id, display, raw} -> readable_wire(name, display, raw)
            _ -> fallback.(name)
          end

        {name, wire}
      end)

    groups = Enum.group_by(names, &desired[&1])

    Map.new(names, fn name ->
      wire = desired[name]
      {name, if(compatible_wire?(groups[wire], resolved), do: wire, else: fallback.(name))}
    end)
  end

  # A saved `mcp::<id>::<raw>` and the live `mcp::<name>::<raw>` are one tool.
  # They keep a single source-name wire. Unrelated names that sanitize to the
  # same string still take the collision fallback.
  defp compatible_wire?(peers, resolved) do
    identities =
      Enum.map(peers, fn peer ->
        case resolved[peer] do
          {:ok, id, _display, raw} -> {:mcp, id, raw}
          _ -> {:other, peer}
        end
      end)

    case Enum.uniq(identities) do
      [{:mcp, _id, _raw}] -> true
      [{:other, _peer}] -> length(peers) == 1
      _ -> false
    end
  end

  defp mcp_identity("mcp::" <> qualified, configs) do
    case String.split(qualified, "::", parts: 2) do
      [segment, raw] ->
        case Enum.filter(configs, &(&1.id == segment or flow_segment?(&1, segment))) do
          [config] ->
            case Synapsis.MCPConfigs.flow_segment(config) do
              {:ok, display} -> {:ok, config.id, display, raw}
              _ -> nil
            end

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp mcp_identity(_name, _configs), do: nil

  defp flow_segment?(config, segment) do
    match?({:ok, ^segment}, Synapsis.MCPConfigs.flow_segment(config))
  end

  defp readable_wire(native, source, raw) do
    readable = String.replace("mcp::#{source}::#{raw}", "::", "__")
    safe = String.replace(readable, ~r/[^A-Za-z0-9_-]/u, "_")

    if safe == readable and byte_size(safe) <= @max_length do
      safe
    else
      suffix =
        :crypto.hash(:sha256, native) |> Base.encode16(case: :lower) |> binary_part(0, 16)

      String.slice(safe, 0, @max_length - 17) <> "_" <> suffix
    end
  end

  def decode("synapsis__" <> skill) when skill in @skill_tools, do: "synapsis::" <> skill
  def decode("memory__" <> tool) when tool in @memory_tools, do: "memory::" <> tool

  def decode(@prefix <> encoded = name) do
    case Base.url_decode64(encoded, padding: false) do
      {:ok, decoded} ->
        if String.valid?(decoded) and not passthrough?(decoded), do: decoded, else: name

      :error ->
        name
    end
  end

  def decode(name) when is_binary(name), do: name
  def decode(name), do: to_string(name)

  def decode(name, aliases) when is_map(aliases) do
    name = to_string(name)
    Map.get(aliases, name, decode(name))
  end

  @doc false
  def put_aliases(request, names) when is_map(request) and is_list(names) do
    put_aliases(request, Map.new(names, &{&1, encode(&1)}))
  end

  def put_aliases(request, wire_names) when is_map(wire_names) do
    aliases =
      Enum.reduce(wire_names, %{}, fn {name, alias_name}, aliases ->
        if alias_name == name or decode(alias_name) == name do
          aliases
        else
          put_alias(aliases, alias_name, name)
        end
      end)

    if map_size(aliases) == 0 do
      request
    else
      Map.put(request, @aliases_key, aliases)
    end
  end

  @doc false
  def pop_aliases(request) when is_map(request) do
    case Map.pop(request, @aliases_key, %{}) do
      {aliases, request} -> {request, aliases}
    end
  end

  def openai_safe?(name) when is_binary(name) do
    byte_size(name) <= @max_length and Regex.match?(@openai_safe, name)
  end

  def openai_safe?(_name), do: false

  defp passthrough?("synapsis__" <> skill) when skill in @skill_tools, do: false
  defp passthrough?("memory__" <> tool) when tool in @memory_tools, do: false

  defp passthrough?(name) do
    openai_safe?(name) and not String.starts_with?(name, [@prefix, @hash_prefix])
  end

  defp put_alias(aliases, alias_name, name) do
    case aliases do
      %{^alias_name => ^name} ->
        aliases

      %{^alias_name => other} ->
        raise ArgumentError, "tool name alias collision: #{name} and #{other}"

      %{} ->
        Map.put(aliases, alias_name, name)
    end
  end
end
