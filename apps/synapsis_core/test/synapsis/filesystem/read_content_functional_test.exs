defmodule Synapsis.Filesystem.ReadContentFunctionalTest do
  use ExUnit.Case, async: false
  @moduletag :functional

  alias Synapsis.Filesystem.{Local, ReadContent}

  @moduletag :tmp_dir
  @png "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/p9sAAAAASUVORK5CYII="
  @pdf_advice "Read did not return file contents because it detected a binary document [application/pdf]. Use an available document parser or converter, or convert the file to text, Markdown, or CSV, then read the converted file."

  # Frozen ordinary source vectors; no production function constructs an oracle.
  # Default local UTF16 decoding: windows-encoding.ts:177-214. Output text and
  # image/document details: pinned read.ts:75-87,470-510,542-546,604-612.
  test "real local decoder handles UTF16 BOMs replacement and source-byte empty notices" do
    rows = [
      {<<255, 254, 104, 0, 105, 0, 10, 0>>, "hi\n"},
      {<<254, 255, 0, 104, 0, 105, 0, 10>>, "hi\n"},
      {<<99, 97, 102, 233, 10>>, "caf\uFFFD\n"},
      {"\uFEFFhello\r\nworld\r", "hello\nworld\r"},
      {<<255, 254, 0, 216, 65, 0, 255>>, "�A�"},
      {<<226, 130, 65>>, "�A"},
      {<<255, 254>>, "File contains no readable text (2 bytes)."}
    ]

    for {bytes, text} <- rows do
      expected = text_result(text)
      assert {:ok, ^expected} = ReadContent.prepare(bytes, %{}, [])
    end
  end

  test "Windows local decoding prioritizes BOM and valid UTF8 before the configured codepage" do
    windows = {:win32, :nt}

    assert {:ok, "中文"} =
             ReadContent.decode_text(<<0xD6, 0xD0, 0xCE, 0xC4>>, :local, windows, "GBK")

    assert {:ok, "日本"} =
             ReadContent.decode_text(<<0x93, 0xFA, 0x96, 0x7B>>, :local, windows, "Shift_JIS")

    assert {:ok, "€"} = ReadContent.decode_text(<<0x80>>, :local, windows, "windows-1252")

    assert {:ok, "文"} =
             ReadContent.decode_text(<<0xFF, 0xFE, 0x87, 0x65>>, :local, windows, "GBK")

    assert {:ok, "✓"} = ReadContent.decode_text("\uFEFF✓", :local, windows, "GBK")
    assert {:ok, "�"} = ReadContent.decode_text(<<0xFF>>, :local, windows, "unknown-label")

    assert {:error, :windows_encoding_unresolved} =
             ReadContent.decode_text(<<0xFF>>, :local, windows, nil)

    assert {:ok, "�"} = ReadContent.decode_text(<<0x80>>, :utf8, windows, "windows-1252")
  end

  test "pages decoded text once with exact continuation UTF16 cursor and verbatim prefix" do
    expected = %{
      content: [
        %{
          type: "text",
          text: "Resolved.\ntwo\n\n[1 more line in file. Use offset=3 to continue.]"
        }
      ],
      details: %{
        kind: "truncated",
        content: "two",
        continuation: %{kind: "line", offset: 3, limit: 1},
        truncation: %{
          truncated: true,
          truncatedBy: "lines",
          totalLines: 3,
          totalBytes: 3,
          outputLines: 1,
          outputBytes: 3,
          lastLinePartial: false,
          firstLineExceedsLimit: false,
          maxLines: 1,
          maxBytes: 51_190
        }
      }
    }

    assert {:ok, ^expected} =
             ReadContent.prepare(
               "\uFEFFone\r\ntwo\r\nthree\r\n",
               %{"offset" => 2, "limit" => 1},
               prefix: "Resolved.\n"
             )

    expected_cursor = %{
      content: [%{type: "text", text: "Frame:中B\n尾\n"}],
      details: %{kind: "text", content: "中B\n尾\n"}
    }

    assert {:ok, ^expected_cursor} =
             ReadContent.prepare(
               "A😀中B\n尾\n",
               %{"cursor" => 3},
               prefix: "Frame:",
               decode_mode: :utf8
             )
  end

  test "Local captures real immutable bytes and present optional files without changing source files",
       ctx do
    rows = [
      {"utf16.bin", <<255, 254, 104, 0, 105, 0, 10, 0>>, text_result("hi\n")},
      {"picture.bin", Base.decode64!(@png), image_result(@png, "Read image file [image/png]")}
    ]

    for {name, bytes, expected} <- rows do
      target = Path.join(ctx.tmp_dir, name)
      File.write!(target, bytes)
      original = File.stat!(target)

      assert {:ok, ^expected} =
               Local.read_file(ctx.tmp_dir, name, %{"optional" => true}, [])

      assert File.read!(target) == bytes

      assert Map.take(File.stat!(target), [:inode, :mtime, :ctime, :size]) ==
               Map.take(original, [:inode, :mtime, :ctime, :size])
    end
  end

  test "image and byte-detected document framing becomes complete source details" do
    image_text = "Image frame.\nRead image file [image/png]"
    expected_image = image_result(@png, image_text)

    assert {:ok, ^expected_image} =
             ReadContent.prepare(
               Base.decode64!(@png),
               %{},
               prefix: "Image frame.\n",
               auto_resize_images: false
             )

    omitted =
      text_result(
        "Image frame.\nRead image file [image/png]\n[Current model does not support images. The image will be omitted from this request.]"
      )

    assert {:ok, ^omitted} =
             ReadContent.prepare(
               Base.decode64!(@png),
               %{},
               prefix: "Image frame.\n",
               model_has_vision: false
             )

    expected_pdf = text_result("Document frame:" <> @pdf_advice)

    assert {:ok, ^expected_pdf} =
             ReadContent.prepare(
               "%PDF-1.7\n1 0 obj\n<<>>\nendobj\n%%EOF",
               %{},
               prefix: "Document frame:"
             )
  end

  test "BMP is converted even without resize, large opaque images scale within the inline limits" do
    alias Vix.Vips.Image

    bmp =
      Base.decode64!(
        "Qk06AAAAAAAAADYAAAAoAAAAAQAAAAEAAAABABgAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAD/AA=="
      )

    assert {:ok, %{content: [note, png]}} =
             ReadContent.prepare(bmp, %{}, auto_resize_images: false)

    assert note.text =~ "[Image converted from image/bmp to image/png.]"
    assert png.mimeType == "image/png"
    assert {:ok, bitmap} = png.data |> Base.decode64!() |> Image.new_from_buffer()
    assert {Image.width(bitmap), Image.height(bitmap)} == {1, 1}

    {:ok, source} = Image.build_image(3000, 1500, [40, 60, 80])
    {:ok, original} = Image.write_to_buffer(source, ".png")
    assert {:ok, %{content: [note, jpeg]}} = ReadContent.prepare(original, %{}, [])
    assert note.text =~ "original 3000x1500, displayed at 2000x1000"
    assert jpeg.mimeType == "image/jpeg"
    assert byte_size(jpeg.data) <= 4_718_592
    assert {:ok, small} = jpeg.data |> Base.decode64!() |> Image.new_from_buffer()
    assert {Image.width(small), Image.height(small)} == {2000, 1000}
  end

  test "reduces noisy transparent images until their PNG attachment fits the Base64 budget" do
    alias Vix.Vips.Image
    # A fixed AES counter stream makes all four channels high entropy.
    pixels =
      :crypto.crypto_one_time(
        :aes_128_ctr,
        <<0::128>>,
        <<0::128>>,
        :binary.copy(<<0>>, 1100 * 850 * 4),
        true
      )

    {:ok, rgba} = Image.new_from_binary(pixels, 1100, 850, 4, :VIPS_FORMAT_UCHAR)
    {:ok, source} = Image.write_to_buffer(rgba, ".png", compression: 0)
    assert byte_size(source) > 3_538_944

    assert {:ok, %{content: [_, %{mimeType: "image/png", data: data}]}} =
             ReadContent.prepare(source, %{}, [])

    assert byte_size(data) <= 4_718_592
    {:ok, resized} = data |> Base.decode64!() |> Image.new_from_buffer()
    assert Image.width(resized) < 1100
    assert Image.has_alpha?(resized)
  end

  test "retains inline GIF and WebP bytes, including when the name has no extension" do
    images = [
      {"image/gif", "R0lGODlhAQABAIABAP///wAAACwAAAAAAQABAAACAkQBADs="},
      {"image/webp", "UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA=="}
    ]

    for {mime, data} <- images do
      assert {:ok, %{content: [_, %{type: "image", mimeType: ^mime, data: ^data}]}} =
               ReadContent.prepare(Base.decode64!(data), %{}, [])
    end
  end

  test "identifies an Office document from its compressed manifest" do
    mime = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"

    xml =
      ~s(<Types><Override PartName="/word/document.xml" ContentType="#{mime}.main+xml"/></Types>)

    {:ok, {_, zip}} =
      :zip.create(
        ~c"example.zip",
        [{~c"[Content_Types].xml", xml}, {~c"word/document.xml", "<document/>"}],
        [:memory]
      )

    assert {:ok, %{content: [%{type: "text", text: text}]}} = ReadContent.prepare(zip, %{}, [])
    assert text =~ "binary document [#{mime}]"
  end

  test "damaged images omit the attachment and expired deadlines reject work" do
    assert {:ok, %{content: [%{type: "text", text: note}]}} =
             ReadContent.prepare(<<255, 216, 255>>, %{}, [])

    assert note =~ "Image omitted"

    assert {:error, :invalid_deadline} =
             ReadContent.prepare("file", %{}, deadline: System.monotonic_time(:millisecond) - 1)
  end

  test "disabling resize preserves a complete 30-megapixel PNG within the capture byte limit" do
    # Grayscale, one bit per pixel, one filter byte per scanline.
    scanlines = :binary.copy(<<0>>, 751 * 5000)

    over_pixel_limit =
      <<137, 80, 78, 71, 13, 10, 26, 10>> <>
        png_chunk("IHDR", <<6000::32, 5000::32, 1, 0, 0, 0, 0>>) <>
        png_chunk("IDAT", :zlib.compress(scanlines)) <> png_chunk("IEND", <<>>)

    assert {:ok, %{content: [%{type: "text", text: note}]}} =
             ReadContent.prepare(over_pixel_limit, %{}, [])

    assert note =~ "Image omitted"
    original = Base.encode64(over_pixel_limit)

    assert {:ok, %{content: [_, %{mimeType: "image/png", data: ^original}]}} =
             ReadContent.prepare(over_pixel_limit, %{}, auto_resize_images: false)
  end

  defp png_chunk(type, bytes),
    do: <<byte_size(bytes)::32, type::binary, bytes::binary, :erlang.crc32([type, bytes])::32>>

  defp text_result(text),
    do: %{content: [%{type: "text", text: text}], details: %{kind: "text", content: text}}

  defp image_result(data, text),
    do: %{
      content: [%{type: "text", text: text}, %{type: "image", data: data, mimeType: "image/png"}],
      details: %{kind: "image", content: text, mimeType: "image/png"}
    }
end
