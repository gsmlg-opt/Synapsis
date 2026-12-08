defmodule Synapsis.Filesystem.ReadImage do
  @moduledoc false

  # Image handling follows OpenClaw 488631c and Rastermill 0.4.0, MIT License.
  # Copyright (c) 2026 OpenClaw Foundation
  # Copyright (c) 2026 openclaw
  #
  # Permission is hereby granted, free of charge, to any person obtaining a copy
  # of this software and associated documentation files (the "Software"), to deal
  # in the Software without restriction, including without limitation the rights
  # to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
  # copies of the Software, and to permit persons to whom the Software is
  # furnished to do so, subject to the following conditions:
  #
  # The above copyright notice and this permission notice shall be included in all
  # copies or substantial portions of the Software.
  #
  # THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
  # IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
  # FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
  # AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
  # LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
  # OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
  # SOFTWARE.

  alias Vix.Vips.{Image, Operation}

  @loaders %{
    "image/jpeg" => :jpegload_buffer,
    "image/png" => :pngload_buffer,
    "image/webp" => :webpload_buffer,
    "image/gif" => :gifload_buffer
  }
  @max_pixels 25_000_000
  @max_axis 2_000
  # 4.5 MiB of Base64 allows exactly this many source bytes.
  @max_inline_bytes 3_538_944
  @vision_note "[Current model does not support images. The image will be omitted from this request.]"
  @convert_error "[Image omitted: could not be converted to a supported inline image format.]"
  @resize_error "[Image omitted: could not be resized below the inline image size limit.]"

  def mime(<<0xFF, 0xD8, 0xFF, 0xF7, _::binary>>), do: nil
  def mime(<<0xFF, 0xD8, 0xFF, _::binary>>), do: "image/jpeg"
  def mime(<<"GIF", _::binary>>), do: "image/gif"
  def mime(<<"RIFF", _::32, "WEBP", _::binary>>), do: "image/webp"

  def mime(<<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", _::binary>> = bytes) do
    <<_::64, chunks::binary>> = bytes
    unless animated_png?(chunks), do: "image/png"
  end

  def mime(<<"BM", size::little-32, _::32, offset::little-32, dib::little-32, data::binary>>)
      when offset >= 14 + dib and (size == 0 or (size >= 26 and offset < size)) do
    case {dib, data} do
      {12, <<_::32, 1::little-16, bits::little-16, _::binary>>}
      when bits in [1, 4, 8, 16, 24, 32] ->
        "image/bmp"

      {n, <<_::64, 1::little-16, bits::little-16, _::binary>>}
      when n in 40..124 and bits in [1, 4, 8, 16, 24, 32] ->
        "image/bmp"

      _ ->
        nil
    end
  end

  def mime(_), do: nil

  defp animated_png?(<<_::32, "acTL", _::binary>>), do: true
  defp animated_png?(<<_::32, "IDAT", _::binary>>), do: false

  defp animated_png?(
         <<length::32, _type::32, _chunk::binary-size(length), _crc::32, rest::binary>>
       ),
       do: animated_png?(rest)

  defp animated_png?(_), do: false

  def render(bytes, mime, opts, deadline) do
    prefix = Keyword.get(opts, :prefix, "")
    vision? = Keyword.get(opts, :model_has_vision, true)
    resize? = Keyword.get(opts, :auto_resize_images, true)
    result = prepare(bytes, mime, resize?, deadline)

    {type, hints, data} =
      case result do
        {:ok, data, type, hints} -> {type, hints, data}
        {:error, message} -> {mime, [message], nil}
      end

    notes = ["Read image file [#{type}]" | hints]
    notes = if vision?, do: notes, else: notes ++ [@vision_note]
    text = prefix <> Enum.join(notes, "\n")
    part = %{type: "text", text: text}

    if data && vision? do
      image = %{type: "image", data: Base.encode64(data), mimeType: type}
      {:ok, %{content: [part, image], details: %{kind: "image", content: text, mimeType: type}}}
    else
      {:ok, %{content: [part], details: %{kind: "text", content: text}}}
    end
  end

  defp prepare(bytes, "image/bmp", resize?, deadline) do
    timeout = max(1, deadline - System.monotonic_time(:millisecond))

    with {:ok, bitmap} <-
           Rasterling.decode(bytes,
             max_pixels: @max_pixels,
             max_bytes: byte_size(bytes),
             timeout: timeout
           ),
         {:ok, image} <-
           Image.new_from_binary(
             bitmap.pixels,
             bitmap.width,
             bitmap.height,
             4,
             :VIPS_FORMAT_UCHAR
           ),
         {:ok, png} <- Image.write_to_buffer(image, ".png") do
      finish(image, png, "image/png", resize?, ["[Image converted from image/bmp to image/png.]"])
    else
      _ -> {:error, @convert_error}
    end
  end

  # The model receives the captured original when resizing is disabled. This
  # branch never needs decoded pixels or the encoder's pixel budget.
  defp prepare(bytes, mime, false, _deadline), do: {:ok, bytes, mime, []}

  defp prepare(bytes, mime, resize?, _deadline) do
    with {:ok, {image, _}} <-
           apply(Operation, Map.fetch!(@loaders, mime), [bytes, [fail_on: :VIPS_FAIL_ON_ERROR]]),
         true <- Image.width(image) * Image.height(image) <= @max_pixels do
      finish(image, bytes, mime, resize?, [])
    else
      _ -> {:error, @resize_error}
    end
  end

  defp finish(image, bytes, mime, resize?, hints) do
    width = Image.width(image)
    height = Image.height(image)

    if resize? and (max(width, height) > @max_axis or byte_size(bytes) > @max_inline_bytes) do
      with {:ok, {oriented, _}} <- Operation.autorot(image) do
        original = {Image.width(oriented), Image.height(oriented)}

        max(width, height)
        |> resize_sides()
        |> Enum.reduce_while({:error, @resize_error}, fn side, _ ->
          with {:ok, small} <-
                 Operation.thumbnail_image(oriented, side, height: side, size: :VIPS_SIZE_DOWN),
               {:ok, data, type} <- encode(small) do
            displayed = {Image.width(small), Image.height(small)}
            {:halt, {:ok, data, type, hints ++ resized_hint(original, displayed)}}
          else
            _ -> {:cont, {:error, @resize_error}}
          end
        end)
      else
        _ -> {:error, @resize_error}
      end
    else
      {:ok, bytes, mime, hints}
    end
  end

  # Try full display resolution first, then progressively smaller dimensions
  # when lossless output or the model's JPEG quality levels exceed the byte cap.
  defp resize_sides(side) when side > @max_axis,
    do: [@max_axis, 1536, 1500, 1280, 1024, 1000, 800, 750, 500, 375, 250]

  defp resize_sides(side), do: [side | Enum.filter([1536, 1280, 1024, 800], &(&1 < side))]

  defp encode(image) do
    with {:ok, rgb} <- Operation.colourspace(image, :VIPS_INTERPRETATION_sRGB) do
      if transparent?(rgb) do
        encode_within_budget(rgb, "image/png", ".png", [[compression: 6], [compression: 9]])
      else
        options = for quality <- [80, 85, 70, 55, 40, 35], do: [Q: quality]
        encode_within_budget(rgb, "image/jpeg", ".jpg", options)
      end
    end
  end

  defp transparent?(image) do
    Image.has_alpha?(image) and
      with {:ok, alpha} <- Operation.extract_band(image, Image.bands(image) - 1),
           {:ok, {min, _}} <- Operation.min(alpha) do
        min < 255
      else
        _ -> true
      end
  end

  defp encode_within_budget(image, mime, suffix, options) do
    Enum.reduce_while(options, {:error, @resize_error}, fn opts, _ ->
      case Image.write_to_buffer(image, suffix, [strip: true] ++ opts) do
        {:ok, bytes} when byte_size(bytes) <= @max_inline_bytes -> {:halt, {:ok, bytes, mime}}
        _ -> {:cont, {:error, @resize_error}}
      end
    end)
  end

  defp resized_hint(size, size), do: []

  defp resized_hint({width, height}, {out_width, out_height}) do
    scale = :erlang.float_to_binary(width / out_width, decimals: 2)

    [
      "[Image: original #{width}x#{height}, displayed at #{out_width}x#{out_height}. Multiply coordinates by #{scale} to map to original image.]"
    ]
  end
end
