defmodule CredenceRules.CrossFile.BangFunctionThatDoesntRaise do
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
  - the body calls a project function (in the same module or another
    scanned module) that itself raises transitively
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

  @behaviour CredenceRules.CrossFile.Rule

  alias Credence.Issue

  @doc false
  def do_not,
    do:
      "Do not add an unreachable `raise` or delegate to another `!`-named helper that never raises: the function still cannot fail the way its name promises."

  # Names a framework requires a module to export.
  @required_names [:encode_to_iodata!]

  @exit_calls [{:erlang, :error}, {:erlang, :exit}, {:erlang, :throw}, {:erlang, :halt}, {[:System], :halt}]

  @impl true
  def check(files, _opts) do
    {direct_raising, call_edges, bang_defs} = collect_project(files)
    raising = propagate_raises(direct_raising, call_edges)

    bang_defs
    |> Enum.reject(fn %{mod: mod, name: name, arity: arity, callbacks: callbacks, clauses: clauses} ->
      name in @required_names or
        MapSet.member?(callbacks, {name, arity}) or
        Enum.any?(clauses, & &1.raises?) or
        not Enum.any?(clauses, & &1.total?) or
        MapSet.member?(raising, {mod, name, arity})
    end)
    |> Enum.map(fn %{path: path, name: name, arity: arity, clauses: clauses} ->
      build_issue(path, List.last(clauses).meta, name, arity)
    end)
    |> Enum.sort_by(&{&1.meta.path, &1.meta.line})
  end

  defp collect_project(files) do
    Enum.reduce(files, {MapSet.new(), %{}, []}, fn {path, ast}, acc ->
      collect_file(path, ast, acc)
    end)
  end

  defp collect_file(path, ast, {direct_raising, call_edges, bang_defs}) do
    modules = extract_modules(ast)

    Enum.reduce(modules, {direct_raising, call_edges, bang_defs}, fn {mod, body}, {dr, ce, bds} ->
      aliases = collect_aliases(body)
      callbacks = impl_functions(body)

      {_body, {dr, ce, clauses_by_name}} =
        Macro.prewalk(body, {dr, ce, %{}}, fn
          {def_kind, meta, [head, [{:do, fun_body}]]} = node, {dr_acc, ce_acc, bang_acc}
          when def_kind in [:def, :defp] ->
            case def_name_arities(head) do
              {:ok, name, arities} ->
                raises? = can_raise?(fun_body)
                callees = extract_callees(fun_body, mod, aliases)

                dr_acc =
                  if raises?,
                    do: Enum.reduce(arities, dr_acc, &MapSet.put(&2, {mod, name, &1})),
                    else: dr_acc

                ce_acc =
                  Enum.reduce(arities, ce_acc, fn arity, map ->
                    Map.update(map, {mod, name, arity}, callees, &MapSet.union(&1, callees))
                  end)

                bang_acc =
                  if bang_def_name?(name) do
                    max_arity = List.last(arities)
                    entry = %{meta: meta, raises?: raises?, total?: total_head?(head)}
                    Map.update(bang_acc, {name, max_arity}, [entry], &[entry | &1])
                  else
                    bang_acc
                  end

                {node, {dr_acc, ce_acc, bang_acc}}

              :error ->
                {node, {dr_acc, ce_acc, bang_acc}}
            end

          node, acc ->
            {node, acc}
        end)

      new_bangs =
        for {{name, arity}, clauses} <- clauses_by_name do
          %{path: path, mod: mod, name: name, arity: arity, callbacks: callbacks, clauses: clauses}
        end

      {dr, ce, new_bangs ++ bds}
    end)
  end

  defp propagate_raises(raising, call_edges) do
    newly_raising =
      for {key, callees} <- call_edges,
          not MapSet.member?(raising, key),
          Enum.any?(callees, &MapSet.member?(raising, &1)),
          do: key

    if newly_raising == [] do
      raising
    else
      propagate_raises(Enum.into(newly_raising, raising), call_edges)
    end
  end

  defp extract_modules(ast) do
    {_ast, modules} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [{:__aliases__, _, parts}, [do: body]]} = node, acc ->
          {node, [{Module.concat(parts), body} | acc]}

        node, acc ->
          {node, acc}
      end)

    case modules do
      [] -> [{nil, ast}]
      list -> Enum.reverse(list)
    end
  end

  defp collect_aliases(body) do
    {_body, aliases} =
      Macro.prewalk(body, %{}, fn
        {:alias, _, [{:__aliases__, _, parts}]} = node, acc ->
          {node, Map.put(acc, List.last(parts), parts)}

        {:alias, _, [{:__aliases__, _, parts}, opts]} = node, acc when is_list(opts) ->
          case Keyword.get(opts, :as) do
            {:__aliases__, _, [short]} -> {node, Map.put(acc, short, parts)}
            _ -> {node, Map.put(acc, List.last(parts), parts)}
          end

        {:alias, _, [{{:., _, [{:__aliases__, _, prefix}, :{}]}, _, multi}]} = node, acc ->
          acc =
            Enum.reduce(multi, acc, fn
              {:__aliases__, _, sub}, map -> Map.put(map, List.last(sub), prefix ++ sub)
              _, map -> map
            end)

          {node, acc}

        node, acc ->
          {node, acc}
      end)

    aliases
  end

  defp extract_callees(body, current_mod, aliases) do
    {_body, callees} =
      Macro.prewalk(body, MapSet.new(), fn
        {:|>, _, [_lhs, {{:., _, [mod_ast, fun]}, _, args}]} = node, acc
        when is_atom(fun) and is_list(args) ->
          case resolve_module(mod_ast, current_mod, aliases) do
            {:ok, mod} -> {node, MapSet.put(acc, {mod, fun, length(args) + 1})}
            :error -> {node, acc}
          end

        {:|>, _, [_lhs, {fun, _, args}]} = node, acc
        when is_atom(fun) and is_list(args) ->
          {node, MapSet.put(acc, {current_mod, fun, length(args) + 1})}

        {{:., _, [mod_ast, fun]}, _, args} = node, acc
        when is_atom(fun) and is_list(args) ->
          case resolve_module(mod_ast, current_mod, aliases) do
            {:ok, mod} -> {node, MapSet.put(acc, {mod, fun, length(args)})}
            :error -> {node, acc}
          end

        {fun, _, args} = node, acc
        when is_atom(fun) and is_list(args) ->
          {node, MapSet.put(acc, {current_mod, fun, length(args)})}

        node, acc ->
          {node, acc}
      end)

    callees
  end

  defp resolve_module({:__MODULE__, _, _}, current_mod, _aliases) when not is_nil(current_mod),
    do: {:ok, current_mod}

  defp resolve_module({:__aliases__, _, [first | rest]}, _current_mod, aliases) when is_atom(first) do
    parts =
      case Map.get(aliases, first) do
        nil -> [first | rest]
        expanded -> expanded ++ rest
      end

    {:ok, Module.concat(parts)}
  end

  defp resolve_module(_, _, _), do: :error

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
          case def_name_arities(head) do
            {:ok, name, arities} ->
              if bang_def_name?(name),
                do: {[{name, List.last(arities)} | keys], false},
                else: {keys, false}

            :error ->
              {keys, false}
          end

        _other, {keys, _impl?} ->
          {keys, false}
      end)

    keys
  end

  defp def_name_arities({:when, _, [{name, _, args}, _guard]}),
    do: classify_def(name, args)

  defp def_name_arities({name, _, args}), do: classify_def(name, args)
  defp def_name_arities(_), do: :error

  defp classify_def(name, nil) when is_atom(name), do: {:ok, name, [0]}

  defp classify_def(name, args) when is_atom(name) and is_list(args) do
    max_arity = length(args)
    defaults = Enum.count(args, &match?({:\\, _, _}, &1))
    {:ok, name, Enum.to_list((max_arity - defaults)..max_arity)}
  end

  defp classify_def(_, _), do: :error

  defp bang_def_name?(name) when is_atom(name) do
    name_str = Atom.to_string(name)
    String.ends_with?(name_str, "!") and String.length(name_str) > 1
  end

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

  defp build_issue(path, meta, name, arity) do
    %Issue{
      rule: :bang_function_that_doesnt_raise,
      message:
        "`#{name}/#{arity}` has the `!` suffix but nothing in it raises: no `raise`, " <>
          "`throw` or `exit`, no assertive match, no call to another bang function, " <>
          "and a clause that accepts every argument. Either make it " <>
          "raise on failure or drop the `!` (and return `{:ok, _} | {:error, _}`).",
      meta: %{line: Keyword.get(meta, :line), path: path}
    }
  end
end
