defmodule CredenceRules.Pattern.LengthListForEmptiness do
  @moduledoc """
  Performance rule: `length(list) == 0` (or any comparison against literal
  `0`) walks the entire list to compute a value that pattern matching
  answers in constant time.

  `length/1` is O(n) — Erlang lists are linked lists, not arrays. For
  "is this empty?" or "is this non-empty?" checks specifically:

  - `list == []` — O(1) emptiness check
  - `match?([_ | _], list)` — O(1) non-empty check (also a guard-safe form)
  - `[head | _] = list` — O(1) pattern match with binding

  This rule fires *only* on comparison-with-zero — `length(events) == 3`
  is genuinely asking for a cardinality and is fine.

  `Enum.count/1` is reported only when its argument is visibly a list:
  a list literal, `++` / `--`, or the result of a function that always
  returns a list (`Enum.filter/2`, `Map.keys/1`, `String.split/2`, …),
  directly or as the last stage of a pipe. Any other argument may be a
  map, a `MapSet` or another `Enumerable`, where `== []` is the wrong
  test.

  ## Bad

      if length(items) == 0, do: :empty
      if length(items) > 0, do: :has_items
      Enum.count(Enum.filter(items, &ready?/1)) == 0

  ## Good

      if items == [], do: :empty
      case items do
        [] -> :empty
        [_ | _] -> :has_items
      end
  """

  use CredenceRules.Rule

  @do_not "Do not compare against `1` (`length(list) < 1`) or bind the length to a variable first: the whole list is still walked."

  @upstream_equivalents [:no_length_comparison_for_empty]

  @comparison_ops [:==, :!=, :>, :<, :>=, :<=]

  @list_returning %{
    Enum:
      ~w(map filter reject flat_map sort sort_by uniq uniq_by take drop reverse concat to_list with_index zip chunk_every dedup map_intersperse take_while drop_while scan shuffle slice)a,
    Map: ~w(keys values to_list)a,
    Keyword: ~w(keys values get_values)a,
    String: ~w(split graphemes codepoints to_charlist)a,
    Tuple: ~w(to_list)a,
    List: ~w(wrap flatten delete insert_at replace_at update_at duplicate)a,
    Path: ~w(wildcard split)a
  }

  @impl true
  def priority, do: 320

  @impl true
  def check(ast, _opts) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn node, acc ->
        case classify(node) do
          {:flag, counted, fun_label} -> {node, [build_issue(node, counted, fun_label) | acc]}
          :ok -> {node, acc}
        end
      end)

    Enum.reverse(issues)
  end

  defp classify({op, _meta, [lhs, 0]}) when op in @comparison_ops, do: counted(lhs)
  defp classify({op, _meta, [0, rhs]}) when op in @comparison_ops, do: counted(rhs)
  defp classify(_), do: :ok

  # Kernel.length/1 takes only lists.
  defp counted({:length, _, [arg]}), do: {:flag, arg, "length/1"}

  defp counted({{:., _, [{:__aliases__, _, [:Enum]}, :count]}, _, [arg]}),
    do: if(list?(arg), do: {:flag, arg, "Enum.count/1"}, else: :ok)

  defp counted(_), do: :ok

  defp list?(list) when is_list(list), do: true
  defp list?({op, _, [_, _]}) when op in [:++, :--], do: true
  defp list?({:|>, _, [_input, stage]}), do: list?(stage)

  defp list?({{:., _, [{:__aliases__, _, [module]}, fun]}, _, args}) when is_list(args),
    do: fun in Map.get(@list_returning, module, [])

  defp list?(_), do: false

  defp build_issue({op, meta, _args} = node, counted, fun_label) do
    subject = Macro.to_string(counted)

    %Issue{
      rule: :length_list_for_emptiness,
      message:
        "`#{Macro.to_string(node)}` walks the whole list to answer an " <>
          "O(1) question. Use `#{rewrite(op, node, subject)}` (or pattern-match on `[]` vs " <>
          "`[_ | _]`) for emptiness checks; reserve `#{fun_label}` for " <>
          "actual counts.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end

  # `count == 0` and `count <= 0` ask "empty?"; `!=` and `>` ask
  # "non-empty?". With the zero on the left, `<` and `>=` swap in.
  defp rewrite(op, {_, _, [0, _counted]}, subject) when op in [:==, :>=], do: "#{subject} == []"
  defp rewrite(op, {_, _, [0, _counted]}, subject) when op in [:!=, :<], do: "#{subject} != []"
  defp rewrite(op, {_, _, [_counted, 0]}, subject) when op in [:==, :<=], do: "#{subject} == []"
  defp rewrite(op, {_, _, [_counted, 0]}, subject) when op in [:!=, :>], do: "#{subject} != []"
  defp rewrite(_op, _node, subject), do: "#{subject} == []"
end
