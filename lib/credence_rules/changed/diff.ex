defmodule CredenceRules.Changed.Diff do
  @moduledoc """
  Parses a zero-context unified diff (`git diff --unified=0`) into the
  lines each file gained.

  The result maps each path on the new side of the diff to:

  - `:lines` — ranges of line numbers, in the new file, that were added
    or modified. A file whose hunks only delete lines has `[]`.
  - `:from` — the path the file was renamed from, or `nil`.

  Deleted files are absent, and so are files with no hunks: a rename
  without edits, a mode change, a binary file.

  Paths are expected with the `a/` and `b/` prefixes.
  """

  @type entry :: %{lines: [Range.t()], from: String.t() | nil}
  @type t :: %{String.t() => entry()}

  @hunk ~r/\A@@ -\d+(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/

  @spec parse(String.t()) :: t()
  def parse(diff) when is_binary(diff) do
    diff
    |> String.split("\n")
    |> Enum.reduce(%{file: nil, from: nil, skip: 0, files: %{}}, &line/2)
    |> Map.fetch!(:files)
    |> Map.new(fn {path, entry} -> {path, %{entry | lines: Enum.reverse(entry.lines)}} end)
  end

  @doc "The paths the diff deletes."
  @spec deleted(String.t()) :: [String.t()]
  def deleted(diff) when is_binary(diff) do
    # A body line starts with `+`, `-` or a space, so `diff --git` at
    # the start of a line always opens a file section.
    ("\n" <> diff)
    |> String.split("\ndiff --git ")
    |> Enum.flat_map(fn section ->
      header = section |> String.split("\n@@ ", parts: 2) |> hd()

      with true <- String.contains?(header, "\ndeleted file mode "),
           [_, raw] <- Regex.run(~r/\n--- ([^\n]+)/, header),
           "a/" <> path <- unquote_path(raw) do
        [path]
      else
        _ -> []
      end
    end)
  end

  # Hunk bodies are skipped by count, so a body line that happens to look
  # like a header (`+++ b/x` is the added line `++ b/x`) is never read as one.
  defp line("\\" <> _marker, state), do: state
  defp line(_body, %{skip: skip} = state) when skip > 0, do: %{state | skip: skip - 1}
  defp line("diff --git " <> _paths, state), do: %{state | file: nil, from: nil}
  defp line("rename from " <> path, state), do: %{state | from: unquote_path(path)}
  defp line("+++ " <> path, state), do: open_file(state, new_path(path))

  defp line("@@ " <> _rest = header, state) do
    case Regex.run(@hunk, header) do
      [_, removed, start, added] -> hunk(state, count(removed), String.to_integer(start), count(added))
      [_, removed, start] -> hunk(state, count(removed), String.to_integer(start), 1)
      _ -> state
    end
  end

  defp line(_other, state), do: state

  defp open_file(state, nil), do: %{state | file: nil}

  defp open_file(state, path) do
    entry = %{lines: [], from: state.from}
    %{state | file: path, files: Map.put_new(state.files, path, entry)}
  end

  defp hunk(%{file: nil} = state, removed, _start, added), do: %{state | skip: removed + added}

  defp hunk(state, removed, _start, 0), do: %{state | skip: removed}

  defp hunk(%{file: file} = state, removed, start, added) do
    range = start..(start + added - 1)//1
    files = Map.update!(state.files, file, &%{&1 | lines: [range | &1.lines]})
    %{state | skip: removed + added, files: files}
  end

  defp count(""), do: 1
  defp count(digits), do: String.to_integer(digits)

  defp new_path(raw) do
    case unquote_path(raw) do
      "b/" <> path -> path
      _ -> nil
    end
  end

  # git ends a header path that contains a space with a tab, and wraps a
  # path containing quotes, backslashes or control characters in a
  # C-style quoted string.
  defp unquote_path(raw) do
    case String.trim_trailing(raw, "\t") do
      "\"" <> quoted -> quoted |> String.trim_trailing("\"") |> unescape(<<>>)
      plain -> plain
    end
  end

  @escapes %{?a => ?\a, ?b => ?\b, ?f => ?\f, ?n => ?\n, ?r => ?\r, ?t => ?\t, ?v => ?\v}

  defp unescape(<<>>, acc), do: acc

  defp unescape(<<?\\, a, b, c, rest::binary>>, acc) when a in ?0..?3 and b in ?0..?7 and c in ?0..?7,
    do: unescape(rest, <<acc::binary, (a - ?0) * 64 + (b - ?0) * 8 + (c - ?0)>>)

  defp unescape(<<?\\, char, rest::binary>>, acc),
    do: unescape(rest, <<acc::binary, Map.get(@escapes, char, char)>>)

  defp unescape(<<char, rest::binary>>, acc), do: unescape(rest, <<acc::binary, char>>)
end
