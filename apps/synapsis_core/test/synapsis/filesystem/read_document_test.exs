defmodule Synapsis.Filesystem.ReadDocumentTest do
  use ExUnit.Case, async: true

  alias Synapsis.Filesystem.ReadDocument

  test "recognizes document signatures from bytes" do
    for {header, mime} <- [
          {"%PDF-1.7\n", "application/pdf"},
          {Base.decode16!("D0CF11E0A1B11AE1"), "application/x-cfb"},
          {"!BDN", "application/vnd.ms-outlook"},
          {"MSCF", "application/vnd.ms-cab-compressed"},
          {"ISc(", "application/vnd.ms-cab-compressed"},
          {"ITSF", "application/vnd.ms-htmlhelp"},
          {<<0::64, 0, 0, 2, 0::184, "LP">>, "application/vnd.ms-fontobject"}
        ] do
      assert ReadDocument.mime(header <> :binary.copy(<<0>>, 256)) == mime
    end

    refute ReadDocument.mime("an ordinary document.txt")
  end

  test "recognizes generic ASF but leaves audio and video streams to the ordinary read path" do
    header = Base.decode16!("3026B2758E66CF11A6D900AA0062CE6C")
    stream = Base.decode16!("9107DCB7B7A9CF118EE600C00C205365")

    assert ReadDocument.mime(<<header::binary, 30::little-64, 0::little-32, 1, 2>>) ==
             "application/vnd.ms-asf"

    for type <- ["409E69F84D5BCF11A8FD00805F5C442B", "C0EF19BC4D5BCF11A8FD00805F5C442B"] do
      object = <<stream::binary, 40::little-64, Base.decode16!(type)::binary>>

      refute ReadDocument.mime(
               <<header::binary, 70::little-64, 1::little-32, 1, 2, object::binary>>
             )
    end
  end

  test "classifies Office manifests with stored and deflated ZIP entries" do
    for {kind, expected} <- [
          {"openxmlformats-officedocument.wordprocessingml.document",
           "openxmlformats-officedocument.wordprocessingml.document"},
          {"openxmlformats-officedocument.spreadsheetml.sheet",
           "openxmlformats-officedocument.spreadsheetml.sheet"},
          {"openxmlformats-officedocument.presentationml.presentation",
           "openxmlformats-officedocument.presentationml.presentation"},
          {"ms-excel.sheet.macroEnabled", "ms-excel.sheet.macroenabled.12"},
          {"ms-word.template.macroEnabledTemplate", "ms-word.template.macroenabled.12"}
        ],
        method <- [:all, []] do
      bytes = archive([{"[Content_Types].xml", manifest(kind)}], compress: method)
      assert ReadDocument.mime(bytes) == "application/vnd." <> expected
    end
  end

  test "classifies OpenDocument and iWork entries without a filename hint" do
    mime = "application/vnd.oasis.opendocument.text"

    assert ReadDocument.mime(archive([{"mimetype", "\uFEFF" <> String.upcase(mime) <> "\n"}])) ==
             mime

    for {name, kind} <- [
          {"Index/CalculationEngine.iwa", "pages"},
          {"Index/MasterSlide-1.iwa", "keynote"},
          {"Index/Tables/Table.iwa", "numbers"}
        ] do
      assert ReadDocument.mime(archive([{"Index/Document.iwa", ""}, {name, ""}])) ==
               "application/vnd.apple." <> kind
    end
  end

  test "ordinary ZIPs, unknown content types, and oversized manifests stay unclassified" do
    refute ReadDocument.mime(archive([{"word/document.xml", "<document/>"}]))
    refute ReadDocument.mime(archive([{"[Content_Types].xml", manifest("ms-word.unrecognized")}]))
    refute ReadDocument.mime(archive([{"[Content_Types].xml", manifest("ms-visio.drawing")}]))

    refute ReadDocument.mime(
             archive([
               {"[Content_Types].xml",
                :binary.copy(" ", 1_024 * 1_024) <> manifest("ms-excel.sheet.macroEnabled")}
             ])
           )
  end

  defp manifest(kind) do
    ~s(<Types><Override PartName="/main.xml" ContentType="application/vnd.#{kind}.main+xml"/></Types>)
  end

  defp archive(entries, opts \\ []) do
    entries = Enum.map(entries, fn {name, bytes} -> {String.to_charlist(name), bytes} end)
    {:ok, {_name, archive}} = :zip.create(~c"fixture.zip", entries, [:memory | opts])
    archive
  end
end
