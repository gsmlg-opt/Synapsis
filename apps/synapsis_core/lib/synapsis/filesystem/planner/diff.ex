defmodule Synapsis.Filesystem.Planner.Diff do
  @moduledoc false

  # Unified receipts follow OpenClaw 488631c (MIT) and jsdiff 9.0.0 (BSD-3-Clause).
  # The complete notices are distributed in priv/licenses/filesystem-planner.txt.
  @context 4
  @max_write_bytes 1_048_576
  @max_write_newlines 20_000
  @max_write_edits 2_000

  def write(%{"path" => path, "content" => content} = input) do
    created = input["created"] == true
    before = if created, do: "", else: input["beforeText"]

    if is_binary(before) and byte_size(before) + byte_size(content) <= @max_write_bytes and
         not String.contains?(before, ["\0", "�"]) and
         newline_budget(content, newline_budget(before, @max_write_newlines)) >= 0 do
      build(path, before, content, if(created, do: :infinity, else: @max_write_edits))
    end
  end

  def build(path, before, after_text, limit \\ :infinity) do
    old = lines(before)
    new = lines(after_text)

    case changes(old, new, limit) do
      nil ->
        nil

      changes ->
        hunks = hunks(changes)
        name = quote_path(path)

        width =
          byte_size(
            Integer.to_string(max(display_lines(old, before), display_lines(new, after_text)))
          )

        ellipsis = " " <> String.duplicate(" ", width) <> " ..."
        last = tuple_size(new)
        final_hunk = length(hunks) - 1

        rendered =
          for {rows, index} <- Enum.with_index(hunks) do
            {_, _, _, new_start} = hd(rows)

            prefix = if index > 0 or new_start > 1, do: [ellipsis], else: []
            {op, _, _, final_line} = List.last(rows)
            final_next = final_line + if(op == :del, do: 0, else: 1)
            suffix = if index == final_hunk and final_next <= last, do: [ellipsis], else: []

            display =
              for {op, line, old_number, new_number} <- rows do
                number = if op == :del, do: old_number, else: new_number

                [
                  prefix(op),
                  String.pad_leading(Integer.to_string(number), width),
                  " ",
                  strip_lf(line)
                ]
              end

            prefix ++ display ++ suffix
          end

        result = %{
          "patch" =>
            IO.iodata_to_binary(["--- ", name, "\n+++ ", name, "\n", Enum.map(hunks, &patch/1)]),
          "diff" => rendered |> Enum.concat() |> Enum.intersperse("\n") |> IO.iodata_to_binary()
        }

        case hunks do
          [] ->
            result

          [first | _] ->
            {_, _, _, line} = Enum.find(first, &(elem(&1, 0) != :eq))
            Map.put(result, "firstChangedLine", line)
        end
    end
  end

  defp newline_budget(_text, remaining) when remaining < 0, do: remaining

  defp newline_budget(text, remaining) do
    case :binary.match(text, "\n") do
      {at, 1} ->
        newline_budget(binary_part(text, at + 1, byte_size(text) - at - 1), remaining - 1)

      :nomatch ->
        remaining
    end
  end

  defp display_lines(_lines, ""), do: 1

  defp display_lines(lines, text),
    do: tuple_size(lines) + if(String.ends_with?(text, "\n"), do: 1, else: 0)

  defp lines(text),
    do:
      Regex.scan(~r/[^\n]*\n|[^\n]+/, text, capture: :first) |> Enum.map(&hd/1) |> List.to_tuple()

  # Myers' shortest edit script, keeping one path per diagonal. Prefer deletion on
  # tied predecessor positions so duplicate lines have deterministic receipts.
  defp changes(old, new, limit) do
    {x, path} = common(old, new, 0, 0, [])
    n = tuple_size(old)
    m = tuple_size(new)

    cond do
      x == n or x == m ->
        remaining = n + m - 2 * x

        if remaining <= limit do
          path
          |> add(if(x == n, do: :ins, else: :del), remaining)
          |> expand(old, new)
        end

      abs(n - m) > limit ->
        nil

      true ->
        search(old, new, %{0 => {x, path}}, 1, min(n + m, limit), -1, 1)
    end
  end

  defp search(_old, _new, _paths, depth, limit, _low, _high) when depth > limit, do: nil

  defp search(old, new, paths, depth, limit, low, high) do
    n = tuple_size(old)
    m = tuple_size(new)

    result =
      Enum.reduce_while(low..high//2, {%{}, low - 1, high + 1}, fn k, {next, lower, upper} ->
        remove = Map.get(paths, k - 1)
        insert = Map.get(paths, k + 1)
        can_remove = remove != nil and elem(remove, 0) < n
        can_insert = insert != nil and (elem(insert, 0) - k) in 1..m

        candidate =
          cond do
            can_insert and (not can_remove or elem(remove, 0) < elem(insert, 0)) ->
              {x, path} = insert
              common(old, new, x, x - k, add(path, :ins, 1))

            can_remove ->
              {x, path} = remove
              common(old, new, x + 1, x + 1 - k, add(path, :del, 1))

            true ->
              nil
          end

        case candidate do
          {^n, path} when n - k == m ->
            {:halt, {:done, path}}

          {x, _path} ->
            lower = if x - k == m, do: max(lower, k + 1), else: lower
            upper = if x == n, do: min(upper, k - 1), else: upper
            {:cont, {Map.put(next, k, candidate), lower, upper}}

          nil ->
            {:cont, {next, lower, upper}}
        end
      end)

    case result do
      {:done, path} -> expand(path, old, new)
      {next, lower, upper} -> search(old, new, next, depth + 1, limit, lower, upper)
    end
  end

  defp common(old, new, x, y, path) do
    count = equal_count(old, new, x, y, 0)
    {x + count, add(path, :eq, count)}
  end

  defp equal_count(old, new, x, y, count)
       when x < tuple_size(old) and y < tuple_size(new) and elem(old, x) == elem(new, y),
       do: equal_count(old, new, x + 1, y + 1, count + 1)

  defp equal_count(_, _, _, _, count), do: count

  defp add(path, _op, 0), do: path
  defp add([{op, count} | rest], op, n), do: [{op, count + n} | rest]
  defp add(path, op, n), do: [{op, n} | path]

  defp expand(path, old, new) do
    {runs, _} =
      path
      |> Enum.reverse()
      |> Enum.map_reduce({1, 1}, fn {op, count}, {x, y} ->
        rows =
          for i <- 0..(count - 1) do
            case op do
              :del -> {:del, elem(old, x + i - 1), x + i, y}
              :ins -> {:ins, elem(new, y + i - 1), x, y + i}
              :eq -> {:eq, elem(old, x + i - 1), x + i, y + i}
            end
          end

        {{op, rows},
         {x + if(op == :ins, do: 0, else: count), y + if(op == :del, do: 0, else: count)}}
      end)

    runs
  end

  defp hunks([]), do: []
  defp hunks([{:eq, _}]), do: []

  defp hunks(runs) do
    last = length(runs) - 1

    runs
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {{:eq, rows}, 0} ->
        Enum.take(rows, -@context)

      {{:eq, rows}, ^last} ->
        Enum.take(rows, @context)

      {{:eq, rows}, _} when length(rows) > 2 * @context ->
        Enum.take(rows, @context) ++ [:gap | Enum.take(rows, -@context)]

      {{_, rows}, _} ->
        rows
    end)
    |> Enum.chunk_by(&(&1 == :gap))
    |> Enum.reject(&(&1 == [:gap]))
  end

  defp patch(rows) do
    {_, _, x, y} = hd(rows)
    old_count = Enum.count(rows, &(elem(&1, 0) != :ins))
    new_count = Enum.count(rows, &(elem(&1, 0) != :del))
    old_start = if old_count == 0, do: x - 1, else: x
    new_start = if new_count == 0, do: y - 1, else: y

    [
      "@@ -#{old_start},#{old_count} +#{new_start},#{new_count} @@\n",
      Enum.map(rows, fn {op, line, _, _} ->
        [
          prefix(op),
          line,
          if(String.ends_with?(line, "\n"), do: "", else: "\n\\ No newline at end of file\n")
        ]
      end)
    ]
  end

  defp prefix(:eq), do: " "
  defp prefix(:del), do: "-"
  defp prefix(:ins), do: "+"
  defp strip_lf(line), do: String.replace_suffix(line, "\n", "")

  @escapes %{
    7 => "\\a",
    8 => "\\b",
    9 => "\\t",
    10 => "\\n",
    11 => "\\v",
    12 => "\\f",
    13 => "\\r",
    34 => "\\\"",
    92 => "\\\\"
  }
  defp quote_path(path) do
    escaped = for <<byte <- path>>, into: "", do: escape(byte)
    if escaped == path, do: path, else: "\"" <> escaped <> "\""
  end

  defp escape(byte) when is_map_key(@escapes, byte), do: Map.fetch!(@escapes, byte)
  defp escape(byte) when byte in 32..126, do: <<byte>>
  defp escape(byte), do: "\\" <> String.pad_leading(Integer.to_string(byte, 8), 3, "0")
end
