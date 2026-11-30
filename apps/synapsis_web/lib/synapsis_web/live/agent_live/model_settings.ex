defmodule SynapsisWeb.AgentLive.ModelSettings do
  @moduledoc false
  use Phoenix.Component
  use DuskmoonPhoenix.Component

  alias Synapsis.Agent.ModelOptions
  alias Synapsis.AgentConfig

  @context_sizes [
    {"128000", "128k"},
    {"256000", "256k"},
    {"384000", "384k"},
    {"500000", "500k"},
    {"768000", "768k"},
    {"1000000", "1M"}
  ]

  def form_values(agent, catalog) do
    options = (agent.config || %{})["model_options"] || %{}

    rows =
      options
      |> ModelOptions.backups(agent.fallback_models, agent.provider)
      |> Enum.map(fn option ->
        model = Enum.find(catalog, &ModelOptions.matches?(option, &1))

        %{
          "model_id" => if(model, do: model.id, else: key(option)),
          "name" => option["name"] || "",
          "reasoning_effort" => option["reasoning_effort"] || "medium",
          "context_window" => option["context_window"],
          "compact_ratio" => ModelOptions.compact_ratio(option["compact_ratio"])
        }
      end)

    %{
      "context_window" => options["context_window"],
      "compact_ratio" => ModelOptions.compact_ratio(options["compact_ratio"]),
      "backups" => index(rows)
    }
  end

  def change_rows(options, "add") do
    row = %{"reasoning_effort" => "medium", "compact_ratio" => ModelOptions.compact_ratio()}
    Map.put(options, "backups", index(rows(options) ++ [row]))
  end

  def change_rows(options, "remove-" <> key),
    do:
      Map.put(
        options,
        "backups",
        options |> indexed_rows() |> Map.delete(key) |> ordered() |> index()
      )

  def change_rows(options, _action), do: options

  def put_config(attrs, nil, _agent, _catalog), do: {:ok, attrs}

  def put_config(attrs, options, %AgentConfig{kind: :standard} = agent, catalog)
      when is_map(options) do
    config = attrs["config"] || agent.config || %{}
    saved = ModelOptions.backups(config["model_options"], agent.fallback_models, agent.provider)
    provider = Map.get(attrs, "provider", agent.provider)
    model = Map.get(attrs, "model", agent.model)

    with {:ok, context} <- context_value(options["context_window"]),
         {:ok, ratio} <- ratio_value(options["compact_ratio"]),
         {:ok, backups} <- parse_backups(rows(options), catalog, saved),
         false <- Enum.any?(backups, &(&1["provider"] == provider and &1["model"] == model)) do
      model_options = %{
        "context_window" => context,
        "compact_ratio" => ratio,
        "backups" => backups
      }

      {:ok, Map.put(attrs, "config", Map.put(config, "model_options", model_options))}
    else
      true -> {:error, {:model_settings, "Choose a different model for each backup."}}
      {:error, message} -> {:error, {:model_settings, message}}
    end
  end

  def put_config(attrs, _options, _agent, _catalog), do: {:ok, attrs}

  defp parse_backups(rows, catalog, saved) do
    rows
    |> Enum.reduce_while({:ok, []}, fn row, {:ok, parsed} ->
      with %{"model_id" => id} when is_binary(id) and id != "" <- row,
           {:ok, identity} <- identity(id, catalog, saved),
           {:ok, context} <- context_value(row["context_window"]),
           {:ok, ratio} <- ratio_value(row["compact_ratio"]),
           effort = row["reasoning_effort"] || "medium",
           true <- effort in AgentConfig.valid_reasoning_efforts(),
           false <- Enum.any?(parsed, &(key(&1) == id)) do
        entry =
          Map.merge(identity, %{
            "name" => name_value(row["name"]),
            "reasoning_effort" => effort,
            "context_window" => context,
            "compact_ratio" => ratio
          })

        {:cont, {:ok, [entry | parsed]}}
      else
        {:error, message} -> {:halt, {:error, message}}
        _ -> {:halt, {:error, "Each backup needs a distinct model and a valid Think level."}}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      error -> error
    end
  end

  defp identity(id, catalog, saved) do
    case Enum.find(catalog, &(&1.id == id)) do
      %{id: id, provider: provider, model: model} ->
        {:ok, %{"model_id" => id, "provider" => provider, "model" => model}}

      nil ->
        case Enum.find(saved, &(key(&1) == id)) do
          %{} = option -> {:ok, Map.take(option, ~w(model_id provider model))}
          nil -> {:error, "Choose an available model from Settings."}
        end
    end
  end

  defp context_value(empty) when empty in [nil, ""], do: {:ok, nil}

  defp context_value(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} when number > 0 -> {:ok, number}
      _ -> {:error, "Context size must be a positive number of tokens."}
    end
  end

  defp context_value(value) when is_integer(value) and value > 0, do: {:ok, value}
  defp context_value(_), do: {:error, "Context size must be a positive number of tokens."}

  defp ratio_value(empty) when empty in [nil, ""], do: {:ok, ModelOptions.compact_ratio()}

  defp ratio_value(value) when is_binary(value) do
    case Float.parse(value) do
      {number, ""} -> ratio_value(number)
      _ -> ratio_value(:invalid)
    end
  end

  defp ratio_value(value) do
    if ModelOptions.valid_compact_ratio?(value),
      do: {:ok, value},
      else: {:error, "Compact ratio must be between 0.45 and 0.95."}
  end

  defp name_value(name) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      name -> name
    end
  end

  defp name_value(_), do: nil

  defp key(option), do: option["model_id"] || "#{option["provider"]}/#{option["model"]}"

  defp rows(options), do: options |> indexed_rows() |> ordered()
  defp indexed_rows(%{"backups" => rows}) when is_map(rows), do: rows
  defp indexed_rows(_), do: %{}

  defp ordered(rows) do
    rows
    |> Enum.sort_by(fn {key, _row} -> {byte_size(key), key} end)
    |> Enum.map(&elem(&1, 1))
  end

  defp index(rows),
    do: rows |> Enum.with_index() |> Map.new(fn {row, i} -> {to_string(i), row} end)

  attr :agent, AgentConfig, required: true
  attr :catalog, :list, required: true
  attr :options, :map, required: true

  def backups_editor(assigns) do
    saved = (assigns.agent.config || %{})["model_options"]
    saved = ModelOptions.backups(saved, assigns.agent.fallback_models, assigns.agent.provider)

    assigns =
      assign(assigns,
        backup_rows: Enum.with_index(rows(assigns.options)),
        saved: saved,
        model_choices: Enum.map(assigns.catalog, &{&1.id, "#{&1.provider} / #{&1.name}"})
      )

    ~H"""
    <div id="agent-backup-models" class="space-y-4 border-t border-outline-variant pt-5">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h4 class="font-semibold">Backup models</h4>
        <button
          type="submit"
          id="agent-backup-add"
          formnovalidate
          class="btn btn-secondary btn-sm"
        >
          <.dm_mdi name="plus" class="size-4" /> Add backup
        </button>
      </div>
      <input type="hidden" name="model_options[configured]" value="true" />
      <div
        :for={{row, index} <- @backup_rows}
        class="grid grid-cols-1 items-end gap-3 rounded-lg border border-outline-variant p-4 sm:grid-cols-2 xl:grid-cols-[2fr_1fr_1fr_1fr_1fr_auto]"
        data-backup-model-row
      >
        <.dm_select
          name={field(index, "model_id")}
          label="Model"
          value={row["model_id"] || ""}
          options={row_choices(@model_choices, @saved, row["model_id"])}
        />
        <.dm_input
          name={field(index, "name")}
          label="Name"
          value={row["name"]}
          placeholder="Model name"
        />
        <.dm_select
          name={field(index, "reasoning_effort")}
          label="Think level"
          options={think_levels()}
          value={row["reasoning_effort"] || "medium"}
        />
        <.dm_select
          name={field(index, "context_window")}
          label="Context size (tokens)"
          value={to_string(row["context_window"] || "")}
          options={context_choices(@catalog, row["model_id"], row["context_window"])}
        />
        <.compact_ratio_input name={field(index, "compact_ratio")} value={row["compact_ratio"]} />
        <button
          type="submit"
          id={"agent-backup-remove-#{index}"}
          formnovalidate
          class="btn btn-ghost"
          aria-label={"Remove backup #{index + 1}"}
        >
          <.dm_mdi name="trash-can-outline" class="size-4" />
        </button>
      </div>
    </div>
    """
  end

  defp row_choices(choices, saved, id) do
    unavailable =
      if id not in [nil, ""] and not List.keymember?(choices, id, 0) do
        label =
          case Enum.find(saved, &(key(&1) == id)) do
            %{} = option -> "#{option["provider"]} / #{option["model"]}"
            nil -> id
          end

        [{id, label <> " (unavailable)"}]
      else
        []
      end

    [{"", "Select a model"} | unavailable ++ choices]
  end

  defp field(index, key), do: "model_options[backups][#{index}][#{key}]"

  def think_levels do
    Enum.map(AgentConfig.valid_reasoning_efforts(), fn
      "low" -> {"low", "Light"}
      "xhigh" -> {"xhigh", "XHigh"}
      effort -> {effort, String.capitalize(effort)}
    end)
  end

  def context_choices(catalog, id, selected) do
    inherited =
      case Enum.find(catalog, &(&1.id == id)) do
        %{context_window: context} -> "From Settings (#{context})"
        nil -> "From Settings"
      end

    value = to_string(selected || "")

    saved =
      if value != "" and not List.keymember?(@context_sizes, value, 0),
        do: [{value, "#{value} (saved)"}],
        else: []

    [{"", inherited} | @context_sizes ++ saved]
  end

  attr :name, :string, required: true
  attr :value, :any, default: nil

  def compact_ratio_input(assigns) do
    ~H"""
    <.dm_input
      type="number"
      name={@name}
      value={@value || ModelOptions.compact_ratio()}
      label="Compact ratio"
      min="0.45"
      max="0.95"
      step="any"
    />
    """
  end
end
