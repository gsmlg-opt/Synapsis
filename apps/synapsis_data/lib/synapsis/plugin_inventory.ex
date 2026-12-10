defmodule Synapsis.PluginInventory do
  @moduledoc """
  A marketplace install publishes all of its component records together in plugins.toml.
  Skill and MCP readers use the same IDs as ordinary configuration and keep their
  existing agent selection policies. Package revisions stay in digest-specific trees.
  """
  alias Synapsis.Config.Store

  def installed do
    Enum.filter(Store.list(:plugin), &(&1["kind"] == "marketplace_installation"))
  end

  def enabled?(record), do: record["enabled"] != false

  @doc "Display names and owning plugins for published MCP servers, keyed by component ID."
  def mcp_sources do
    for install <- installed(),
        enabled?(install),
        component <- Map.get(install, "mcp", []),
        into: %{} do
      {component["id"],
       %{name: mcp_component_name(component, install["name"]), plugin_name: install["name"]}}
    end
  end

  defp mcp_component_name(%{"component_name" => name}, _plugin), do: name

  # Older receipts only persisted the generated runtime name.
  defp mcp_component_name(component, plugin) do
    component["name"]
    |> String.replace_prefix(plugin <> "-", "")
    |> String.replace_suffix("-" <> String.slice(component["id"], 0, 8), "")
  end

  def components(type) when type in [:skill, :mcp] do
    type |> reduce_components([], &[&1 | &2]) |> Enum.reverse()
  end

  def reduce_components(type, acc, reducer) when type in [:skill, :mcp] do
    field = Atom.to_string(type)

    Store.Server.reduce_stored(:plugin, acc, fn receipt, acc ->
      if receipt["kind"] == "marketplace_installation" and enabled?(receipt),
        do: Enum.reduce(Map.get(receipt, field, []), acc, reducer),
        else: acc
    end)
  end

  def component(type, id) when type in [:skill, :mcp] do
    case Enum.find(components(type), &(&1["id"] == id)) do
      nil -> {:error, :not_found}
      record -> {:ok, record}
    end
  end

  def component(_, _), do: {:error, :not_found}

  def manages_component?(type, id) when type in [:skill, :mcp] do
    Enum.any?(installed(), fn record ->
      Enum.any?(Map.get(record, Atom.to_string(type), []), &(&1["id"] == id))
    end)
  end

  def manages_component?(_, _), do: false

  def component_id(parts) do
    <<prefix::48, _::4, mid::12, _::2, rest::62, _::binary>> =
      :crypto.hash(:sha256, :erlang.term_to_binary(parts, [:deterministic]))

    Ecto.UUID.load!(<<prefix::48, 8::4, mid::12, 2::2, rest::62>>)
  end
end
