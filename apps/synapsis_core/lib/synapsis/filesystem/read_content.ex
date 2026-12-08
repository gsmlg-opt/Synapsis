defmodule Synapsis.Filesystem.ReadContent do
  @moduledoc "Decodes an immutable file snapshot and renders a model read result."

  alias Synapsis.Filesystem.{Local, ReadDocument, ReadImage, TextRead}

  @timeout 5_000
  @max_file 10 * 1_024 * 1_024
  @safe_integer 9_007_199_254_740_991

  def prepare(bytes, args, opts) do
    with true <- is_binary(bytes) and valid_args?(args) and valid_options?(opts),
         true <- byte_size(bytes) <= @max_file || {:error, :file_limit},
         now = System.monotonic_time(:millisecond),
         deadline = Keyword.get(opts, :deadline, now + @timeout),
         true <- (deadline - now) in 1..@timeout || {:error, :invalid_deadline} do
      Local.render_read_snapshot(deadline, fn -> render(bytes, args, opts, deadline) end)
    else
      false -> {:error, :invalid_input}
      error -> error
    end
  end

  defp render(bytes, args, opts, deadline) do
    cond do
      mime = ReadImage.mime(bytes) ->
        ReadImage.render(bytes, mime, opts, deadline)

      mime = ReadDocument.mime(bytes) ->
        text =
          Keyword.get(opts, :prefix, "") <>
            "Read did not return file contents because it detected a binary document [#{mime}]. " <>
            "Use an available document parser or converter, or convert the file to text, Markdown, or CSV, then read the converted file."

        {:ok, %{content: [%{type: "text", text: text}], details: %{kind: "text", content: text}}}

      true ->
        page_options =
          opts
          |> Keyword.take([:prefix, :max_bytes, :model_budget])
          |> Keyword.put(:source_bytes, byte_size(bytes))

        with {:ok, text} <-
               decode_text(
                 bytes,
                 Keyword.get(opts, :decode_mode, :local),
                 :os.type(),
                 opts[:windows_encoding]
               ),
             do: TextRead.page(text, args, page_options)
    end
  end

  @doc false
  def decode_text(<<0xFF, 0xFE, _::binary>> = bytes, :local, _, _),
    do: EncodingRs.decode(bytes, "utf-16le", bom: :strip, max_input_size: @max_file)

  def decode_text(<<0xFE, 0xFF, _::binary>> = bytes, :local, _, _),
    do: EncodingRs.decode(bytes, "utf-16be", bom: :strip, max_input_size: @max_file)

  def decode_text(bytes, :local, {:win32, _}, encoding) do
    case EncodingRs.decode(bytes, "utf-8",
           bom: :strip,
           on_error: :error,
           max_input_size: @max_file
         ) do
      {:error, :malformed_input} when is_nil(encoding) ->
        {:error, :windows_encoding_unresolved}

      {:error, :malformed_input} ->
        case EncodingRs.decode(bytes, encoding, bom: :strip, max_input_size: @max_file) do
          {:error, :unknown_encoding} -> {:ok, String.replace_invalid(bytes)}
          result -> result
        end

      result ->
        result
    end
  end

  def decode_text(bytes, _, _, _), do: {:ok, String.replace_invalid(bytes)}

  defp valid_args?(args) do
    is_map(args) and not is_struct(args) and Map.keys(args) -- ~w(offset cursor limit) == [] and
      Enum.all?(args, fn
        {"offset", n} -> is_integer(n) and n in 1..@safe_integer
        {"cursor", n} -> is_integer(n) and n in 0..@safe_integer
        {"limit", n} -> is_number(n)
      end)
  end

  @doc false
  def valid_options?(opts) do
    Keyword.keyword?(opts) and Enum.uniq_by(opts, &elem(&1, 0)) == opts and
      Enum.all?(opts, &valid_option?/1)
  end

  defp valid_option?({:deadline, deadline}), do: is_integer(deadline)
  defp valid_option?({:prefix, prefix}), do: is_binary(prefix) and String.valid?(prefix)
  defp valid_option?({:max_bytes, n}), do: is_integer(n) and n in 1..@safe_integer
  defp valid_option?({:model_budget, nil}), do: true

  defp valid_option?({:model_budget, %{maxChars: chars, maxContextChars: context} = budget}),
    do:
      not is_struct(budget) and map_size(budget) == 2 and is_number(chars) and
        is_number(context) and chars >= 0 and context >= 0

  defp valid_option?({name, value}) when name in [:model_has_vision, :auto_resize_images],
    do: is_boolean(value)

  defp valid_option?({:decode_mode, mode}), do: mode in [:local, :utf8]

  defp valid_option?({:windows_encoding, encoding}),
    do:
      is_binary(encoding) and String.valid?(encoding) and String.trim(encoding) != "" and
        not String.contains?(encoding, <<0>>)

  defp valid_option?(_), do: false
end
