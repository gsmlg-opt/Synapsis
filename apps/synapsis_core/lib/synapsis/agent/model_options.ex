defmodule Synapsis.Agent.ModelOptions do
  @moduledoc "Agent model choices and their per-model runtime settings."

  alias Synapsis.Providers

  @default_compact_ratio 0.9

  def backups(%{"backups" => rows}, _legacy, _provider) when is_list(rows),
    do: Enum.filter(rows, &is_map/1)

  def backups(_options, legacy, provider) when is_binary(legacy) do
    legacy
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.map(fn token ->
      case String.split(token, "/", parts: 2) do
        [provider, model] -> %{"provider" => provider, "model" => model}
        [model] -> %{"provider" => provider, "model" => model}
      end
    end)
  end

  def backups(_options, _legacy, _provider), do: []

  def choices(%{model_options: options} = agent, catalog) when is_map(options) do
    primary =
      agent.model || Providers.model_for_tier(agent.provider, agent[:model_tier] || :default)

    default =
      catalog
      |> Enum.find(&(&1.provider == agent.provider and &1.model == primary))
      |> choice(options)

    backups =
      for option <- backups(options, nil, nil),
          model = Enum.find(catalog, &matches?(option, &1)),
          not is_nil(model),
          do: choice(model, option)

    [default | backups] |> Enum.reject(&is_nil/1) |> Enum.uniq_by(& &1.id)
  end

  def choices(_agent, catalog), do: catalog

  defp choice(nil, _option), do: nil

  defp choice(model, option) do
    %{
      model
      | name: option["name"] || model.name,
        context_window: context_window(option["context_window"], model.context_window)
    }
  end

  def matches?(%{"model_id" => id}, %{id: candidate}) when is_binary(id), do: candidate == id

  def matches?(%{"provider" => provider, "model" => model}, candidate),
    do: candidate.provider == provider and candidate.model == model

  def matches?(_option, _candidate), do: false

  def context_window(value, limit) when is_integer(value) and value > 0, do: min(value, limit)
  def context_window(_value, limit), do: limit

  def compact_ratio(value \\ nil) do
    if valid_compact_ratio?(value), do: value, else: @default_compact_ratio
  end

  def valid_compact_ratio?(value), do: is_number(value) and value >= 0.45 and value <= 0.95
end
