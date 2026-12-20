defmodule CredenceRules.Pattern.BangFunctionThatDoesntRaise do
  @moduledoc """
  Convention rule: a function defined as `def foo!(...)` must be able to
  raise on failure.

  The `!` suffix in Elixir is a contract: "this function raises when it
  cannot return a normal value." Callers rely on it to skip the
  `{:ok, _} | {:error, _}` wrapping that `foo/N` would impose. A `foo!`
  whose body never raises, never propagates from another bang call, and
  never returns `nil` on failure (which would itself be a bug — bangs
  shouldn't return nil either) silently breaks the convention and every
  caller that trusts it.

  ## Detection

  A `def foo!(...)` is flagged when *none* of the following holds for
  any of its clauses:

  - the body has an explicit `raise ...` / `reraise ...` / `throw ...`
    / `exit ...`
  - the body calls another bang function (`Map.fetch!`, `Repo.get!`),
    captures one (`&fetch!/1`), or names one as an atom
    (`:erpc.call(node, Mod, :fetch!, [id])`, `apply(mod, :fetch!, args)`)
  - the body calls `:erlang.error/1,2` / `:erlang.throw/1` /
    `:erlang.exit/1`, `System.halt/0,1`, or a `rollback/1` on any
    module (`Repo.rollback/1` leaves the transaction non-locally)
  - the body asserts a match: `{:ok, value} = fetch(key)` raises
    `MatchError`. Any `=` whose left side is more than a variable
    counts; patterns of `case`/`fn`/`with` clauses do not.
  - the function has no clause that accepts every value, so a failed
    input raises `FunctionClauseError`: each clause has a guard, a
    literal, a tuple, list or keyed-map pattern, or a variable bound
    twice. `%User{} = user` and `%{} = attrs` say what type the
    argument is and do not count.

  Not flagged at all:

  - `encode_to_iodata!/1`, the name Phoenix format encoders must export
  - a function declared with `@impl`: the behaviour chose the name

  ## Bad

      def fetch!(key) do
        Map.get(map, key)               # returns nil, doesn't raise
      end

      def parse!(input) do
        case Jason.decode(input) do
          {:ok, v} -> v
          {:error, _} -> nil            # bang functions shouldn't return nil
        end
      end

  ## Good

      def fetch!(key), do: Map.fetch!(map, key)

      def parse!(input) do
        case Jason.decode(input) do
          {:ok, v} -> v
          {:error, e} -> raise ArgumentError, "invalid input: " <> inspect(e)
        end
      end
  """

  use CredenceRules.Rule

  @do_not "Do not add an unreachable `raise` or delegate to another `!`-named helper that never raises: the function still cannot fail the way its name promises."

  @impl true
  def priority, do: 420

  # Names a framework requires a module to export.
  @required_names [:encode_to_iodata!]

  @exit_calls [{:erlang, :error}, {:erlang, :exit}, {:erlang, :throw}, {:erlang, :halt}, {[:System], :halt}]

  @impl true
  def check(ast, _opts) do
    callbacks = impl_functions(ast)

    # The contract "this function raises on failure" holds for the
    # function as a whole: one raising clause satisfies it. Clauses are
    # grouped by {name, arity} before deciding.
    {_ast, clauses_by_name} =
      Macro.prewalk(ast, %{}, fn
        {def_kind, meta, [head, [{:do, body}]]} = node, acc
        when def_kind in [:def, :defp] ->
          case bang_def_name_arity(head) do
            {:ok, key} ->
              entry = %{meta: meta, raises?: can_raise?(body), total?: total_head?(head)}
              {node, Map.update(acc, key, [entry], &[entry | &1])}

            :error ->
              {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    clauses_by_name
    |> Enum.reject(fn {{name, _arity} = key, clauses} ->
      name in @required_names or MapSet.member?(callbacks, key) or
        Enum.any?(clauses, & &1.raises?) or not Enum.any?(clauses, & &1.total?)
    end)
    |> Enum.map(fn {{name, arity}, clauses} ->
      # One finding, at the first clause.
      build_issue(List.last(clauses).meta, name, arity)
    end)
    |> Enum.sort_by(& &1.meta.line)
  end

  # The {name, arity} of every def that follows an `@impl` in its block,
  # with only other attributes in between.
  defp impl_functions(ast) do
    {_ast, found} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:__block__, _, statements} = node, acc when is_list(statements) ->
          {node, statements |> impl_keys() |> Enum.into(acc)}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp impl_keys(statements) do
    {keys, _impl?} =
      Enum.reduce(statements, {[], false}, fn
        {:@, _, [{:impl, _, _}]}, {keys, _impl?} ->
          {keys, true}

        {:@, _, _}, state ->
          state

        {def_kind, _, [head | _]}, {keys, true} when def_kind in [:def, :defp] ->
          case bang_def_name_arity(head) do
            {:ok, key} -> {[key | keys], false}
            :error -> {keys, false}
          end

        _other, {keys, _impl?} ->
          {keys, false}
      end)

    keys
  end

  # Returns `{:ok, {name, arity}}` for a bang def head, `:error` otherwise.
  # Handles both shapes:
  #   - `def foo!(args)`              → `{name, _, args}`
  #   - `def foo!(args) when guard`   → `{:when, _, [{name, _, args}, _guard]}`
  defp bang_def_name_arity({:when, _, [{name, _, args}, _guard]}),
    do: classify_bang(name, args)

  defp bang_def_name_arity({name, _, args}), do: classify_bang(name, args)
  defp bang_def_name_arity(_), do: :error

  defp classify_bang(name, nil), do: classify_bang(name, [])

  defp classify_bang(name, args) when is_atom(name) and is_list(args) do
    name_str = Atom.to_string(name)

    # Require at least one char before the `!` — the macro-y `def !(x)`
    # case isn't a bang convention violation, it's a custom operator.
    if String.ends_with?(name_str, "!") and String.length(name_str) > 1,
      do: {:ok, {name, length(args)}},
      else: :error
  end

  defp classify_bang(_, _), do: :error

  # True if the clause head accepts every value: no guard, and every
  # argument is a variable, a default, or a bare type pattern, with no
  # variable bound twice.
  defp total_head?({:when, _, _}), do: false

  defp total_head?({_name, _, args}) do
    args = args || []
    names = Enum.flat_map(args, &bound_names/1)

    Enum.all?(args, &total_pattern?/1) and names == Enum.uniq(names)
  end

  defp total_pattern?({:\\, _, [pattern, _default]}), do: total_pattern?(pattern)
  defp total_pattern?({:=, _, [left, right]}), do: total_pattern?(left) and total_pattern?(right)
  defp total_pattern?({:%, _, [_struct, {:%{}, _, []}]}), do: true
  defp total_pattern?({:%{}, _, []}), do: true
  defp total_pattern?({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: true
  defp total_pattern?(_), do: false

  defp bound_names(pattern) do
    {_ast, names} =
      Macro.prewalk(pattern, [], fn
        {:^, _, _}, acc -> {[], acc}
        {name, _, ctx} = node, acc when is_atom(name) and is_atom(ctx) and name != :_ -> {node, [name | acc]}
        node, acc -> {node, acc}
      end)

    names
  end

  # True if any subtree of `body` can raise an exception.
  defp can_raise?(body) do
    body
    |> strip_clause_patterns()
    |> Macro.prewalk(false, fn
      _node, true ->
        {[], true}

      {:=, _, [left, _right]} = node, _ ->
        {node, not total_pattern?(left)}

      {{:., _, [mod, fun]}, _meta, _args} = node, _ when is_atom(fun) ->
        {node, bang?(fun) or fun == :rollback or {exit_module(mod), fun} in @exit_calls}

      # Local calls and captures: raise/1, exit/1, foo!(...), &foo!/1.
      {fun, _meta, _args} = node, _ when is_atom(fun) ->
        {node, fun in [:raise, :reraise, :throw, :exit] or bang?(fun)}

      # A bang function named as an atom: `apply(mod, :fetch!, args)`.
      atom, _ when is_atom(atom) ->
        {atom, bang?(atom)}

      node, found ->
        {node, found}
    end)
    |> elem(1)
  end

  defp exit_module({:__aliases__, _, segments}), do: segments
  defp exit_module(other), do: other

  defp bang?(name) do
    str = Atom.to_string(name)
    String.ends_with?(str, "!") and str not in ["!", "!=", "!=="]
  end

  # Replaces every `pattern -> body` with its body and every
  # `pattern <- expr` with its expr, so the `=` nodes left are matches
  # the body runs.
  defp strip_clause_patterns(body) do
    Macro.prewalk(body, fn
      {:->, _, [_patterns, clause_body]} -> clause_body
      {:<-, _, [_pattern, expr]} -> expr
      node -> node
    end)
  end

  defp build_issue(meta, name, arity) do
    %Issue{
      rule: :bang_function_that_doesnt_raise,
      message:
        "`#{name}/#{arity}` has the `!` suffix but nothing in it raises: no `raise`, " <>
          "`throw` or `exit`, no assertive match, no call to another bang function, " <>
          "and a clause that accepts every argument. Either make it " <>
          "raise on failure or drop the `!` (and return `{:ok, _} | {:error, _}`).",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
