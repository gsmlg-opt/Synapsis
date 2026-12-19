defmodule Synapsis.Provider.Transport.OpenAI do
  @moduledoc """
  OpenAI-compatible model-discovery and default-endpoint helper.

  Supports: OpenAI, Ollama, OpenRouter, Groq, DeepSeek, vLLM, Azure, and any
  OpenAI-compatible endpoint via configurable `base_url`.

  `Synapsis.Provider.Adapter` owns HTTP completion and streaming for Chat
  Completions. Request, response, error, and SSE semantics live in
  `Backplane.AiProtocol.Codec`; this module does not implement a provider
  stream callback or an OpenAI Responses client.
  """

  @default_base_url "https://api.openai.com"

  @doc "Fetch available models from the provider."
  def fetch_models(config) do
    base_url = config[:base_url] || config["base_url"] || @default_base_url
    headers = auth_headers(config)

    url = models_url(base_url, config)

    # TODO(upstream): gsmlg-opt/backplane#73 - distinguish unavailable auth state from HTTP 401.
    case Synapsis.Provider.Transport.HTTP.json(url, headers: headers, timeout: 60_000) do
      {:ok, %{status: 200, body: body}} ->
        with {:ok, models} <- decode_models(body, url),
             true <- Enum.all?(models, &valid_model?/1) do
          {:ok, Enum.map(models, &model_descriptor/1)}
        else
          _ -> {:error, :invalid_models_response}
        end

      {:ok, %{status: status}} ->
        {:error, "HTTP #{status}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Default base URL for OpenAI API."
  def default_base_url, do: @default_base_url

  @doc "Decode dedicated Backplane catalogs into model records, or retain a generic model list."
  def decode_models(body, url) do
    if String.ends_with?(URI.parse(url).path || "", "/model-catalog/synapsis") do
      decode_catalog(body)
    else
      case body do
        %{"data" => models} when is_list(models) -> {:ok, models}
        _ -> {:error, :invalid_models_response}
      end
    end
  end

  defp decode_catalog(%{"models" => models}) when is_list(models) do
    if Enum.all?(models, &valid_catalog_model?/1) and
         length(Enum.uniq_by(models, & &1["slug"])) == length(models) do
      {:ok, Enum.map(models, &catalog_descriptor/1)}
    else
      {:error, :invalid_models_response}
    end
  end

  defp decode_catalog(_body), do: {:error, :invalid_models_response}

  defp valid_catalog_model?(%{"slug" => slug} = model) when is_binary(slug) do
    String.trim(slug) != "" and
      (is_nil(model["display_name"]) or is_binary(model["display_name"])) and
      (is_nil(model["context_window"]) or
         (is_integer(model["context_window"]) and model["context_window"] > 0)) and
      (is_nil(model["input_modalities"]) or
         (is_list(model["input_modalities"]) and
            Enum.all?(model["input_modalities"], &(is_binary(&1) and String.trim(&1) != ""))))
  end

  defp valid_catalog_model?(_model), do: false

  defp catalog_descriptor(model) do
    %{
      "id" => model["slug"],
      "name" => model["display_name"],
      "context_window" => model["context_window"],
      "input" => model["input_modalities"]
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp valid_model?(%{"id" => id}) when is_binary(id), do: String.trim(id) != ""
  defp valid_model?(_model), do: false

  defp model_descriptor(model) do
    descriptor = %{
      id: model["id"],
      name: model["name"] || model["id"],
      context_window:
        model["context_length"] || model["context_window"] || default_context_window(model["id"])
    }

    if is_list(model["input"]),
      do: Map.put(descriptor, :input, model["input"]),
      else: descriptor
  end

  defp default_context_window(model) do
    case Synapsis.Provider.ModelRegistry.get(model) do
      {:ok, metadata} -> metadata.context_window
      {:error, :unknown} -> 256_000
    end
  end

  @doc "Build the discovery URL for an OpenAI-compatible provider or Backplane catalog."
  def models_url(base_url, config) do
    base_url = String.trim_trailing(to_string(base_url), "/")
    type = config[:type] || config["type"]
    backplane? = backplane?(config)

    # Backplane catalogs use the versioned API base. Generic openai_compat
    # providers can serve /models directly. discover_models only bypasses cache.
    api_base_url =
      if (type == "openai_compat" and not backplane?) or String.ends_with?(base_url, "/v1"),
        do: base_url,
        else: "#{base_url}/v1"

    path = URI.parse(api_base_url).path || ""
    named_endpoint? = Regex.match?(~r{(?:^|/)endpoints/[^/]+/v1$}, path)

    if backplane? and not named_endpoint?,
      do: "#{api_base_url}/model-catalog/synapsis",
      else: "#{api_base_url}/models"
  end

  defp backplane?(config) do
    (config[:preset] || config["preset"]) == "backplane" or
      (config[:managed_by] || config["managed_by"]) == "backplane" or
      not is_nil(config[:backplane_source_id] || config["backplane_source_id"])
  end

  defp auth_headers(config) do
    api_key = config[:api_key] || config["api_key"]

    if api_key not in [nil, ""] do
      [{"authorization", "Bearer #{api_key}"}]
    else
      []
    end
  end
end
