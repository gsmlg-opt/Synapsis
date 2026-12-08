defmodule Synapsis.Filesystem.PlannerEffectFunctionalTest do
  use ExUnit.Case, async: false
  @moduletag :functional

  alias Synapsis.Filesystem.Local
  alias Synapsis.Filesystem.Planner

  @moduletag :tmp_dir

  # Frozen from complete pinned original modules and the genuine batch201 fixture
  # before batch203 production implementation. No production result builds an oracle.
  @fixture Path.expand(
             "../../../../synapsis_agent/test/fixtures/openclaw/488631c/edit-plans.json",
             __DIR__
           )
  @fixture_sha256 "a8336d1ff91930d238e08569fc1fb5ed23f6a542cf6dd90d9a758be1f6f604f0"
  @reference_commit "488631c18fae7cc541ba8fc8beff6cbb0438787b"
  @ordinary_ids ~w(original-snapshot reversed-request unicode-utf16 identical-noop normalized-noop bom-crlf line-ending-style fuzzy-preserves-untouched write-create write-overwrite)

  setup_all do
    fixture_bytes = File.read!(@fixture)
    assert sha256(fixture_bytes) == @fixture_sha256
    fixture = Formata.JSON.decode!(fixture_bytes)
    assert fixture["reference"]["commit"] == @reference_commit
    assert Enum.map(fixture["cases"], & &1["id"]) == @ordinary_ids

    on_exit(fn -> assert File.read!(@fixture) == fixture_bytes end)
    {:ok, fixture: fixture}
  end

  test "real file edits preserve source envelopes, original-snapshot semantics and persisted bytes",
       %{
         tmp_dir: root,
         fixture: fixture
       } do
    for row <- fixture["cases"], row["kind"] == "edit" do
      directory = Path.join(root, row["id"])
      File.mkdir_p!(directory)
      target = Path.join(directory, "edit.txt")
      input = row["input"]
      plan = row["result"]
      File.write!(target, input["content"])

      expected =
        if plan["changed"] do
          %{
            content: [
              %{
                type: "text",
                text: "Successfully replaced #{plan["editCount"]} block(s) in edit.txt."
              }
            ],
            details: Map.put(receipt(plan["receipt"]), :changed, true)
          }
        else
          %{content: [%{type: "text", text: plan["message"]}], details: %{changed: false}}
        end

      assert {:ok, actual} =
               Local.edit_text(directory, "edit.txt", input["edits"])

      assert actual == expected, row["id"]
      expected_bytes = if plan["changed"], do: plan["content"], else: input["content"]
      assert File.read!(target) == expected_bytes, row["id"]
      assert File.stat!(target).type == :regular
    end
  end

  test "real file create and overwrite retain genuine complete receipts and byte-count messages",
       %{
         tmp_dir: root,
         fixture: fixture
       } do
    for row <- fixture["cases"], row["kind"] == "write" do
      directory = Path.join(root, row["id"])
      File.mkdir_p!(directory)
      target = Path.join(directory, "write.txt")
      input = row["input"]
      if Map.has_key?(input, "beforeText"), do: File.write!(target, input["beforeText"])

      expected = %{
        content: [%{type: "text", text: "Successfully wrote 4 bytes to write.txt"}],
        details:
          row["result"]
          |> receipt()
          |> Map.merge(%{changed: true, created: input["created"]})
      }

      assert {:ok, actual} =
               Local.write_text(directory, "write.txt", input["content"])

      assert actual == expected, row["id"]
      assert File.read!(target) == "new\n"
      assert File.stat!(target).type == :regular
    end
  end

  test "ambiguous, missing, overlapping and partial Unicode matches leave the original intact", %{
    tmp_dir: root
  } do
    target = Path.join(root, "edit.txt")
    source = "aaa oﬃce"
    File.write!(target, source)

    for spans <- [["aa"], ["missing"], ["aaa", "aa "], ["of"]] do
      edits = Enum.map(spans, &%{"oldText" => &1, "newText" => "x"})
      assert {:error, :conflict} = Local.edit_text(root, "edit.txt", edits)
      assert File.read!(target) == source
    end

    assert {:error, :invalid_input} =
             Local.edit_text(root, "edit.txt", [%{"oldText" => "", "newText" => "x"}])

    assert File.read!(target) == source
  end

  test "fuzzy edits reject normalization that combines separate source graphemes", %{
    tmp_dir: root
  } do
    target = Path.join(root, "edit.txt")
    original = "ㄱㅏ\nﬃ"
    File.write!(target, original)

    for old <- ["가", "ffi"] do
      assert {:error, :conflict} =
               Local.edit_text(root, "edit.txt", [%{"oldText" => old, "newText" => "R"}])

      assert File.read!(target) == original
    end
  end

  test "a batch larger than the file budget leaves the original intact", %{tmp_dir: root} do
    target = Path.join(root, "edit.txt")
    File.write!(target, "abc")
    replacement = String.duplicate("x", 6 * 1_024 * 1_024)
    edits = Enum.map(["a", "b"], &%{"oldText" => &1, "newText" => replacement})
    assert {:error, :file_limit} = Local.edit_text(root, "edit.txt", edits)
    assert File.read!(target) == "abc"
  end

  test "a text write exceeding the line diff budget still persists", %{tmp_dir: root} do
    old = String.duplicate("old\n", 12_000)
    new = String.duplicate("new\n", 12_000)
    target = Path.join(root, "write.txt")
    File.write!(target, old)

    assert {:ok, %{details: %{changed: true, created: false} = details}} =
             Local.write_text(root, "write.txt", new)

    refute Map.has_key?(details, :patch)
    assert File.read!(target) == new
  end

  test "the patch quotes filenames, separates distant hunks and marks a missing final LF" do
    before = Enum.map_join(1..20, "\n", &Integer.to_string/1)

    after_text =
      before |> String.replace_prefix("1", "one") |> String.replace_suffix("20", "twenty")

    assert {:ok, %{"diff" => display, "firstChangedLine" => 1, "patch" => patch}} =
             Planner.plan("write_diff", %{
               "path" => "中.txt",
               "beforeText" => before,
               "content" => after_text
             })

    assert String.starts_with?(patch, ~S(--- "\344\270\255.txt"))
    assert patch =~ "@@ -1,5 +1,5 @@"
    assert patch =~ "@@ -16,5 +16,5 @@"
    assert patch =~ "-20\n\\ No newline at end of file\n+twenty\n\\ No newline at end of file\n"
    assert display =~ "\n    ...\n"
  end

  # W3 comes directly from write.ts's same-byte precheck and textResult, rather
  # than pretending a pure write-diff fixture observed a tool-level no-op.
  test "identical write returns the source no-op envelope and retains exact bytes", %{
    tmp_dir: root
  } do
    target = Path.join(root, "write.txt")
    File.write!(target, "new\n")

    expected = %{
      content: [
        %{
          type: "text",
          text: "No changes made to write.txt. The file already has identical content."
        }
      ],
      details: %{changed: false}
    }

    assert {:ok, ^expected} =
             Local.write_text(root, "write.txt", "new\n")

    assert File.read!(target) == "new\n"
    assert File.stat!(target).type == :regular
  end

  test "internal domain writes and zero-based read pages retain their existing contract", %{
    tmp_dir: root
  } do
    assert {:ok, %{status: "created", path: "domain.txt", bytes: 14}} =
             Local.perform(root, :file_write, %{
               "path" => "domain.txt",
               "content" => "one\ntwo\nthree\n"
             })

    assert File.read!(Path.join(root, "domain.txt")) == "one\ntwo\nthree\n"

    assert {:ok,
            %{
              path: "domain.txt",
              content: "two\n",
              offset: 1,
              next_offset: 2,
              truncated: true,
              partial_line: false
            }} =
             Local.perform(root, :file_read, %{
               "path" => "domain.txt",
               "offset" => 1,
               "limit" => 1
             })
  end

  defp receipt(%{"diff" => diff, "patch" => patch, "firstChangedLine" => first} = receipt) do
    assert map_size(receipt) == 3
    %{diff: diff, patch: patch, firstChangedLine: first}
  end

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
