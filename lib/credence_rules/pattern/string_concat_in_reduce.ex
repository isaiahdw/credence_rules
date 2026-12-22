defmodule CredenceRules.Pattern.StringConcatInReduce do
  @moduledoc """
  Performance rule: `acc <> str` inside `Enum.reduce` is quadratic.

  Binary concatenation with `<>` in BEAM allocates a fresh binary
  each time: the result of `acc <> str` is a new binary copying
  `byte_size(acc) + byte_size(str)` bytes. Doing this inside
  `Enum.reduce` makes the total work `O(n²)` in the size of the
  accumulated string.

  The idiomatic alternative is **iodata** — a nested list of
  binaries / chars / iodata — built with `[acc, str]` (or
  `[str | acc]` if order doesn't matter) and flattened once at the
  end via `IO.iodata_to_binary/1` (or written directly to
  `:gen_tcp` / `File.write/2`, which accept iodata natively).

  ## Bad

      Enum.reduce(chunks, "", fn chunk, acc -> acc <> chunk end)
      # Each iteration allocates a binary; O(n²) total.

  ## Good

      chunks
      |> Enum.reduce([], fn chunk, acc -> [chunk | acc] end)
      |> Enum.reverse()
      |> IO.iodata_to_binary()

      # Or, if you don't actually need a flat binary, pass the iodata
      # directly to whatever consumes it:
      :gen_tcp.send(socket, Enum.reduce(chunks, [], fn c, acc -> [acc, c] end))

  ## Detection

  Flags `Enum.reduce(_, _, fn _, acc -> body end)` where:

  - The accumulator parameter (second arrow-pattern arg) is named
    `acc` (or any var)
  - The lambda body uses `<>` with that accumulator as one operand

  The initial accumulator value isn't required to be `""` — the
  quadratic concern applies whenever the accumulator's binary value
  grows monotonically. Pattern-matching the accumulator name
  prevents false positives on `<>` uses that aren't in the
  accumulator path.

  Also flags `Enum.reduce_while` similarly. Does NOT flag
  `Enum.map_join/2,3` — that's already iodata-optimised internally.
  """

  use CredenceRules.Rule

  @do_not "Do not swap `<>` for interpolation (`\"\#{acc}\#{x}\"`) or move the loop to `for ... reduce:` or recursion: the binary is still copied on every iteration."

  alias CredenceRules.ReduceAccumulator

  @upstream_equivalents [:no_string_concat_in_loop]

  @impl true
  def priority, do: 350

  @impl true
  def check(ast, _opts) do
    ast
    |> ReduceAccumulator.calls(&concats?/2)
    |> Enum.map(&build_issue/1)
    |> Enum.uniq_by(& &1.meta.line)
    |> Enum.sort_by(& &1.meta.line)
  end

  # `<>` with the accumulator on either side.
  defp concats?({:<>, _, [lhs, rhs]}, acc_name),
    do: ReduceAccumulator.var?(lhs, acc_name) or ReduceAccumulator.var?(rhs, acc_name)

  defp concats?(_node, _acc_name), do: false

  defp build_issue(meta) do
    %Issue{
      rule: :string_concat_in_reduce,
      message:
        "`acc <> _` inside `Enum.reduce` is O(n²) in the accumulated " <>
          "binary size — each iteration allocates a fresh binary. Build " <>
          "iodata instead: `Enum.reduce(enum, [], fn x, acc -> [acc, x] end) " <>
          "|> IO.iodata_to_binary()`. Or pass iodata directly to sinks that " <>
          "accept it (`:gen_tcp.send`, `File.write`).",
      meta: ReduceAccumulator.span(meta)
    }
  end
end
