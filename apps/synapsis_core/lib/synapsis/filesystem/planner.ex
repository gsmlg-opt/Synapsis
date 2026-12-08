defmodule Synapsis.Filesystem.Planner do
  @moduledoc """
  Plans text mutations against one immutable snapshot. Match and splice offsets
  are UTF-8 byte offsets. The caller owns path authorization and persistence.
  """

  # Edit matching and line-ending restoration adapted from OpenClaw 488631c (MIT).
  # See priv/licenses/filesystem-planner.txt for the complete notice.
  alias Synapsis.Filesystem.Planner.Diff

  @max_file 10 * 1_024 * 1_024

  def plan("edit", %{"path" => path, "content" => content, "edits" => edits})
      when is_binary(path) and is_binary(content) and is_list(edits) and edits != [] do
    {bom, original} =
      case content do
        <<"\uFEFF", text::binary>> -> {"\uFEFF", text}
        _ -> {"", content}
      end

    base = normalize_lf(original)

    with {:ok, matches} <- match_edits(base, edits) do
      {noops, real} = Enum.split_with(matches, & &1.noop)

      with :ok <- disjoint(noops),
           :ok <- disjoint(Enum.filter(noops, & &1.exact) ++ real),
           :ok <- size_budget(real, byte_size(base) + byte_size(bom)) do
        ordered = Enum.sort_by(real, & &1.start)
        result = splice(base, ordered)

        cond do
          real == [] ->
            noop(path, "The replacement text is identical to the original.")

          result == base ->
            noop(path, "The replacement produced identical content.")

          true ->
            final =
              if String.contains?(original, "\r"),
                do: restore_line_endings(original, ordered),
                else: result

            # Adjacent replacements can bring a CR and LF together across a splice.
            # They must still describe the very same normalized edit we planned.
            if normalize_lf(final) == result do
              {:ok,
               %{
                 "changed" => true,
                 "content" => bom <> final,
                 "editCount" => length(real),
                 "receipt" => Diff.build(path, base, result)
               }}
            else
              {:error, :conflict}
            end
        end
      end
    end
  end

  def plan("write_diff", %{"path" => path, "content" => text} = input)
      when is_binary(path) and is_binary(text),
      do: {:ok, Diff.write(input)}

  def plan(_, _), do: {:error, :invalid_input}

  defp noop(path, reason),
    do: {:ok, %{"changed" => false, "message" => "No changes made to #{path}. #{reason}"}}

  defp normalize_lf(text), do: String.replace(text, ["\r\n", "\r"], "\n")

  defp match_edits(base, edits) do
    Enum.reduce_while(edits, {:ok, [], nil}, fn edit, {:ok, matches, cache} ->
      with %{"oldText" => old, "newText" => new}
           when is_binary(old) and old != "" and is_binary(new) <- edit,
           {:ok, start, stop, exact, cache} <- locate(base, normalize_lf(old), cache) do
        match = %{
          start: start,
          stop: stop,
          replacement: normalize_lf(new),
          exact: exact,
          noop: old == new
        }

        {:cont, {:ok, [match | matches], cache}}
      else
        {:error, _} = error -> {:halt, error}
        _ -> {:halt, {:error, :invalid_input}}
      end
    end)
    |> case do
      {:ok, matches, _cache} -> {:ok, matches}
      error -> error
    end
  end

  defp unique_match(text, target) do
    case :binary.match(text, target) do
      {at, size} ->
        # Count overlapping matches as ambiguous too, e.g. "aa" in "aaa".
        start = at + 1

        case :binary.match(text, target, scope: {start, byte_size(text) - start}) do
          :nomatch -> {:ok, at, at + size}
          _ -> {:error, :conflict}
        end

      :nomatch ->
        :nomatch
    end
  end

  defp locate(base, old, cache) do
    case unique_match(base, old) do
      {:ok, start, stop} ->
        {:ok, start, stop, true, cache}

      :nomatch ->
        cache = cache || fuzzy_lines(base)
        target = fuzzy(old)

        with true <- cache.mappable and target != "",
             {:ok, start, stop} <- unique_match(cache.text, target),
             {:ok, original_start} <- source_boundary(cache.lines, start, :start),
             {:ok, original_stop} <- source_boundary(cache.lines, stop, :end) do
          {:ok, original_start, original_stop, false, cache}
        else
          _ -> {:error, :conflict}
        end

      error ->
        error
    end
  end

  defp disjoint(matches) do
    matches
    |> Enum.sort_by(& &1.start)
    |> Enum.reduce_while(0, fn match, prev_end ->
      if match.start < prev_end, do: {:halt, :overlap}, else: {:cont, match.stop}
    end)
    |> case do
      :overlap -> {:error, :conflict}
      _ -> :ok
    end
  end

  defp size_budget(matches, bytes) do
    planned =
      Enum.reduce(matches, bytes, fn match, size ->
        size + byte_size(match.replacement) - (match.stop - match.start)
      end)

    if planned <= @max_file, do: :ok, else: {:error, :file_limit}
  end

  defp splice(text, matches) do
    {parts, cursor} =
      Enum.map_reduce(matches, 0, fn match, cursor ->
        {[binary_part(text, cursor, match.start - cursor), match.replacement], match.stop}
      end)

    IO.iodata_to_binary([parts, binary_part(text, cursor, byte_size(text) - cursor)])
  end

  # Only matching uses NFKC, punctuation folds, and per-line trailing whitespace
  # removal. Always splice the original graphemes and keep unconsumed whitespace.
  @trailing ~r/[\x{0009}\x{000B}\x{000C}\x{000D}\x{0020}\x{00A0}\x{1680}\x{2000}-\x{200A}\x{2028}\x{2029}\x{202F}\x{205F}\x{3000}\x{FEFF}]++\z/u

  defp fuzzy(text), do: text |> String.split("\n") |> Enum.map_join("\n", &fuzzy_line/1)

  defp fuzzy_line(line), do: line |> nfkc() |> trim_and_fold()

  # Compose the entire compatibility decomposition. In particular, separate
  # compatibility Jamo can decompose into one composable Hangul syllable.
  defp nfkc(text), do: text |> String.normalize(:nfkd) |> String.normalize(:nfc)
  defp trim_and_fold(line), do: line |> String.replace(@trailing, "") |> fold()

  defp fold(text) do
    text
    |> String.replace(~r/[‘’‚‛]/u, "'")
    |> String.replace(~r/[“”„‟]/u, "\"")
    |> String.replace(~r/[‐‑‒–—―−]/u, "-")
    |> String.replace(~r/[\x{00A0}\x{2002}-\x{200A}\x{202F}\x{205F}\x{3000}]/u, " ")
  end

  defp fuzzy_lines(text) do
    {lines, {_, _, mappable}} =
      text
      |> String.split("\n")
      |> Enum.map_reduce({0, 0, true}, fn line, {source, offset, safe} ->
        normalized = nfkc(line)
        key = trim_and_fold(normalized)
        safe = safe and (line == normalized or graphemes_map?(line, normalized))

        {{offset, source, line, key},
         {source + byte_size(line) + 1, offset + byte_size(key) + 1, safe}}
      end)

    %{text: Enum.map_join(lines, "\n", &elem(&1, 3)), lines: lines, mappable: mappable}
  end

  # The match is against whole-line normalization. Only splice grapheme
  # boundaries if their individual normalizations reconstruct that same line.
  defp graphemes_map?("", normalized), do: normalized == ""

  defp graphemes_map?(<<a, b, _::binary>> = line, <<a, normalized::binary>>)
       when a < 128 and b < 128,
       do: graphemes_map?(binary_part(line, 1, byte_size(line) - 1), normalized)

  defp graphemes_map?(line, normalized) do
    {grapheme, rest} = String.next_grapheme(line)
    chunk = nfkc(grapheme)
    size = byte_size(chunk)

    case normalized do
      <<^chunk::binary-size(^size), tail::binary>> -> graphemes_map?(rest, tail)
      _ -> false
    end
  end

  defp source_boundary(lines, offset, side) do
    {start, source, line, key} =
      Enum.find(lines, fn {i, _, _, key} -> i + byte_size(key) >= offset end)

    relative = offset - start

    if side == :start and relative == byte_size(key) do
      {:ok, source + byte_size(line)}
    else
      grapheme_boundary(line, relative, source)
    end
  end

  defp grapheme_boundary(_, 0, source), do: {:ok, source}

  defp grapheme_boundary(<<a, b, _::binary>> = line, offset, source) when a < 128 and b < 128,
    do: grapheme_boundary(binary_part(line, 1, byte_size(line) - 1), offset - 1, source + 1)

  defp grapheme_boundary(line, offset, source) do
    with {grapheme, rest} <- String.next_grapheme(line),
         size = byte_size(fold(nfkc(grapheme))),
         true <- size <= offset do
      grapheme_boundary(rest, offset - size, source + byte_size(grapheme))
    else
      _ -> {:error, :conflict}
    end
  end

  defp restore_line_endings(original, matches) do
    {lines, {old_end, base_end}} =
      Regex.scan(~r/\r\n|\r|\n/, original, return: :index, capture: :first)
      |> Enum.map_reduce({0, 0}, fn [{pos, size}], {old, base} ->
        new_end = base + pos - old + 1
        {{new_end, pos + size, binary_part(original, pos, size)}, {pos + size, new_end}}
      end)

    lines =
      if old_end < byte_size(original),
        do: lines ++ [{base_end + byte_size(original) - old_end, byte_size(original), nil}],
        else: lines

    lines = List.to_tuple(lines)
    restored = Enum.map(matches, &restore_match(&1, lines))
    splice(original, restored)
  end

  defp restore_match(match, lines) do
    first = containing_line(lines, match.start, 0, tuple_size(lines))
    last = containing_line(lines, match.stop - 1, first, tuple_size(lines))
    {first_base, first_raw, first_ending} = elem(lines, first)
    {last_base, last_raw, last_ending} = elem(lines, last)
    start = raw_offset(match.start, first_base, first_raw, first_ending)
    stop = raw_offset(match.stop, last_base, last_raw, last_ending)
    fallback = first_ending || (first > 0 && elem(elem(lines, first - 1), 2)) || "\n"

    # A shorter replacement inherits the last consumed line terminators. An
    # expanded replacement repeats the last available terminator.
    consumed = last - first + if(match.stop == last_base and last_ending != nil, do: 1, else: 0)
    sources = max(1, consumed)
    [head | rest] = String.split(match.replacement, "\n")
    init = first + max(0, sources - length(rest))
    limit = first + sources - 1

    {tail, _} =
      Enum.map_reduce(rest, init, fn part, idx ->
        term = elem(elem(lines, min(idx, limit)), 2) || fallback
        {[term, part], idx + 1}
      end)

    %{match | start: start, stop: stop, replacement: [head | tail]}
  end

  defp raw_offset(pos, base_end, raw_end, _term) when pos == base_end, do: raw_end

  defp raw_offset(pos, base_end, raw_end, term),
    do: raw_end - (base_end - pos) - if(term == "\r\n", do: 1, else: 0)

  defp containing_line(_, _, first, first), do: first

  defp containing_line(lines, offset, first, bound) do
    mid = div(first + bound, 2)

    if elem(elem(lines, mid), 0) > offset,
      do: containing_line(lines, offset, first, mid),
      else: containing_line(lines, offset, mid + 1, bound)
  end
end
