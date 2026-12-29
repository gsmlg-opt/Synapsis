defmodule Synapsis.Samgita.SecretHub do
  @moduledoc """
  Read-only, operator-defined SecretHub references. A device is bound to an
  explicit service origin and local identity, never an event-supplied path.
  """
  defp settings, do: Application.get_env(:synapsis_data, :samgita_secrethub, %{})
  def managed?(field), do: Map.has_key?(settings(), to_string(field))

  def base_url(default), do: Map.get(settings(), "base_url", default)

  def sigma_configured?(id, url) do
    match?(%{"url" => ^url, "ref" => %{}}, get_in(settings(), ["sigma", id]))
  end

  def service(kind, url) do
    refs = settings()

    if is_binary(url) and refs["base_url"] == url,
      do: read(refs[to_string(kind)]),
      else: unavailable()
  end

  def device(entry) do
    refs = settings()
    key = entry["source_kind"] <> ":" <> entry["source_id"]

    if is_binary(entry["base_url"]) and entry["base_url"] == refs["base_url"],
      do: read(get_in(refs, ["devices", key])),
      else: unavailable()
  end

  def sigma(id, url) do
    case get_in(settings(), ["sigma", id]) do
      %{"url" => ^url, "ref" => ref} when is_binary(url) -> read(ref)
      _ -> unavailable()
    end
  end

  def github, do: read(settings()["github"])

  defp read(%{"path" => path, "field" => field} = ref)
       when is_binary(path) and is_binary(field) do
    with {:ok, %{data: %{^field => value}, version: version}} <-
           SecretHub.SDK.get_secret(path, timeout: 2500),
         true <- not Map.has_key?(ref, "version") or ref["version"] == version,
         true <- is_binary(value) and byte_size(value) in 1..8192,
         false <- String.contains?(value, ["\r", "\n", <<0>>]) do
      {:ok, value}
    else
      _ -> unavailable()
    end
  rescue
    _ -> unavailable()
  catch
    :exit, _ -> unavailable()
  end

  defp read(_), do: unavailable()
  defp unavailable, do: {:error, :credential_unavailable}
end
