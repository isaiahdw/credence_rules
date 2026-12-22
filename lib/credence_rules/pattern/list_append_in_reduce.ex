defmodule CredenceRules.Pattern.ListAppendInReduce do
  @moduledoc """
  Performance rule: `acc ++ [x]` inside `Enum.reduce` is quadratic.

  `a ++ b` copies the **left** list. So appending to a growing
  accumulator — `acc ++ [x]` — copies the whole accumulator every
  iteration, making the reduce `O(n²)` in the list length. The list
  analog of `string_concat_in_reduce`, and a classic imperative tell
  (`list.append(x)`).

  ## Bad

      Enum.reduce(items, [], fn item, acc -> acc ++ [transform(item)] end)
      # Each iteration copies `acc`; O(n²) total.

  ## Good — prepend, then reverse once

      items
      |> Enum.reduce([], fn item, acc -> [transform(item) | acc] end)
      |> Enum.reverse()

  Prepending (`[x | acc]`) is `O(1)`; the single `Enum.reverse/1` at
  the end is `O(n)`. Often the reduce is itself unnecessary — a plain
  `Enum.map/2` (see `reduce_as_map`) is clearer still.

  ## Detection

  Flags `Enum.reduce(_, _, fn _, acc -> body end)` (and
  `Enum.reduce_while`) where the body uses `acc ++ _` with the
  accumulator on the **left** of `++`. Only the left position is
  flagged: `[x] ++ acc` copies the small literal, not the accumulator,
  so it isn't quadratic.

  Recursion that builds a list with `acc ++ [x]` has the same problem
  but isn't detected here — this rule scopes to the `Enum.reduce`
  shape for precision.
  """

  use CredenceRules.Rule

  @do_not "Do not swap `++` for `Enum.concat/2` or `List.insert_at(acc, -1, x)`, or move the loop to `for ... reduce:` or recursion: the accumulator is still copied on every iteration."

  alias CredenceRules.ReduceAccumulator

  @upstream_equivalents [:no_list_append_in_reduce]

  @impl true
  def priority, do: 350

  @impl true
  def check(ast, _opts) do
    ast
    |> ReduceAccumulator.calls(&appends_to?/2)
    |> Enum.map(&build_issue/1)
    |> Enum.uniq_by(& &1.meta.line)
    |> Enum.sort_by(& &1.meta.line)
  end

  # `acc ++ _` with the accumulator on the LEFT — the quadratic case.
  defp appends_to?({:++, _, [lhs, _rhs]}, acc_name), do: ReduceAccumulator.var?(lhs, acc_name)
  defp appends_to?(_node, _acc_name), do: false

  defp build_issue(meta) do
    %Issue{
      rule: :list_append_in_reduce,
      message:
        "`acc ++ _` inside `Enum.reduce` is O(n²) — `++` copies its left " <>
          "operand, so appending to the growing accumulator copies it every " <>
          "iteration. Prepend instead and reverse once: " <>
          "`Enum.reduce(enum, [], fn x, acc -> [x | acc] end) |> Enum.reverse()` " <>
          "(or use `Enum.map/2` if the reduce is only building a list).",
      meta: ReduceAccumulator.span(meta)
    }
  end
end
