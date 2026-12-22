# credence-file:repeated_case_arm_body,repeated_subtree_in_module — this module
#   is an AST pattern matcher whose check/2 + Macro.prewalk + build_issue shape
#   is the Rule contract itself, so the structural duplication is inherent to
#   the form rather than a smell
defmodule CredenceRules.Pattern.AlternativeReturnTypes do
  @moduledoc """
  Design rule: a function should return a single, consistent shape.

  When a function mixes "tagged" returns (`{:ok, x}`/`{:error, e}`)
  with "naked" returns (`x`/`nil`/struct), every call site has to
  pattern-match on both possibilities — and almost always gets one of
  them wrong. This is the
  [alternative return types](https://hexdocs.pm/elixir/main/design-anti-patterns.html#alternative-return-types)
  anti-pattern in the official Elixir design-anti-pattern doc.

  LLMs introduce this by:

  - adding a `raise: true` / `raw: true` opt that flips the shape
    (`{:ok, x}` ↔ `x`)
  - "helpfully" un-wrapping the tuple before returning when the value
    is known good (`{:ok, x} = result; x` for some callers, full tuple
    for others)

  The fix is to **pick one shape** for the function: wrap the naked
  value (`{:ok, value}`, `{:error, :not_found}` in place of `nil`), or
  split into `foo/N` returning `{:ok, _} | {:error, _}` and `foo!/N`
  returning the value and raising on the error path.

  ## Detection

  Collects every return-position expression of a clause (last
  expression, all arm RHSs in `case`/`with`/`if`/`cond`/`try`) and
  classifies each as:

  - **tagged** — a tuple whose first element is `:ok` or `:error`
    (`{:ok, x}`, `{:error, reason}`, `{:ok, a, b}`), or a bare `:ok` /
    `:error`
  - **naked** — `nil`, `true`/`false`, a struct or map literal, a
    number, string or list literal
  - **opaque** — everything else: variables, calls, other atoms
    (`:unchanged`, `:halt`), other tuples (`{reply, state}`,
    `{:noreply, state}`)

  A clause is flagged when a tagged and a naked return both appear.
  Opaque returns never count for either side, so `:manage | :view | nil`
  and `{language, items} | nil` are not flagged.

  The `nil` an `if` without `else` produces is a naked return when the
  clause also returns an `:ok`/`:error` tuple. Next to a bare `:ok` it
  is not: that is a side-effecting function whose result is unused.

  ## Limitations

  - Each clause is classified on its own; a function whose clauses
    disagree with each other is not flagged.
  - A clause is reported once, at its `def` line.

  ## Bad

      def fetch(id, opts \\\\ []) do
        case do_fetch(id) do
          {:ok, x} ->
            if opts[:raw], do: x, else: {:ok, x}    # mixed!
          err ->
            err
        end
      end

  ## Good — split into two functions

      def fetch(id), do: do_fetch(id)
      def fetch!(id) do
        case do_fetch(id) do
          {:ok, x} -> x
          {:error, e} -> raise "fetch failed: " <> inspect(e)
        end
      end
  """

  use CredenceRules.Rule

  @do_not "Do not route a return through a variable or a helper call so it reads as opaque: the function still returns two shapes."

  @impl true
  def priority, do: 250

  @impl true
  def check(ast, _opts) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {kind, meta, [head, [{:do, body}]]} = node, acc when kind in [:def, :defp] ->
          case classify_function_returns(body) do
            {:mixed, tagged, naked} -> {node, [build_issue(meta, head, tagged, naked) | acc]}
            :consistent -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    issues
    |> Enum.uniq_by(& &1.meta.line)
    |> Enum.sort_by(& &1.meta.line)
  end

  # `{:mixed, tagged, naked}` with the labels of both sides when the
  # clause returns tagged and naked shapes, `:consistent` otherwise.
  defp classify_function_returns(body) do
    classes = body |> tail_expressions() |> Enum.map(&classify_expr/1)

    tuples = for {:tagged_tuple, label} <- classes, do: label
    atoms = for {:tagged_atom, label} <- classes, do: label
    naked = for {:naked, label} <- classes, do: label
    implicit = for :implicit_nil <- classes, do: "the `nil` of an `if` without `else`"

    cond do
      tuples != [] and naked ++ implicit != [] -> {:mixed, tuples ++ atoms, naked ++ implicit}
      atoms != [] and naked != [] -> {:mixed, atoms, naked}
      true -> :consistent
    end
  end

  # Tail expressions: the value(s) that the function ultimately produces.
  # For a block, that's the last expression. For a case/with/if/cond, it's
  # the RHS of each branch.
  defp tail_expressions({:__block__, _, stmts}) when stmts != [],
    do: stmts |> List.last() |> tail_expressions()

  defp tail_expressions({:case, _, [_subject, [{:do, arms}]]}),
    do: Enum.flat_map(arms, fn {:->, _, [_pat, rhs]} -> tail_expressions(rhs) end)

  defp tail_expressions({:cond, _, [[{:do, arms}]]}),
    do: Enum.flat_map(arms, fn {:->, _, [_cond, rhs]} -> tail_expressions(rhs) end)

  defp tail_expressions({:if, _, [_cond, branches]}) when is_list(branches),
    do: if_branches(branches)

  defp tail_expressions({:unless, _, [_cond, branches]}) when is_list(branches),
    do: if_branches(branches)

  defp tail_expressions({:with, _, args}) when is_list(args) do
    case List.last(args) do
      [{:do, do_body} | rest] ->
        do_returns = tail_expressions(do_body)

        else_returns =
          case Keyword.get(rest, :else, []) do
            arms when is_list(arms) ->
              Enum.flat_map(arms, fn
                {:->, _, [_pat, rhs]} -> tail_expressions(rhs)
                _ -> []
              end)

            _ ->
              []
          end

        do_returns ++ else_returns

      _ ->
        []
    end
  end

  defp tail_expressions({:try, _, [clauses]}) when is_list(clauses) do
    do_returns = clauses |> Keyword.get(:do) |> tail_expressions()

    rescue_returns =
      case Keyword.get(clauses, :rescue, []) do
        arms when is_list(arms) ->
          Enum.flat_map(arms, fn
            {:->, _, [_pat, rhs]} -> tail_expressions(rhs)
            _ -> []
          end)

        _ ->
          []
      end

    do_returns ++ rescue_returns
  end

  defp tail_expressions(other), do: [other]

  # An absent `else` yields `nil`; it is kept apart from a written
  # `nil` as `:implicit_nil`.
  defp if_branches(branches) do
    do_returns = branches |> Keyword.get_values(:do) |> Enum.flat_map(&tail_expressions/1)

    else_returns =
      if Keyword.has_key?(branches, :else),
        do: branches |> Keyword.get(:else) |> tail_expressions(),
        else: [:implicit_nil]

    do_returns ++ else_returns
  end

  defp classify_expr(:implicit_nil), do: :implicit_nil

  defp classify_expr({tag, _value}) when tag in [:ok, :error], do: {:tagged_tuple, "`{#{inspect(tag)}, _}`"}

  defp classify_expr({:{}, _, [tag | rest]}) when tag in [:ok, :error],
    do: {:tagged_tuple, "`{#{Enum.join([inspect(tag) | Enum.map(rest, fn _ -> "_" end)], ", ")}}`"}

  defp classify_expr(tag) when tag in [:ok, :error], do: {:tagged_atom, "`#{inspect(tag)}`"}
  defp classify_expr(literal) when literal in [nil, true, false], do: {:naked, "`#{inspect(literal)}`"}
  defp classify_expr(atom) when is_atom(atom), do: :opaque
  defp classify_expr({:%, _, [_alias, _map]}), do: {:naked, "a struct"}
  defp classify_expr({:%{}, _, _}), do: {:naked, "a map"}
  defp classify_expr(number) when is_number(number), do: {:naked, "a number"}
  defp classify_expr(string) when is_binary(string), do: {:naked, "a string"}
  defp classify_expr(list) when is_list(list), do: {:naked, "a list"}
  # Variables, calls, and tuples with any other first element.
  defp classify_expr(_), do: :opaque

  defp build_issue(meta, head, tagged, naked) do
    name_arity =
      case head do
        {:when, _, [{name, _, args}, _]} when is_atom(name) and is_list(args) ->
          "#{name}/#{length(args)}"

        {name, _, args} when is_atom(name) and is_list(args) ->
          "#{name}/#{length(args)}"

        # 0-arity def: `def foo, do: body` parses with `args = nil`.
        {name, _, nil} when is_atom(name) ->
          "#{name}/0"

        _ ->
          "function"
      end

    %Issue{
      rule: :alternative_return_types,
      message:
        "`#{name_arity}` returns #{join(tagged)} on some paths and #{join(naked)} on others. " <>
          "Callers have to pattern-match both shapes, and one of them gets forgotten. " <>
          "Return one shape: wrap the naked value in a tagged tuple, or split into a " <>
          "function that returns `{:ok, _} | {:error, _}` and a `!` function that " <>
          "returns the value and raises on the error path.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end

  defp join(labels), do: labels |> Enum.uniq() |> Enum.join(" / ")
end
