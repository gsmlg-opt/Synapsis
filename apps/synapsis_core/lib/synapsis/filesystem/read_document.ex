defmodule Synapsis.Filesystem.ReadDocument do
  @moduledoc false

  # Document signatures and MIME mappings adapted from file-type 22.1.1 (MIT).
  # Copyright (c) Sindre Sorhus <sindresorhus@gmail.com> (https://sindresorhus.com)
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

  @metadata_limit 1_024 * 1_024
  @entry_limit 1_024
  @oasis "application/vnd.oasis.opendocument."
  @openxml "application/vnd.openxmlformats-officedocument."
  @openxml_types ~w(wordprocessingml.document wordprocessingml.template spreadsheetml.sheet spreadsheetml.template presentationml.presentation presentationml.template presentationml.slideshow)
  @macro_types ~w(ms-word.document ms-excel.sheet ms-excel.template ms-powerpoint.presentation ms-powerpoint.template ms-powerpoint.slideshow)
  @asf_header Base.decode16!("3026B2758E66CF11A6D900AA0062CE6C")
  @asf_stream Base.decode16!("9107DCB7B7A9CF118EE600C00C205365")
  @asf_audio Base.decode16!("409E69F84D5BCF11A8FD00805F5C442B")
  @asf_video Base.decode16!("C0EF19BC4D5BCF11A8FD00805F5C442B")

  def mime(<<"%PDF", _::binary>>), do: "application/pdf"
  def mime(<<"!BDN", _::binary>>), do: "application/vnd.ms-outlook"

  def mime(<<magic::binary-4, _::binary>>) when magic in ["MSCF", "ISc("],
    do: "application/vnd.ms-cab-compressed"

  def mime(<<"ITSF", _::binary>>), do: "application/vnd.ms-htmlhelp"

  def mime(<<0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, _::binary>>),
    do: "application/x-cfb"

  def mime(<<@asf_header, _::binary-14, objects::binary>>), do: asf(objects, 512)
  def mime(<<"PK", 3, 4, _::binary>> = bytes), do: zip_document(bytes)

  def mime(<<_::64, version::binary-3, _::binary-23, "LP", _::binary>>)
      when version in [<<0, 0, 1>>, <<0, 0, 2>>, <<2, 0, 2>>] do
    "application/vnd.ms-fontobject"
  end

  def mime(_), do: nil

  defp asf(<<@asf_stream, size::little-64, type::binary-16, _::binary>>, left)
       when left > 0 and size >= 40 and type in [@asf_audio, @asf_video] do
    nil
  end

  defp asf(<<_guid::binary-16, size::little-64, body::binary>>, left) when left > 0 do
    if size >= 24 and size - 24 <= byte_size(body) do
      payload_size = size - 24
      <<_::binary-size(^payload_size), rest::binary>> = body
      asf(rest, left - 1)
    end
  end

  defp asf(_, _), do: "application/vnd.ms-asf"

  # A ZIP comment is at most 65535 bytes. Read a bounded central directory so
  # streaming-produced archives with data descriptors can use its entry sizes.
  defp zip_document(bytes) do
    size = byte_size(bytes)
    tail_size = min(size, 65_535 + 22)
    tail = binary_part(bytes, size - tail_size, tail_size)

    directory =
      tail
      |> :binary.matches(<<"PK", 5, 6>>)
      |> Enum.reverse()
      |> Enum.find_value(fn {offset, _} ->
        case binary_part(tail, offset, tail_size - offset) do
          <<"PK", 5, 6, 0::32, count::little-16, count::little-16, length::little-32,
            start::little-32, comment::little-16, _::binary-size(comment)>>
          when start + length == size - tail_size + offset ->
            {binary_part(bytes, start, min(length, @metadata_limit)), min(count, @entry_limit)}

          _ ->
            nil
        end
      end)

    with {entries, count} <- directory, do: scan(entries, count, bytes, MapSet.new())
  end

  defp scan(
         <<"PK", 1, 2, _::32, flags::little-16, method::little-16, _::64, compressed::little-32,
           expanded::little-32, n::little-16, x::little-16, c::little-16, _::64,
           offset::little-32, name::binary-size(n), _::binary-size(x), _::binary-size(c),
           rest::binary>>,
         count,
         bytes,
         markers
       )
       when count > 0 do
    if name in ["mimetype", "[Content_Types].xml"] do
      with true <-
             Bitwise.band(flags, 1) == 0 and compressed <= @metadata_limit and
               expanded <= @metadata_limit,
           data when is_binary(data) <- entry_data(bytes, offset, name, method, compressed),
           text when is_binary(text) <- decode(data, method),
           true <- byte_size(text) == expanded do
        document_type(name, text)
      else
        _ -> nil
      end
    else
      markers =
        case name do
          "Index/Document.iwa" -> MapSet.put(markers, :document)
          "Index/MasterSlide" <> _ -> MapSet.put(markers, :keynote)
          "Index/Tables/" <> _ -> MapSet.put(markers, :numbers)
          _ -> markers
        end

      scan(rest, count - 1, bytes, markers)
    end
  end

  defp scan(_, _, _, markers) do
    if :document in markers do
      cond do
        :keynote in markers -> "application/vnd.apple.keynote"
        :numbers in markers -> "application/vnd.apple.numbers"
        true -> "application/vnd.apple.pages"
      end
    end
  end

  defp entry_data(bytes, offset, name, method, size) do
    with <<_::binary-size(^offset), "PK", 3, 4, _::16, flags::little-16, ^method::little-16,
           _::128, n::little-16, extra::little-16, entry_name::binary-size(n),
           _::binary-size(extra), data::binary-size(^size), _::binary>> <- bytes,
         true <- entry_name == name and Bitwise.band(flags, 1) == 0 do
      data
    else
      _ -> nil
    end
  end

  defp decode(data, 0), do: data

  defp decode(data, 8) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, -15)
      text = inflate_chunks(z, data, [], 0)
      :ok = :zlib.inflateEnd(z)
      text
    catch
      :error, _ -> nil
    after
      :zlib.close(z)
    end
  end

  defp decode(_, _), do: nil

  defp inflate_chunks(z, input, acc, size) do
    {status, chunk} = :zlib.safeInflate(z, input)
    size = size + IO.iodata_length(chunk)

    cond do
      size > @metadata_limit -> nil
      status == :finished -> IO.iodata_to_binary(Enum.reverse([chunk | acc]))
      true -> inflate_chunks(z, <<>>, [chunk | acc], size)
    end
  end

  defp document_type("mimetype", text) do
    case text |> String.trim_leading("\uFEFF") |> String.trim() |> String.downcase() do
      @oasis <> type = mime
      when type in ~w(text text-template spreadsheet spreadsheet-template presentation presentation-template graphics graphics-template) ->
        mime

      _ ->
        nil
    end
  end

  defp document_type("[Content_Types].xml", xml) do
    case Regex.run(~r/ContentType\s*=\s*["'](application\/vnd\.[a-z0-9.-]+)\.main\+xml["']/i, xml) do
      [_, type] -> office_mime(String.downcase(type))
      _ -> nil
    end
  end

  defp office_mime(@openxml <> type = mime) when type in @openxml_types, do: mime

  defp office_mime("application/vnd.ms-word.template.macroenabledtemplate"),
    do: "application/vnd.ms-word.template.macroenabled.12"

  defp office_mime("application/vnd." <> type = mime) do
    if String.replace_suffix(type, ".macroenabled", "") in @macro_types and
         String.ends_with?(type, ".macroenabled"),
       do: mime <> ".12"
  end

  defp office_mime(_), do: nil
end
