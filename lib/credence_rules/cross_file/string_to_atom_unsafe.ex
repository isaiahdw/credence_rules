defmodule CredenceRules.CrossFile.StringToAtomUnsafe do
  @moduledoc """
  Safety rule: `String.to_atom/1` and `:erlang.binary_to_atom/1,2`
  silently grow the atom table.

  Atoms are not garbage-collected. Every distinct atom occupies a slot
  in the global atom table (default capacity ~1M). Once exhausted, the
  BEAM crashes the entire node — there's no way to free atoms. Any
  code path that turns *untrusted input* into atoms via `to_atom` is
  a DoS vector.

  The fix is `String.to_existing_atom/1` (or
  `:erlang.binary_to_existing_atom/1,2`) which raises `ArgumentError`
  if the atom doesn't already exist. Trusted, bounded inputs (a
  whitelist of rule names, a fixed enum) are safe with `to_atom`; the
  rule skips the bounded shapes it can recognise (see "Not flagged")
  and reports the rest for review.

  ## Bad

      # `name` comes from a JSON payload — attacker controls the
      # atom-table-growth rate.
      type = String.to_atom(payload["type"])

  ## Good

      # The atom exists if and only if your code already mentions it
      # somewhere — bounded by your own surface area.
      type = String.to_existing_atom(payload["type"])

  ## Atom-literal interpolation is a different rule

  Elixir lowers `:"a_\#{b}"` to `:erlang.binary_to_atom(<<…>>, :utf8)`
  — the exact call this rule matches. Those sites are reported by
  `atom_interpolation` instead, because the advice below does not fit
  them: there is no interpolation sugar for `binary_to_existing_atom`,
  so "use the existing-atom variant" is not an actionable fix. This
  rule defers to
  `CredenceRules.Pattern.AtomInterpolation.interpolated_binary?/1`
  so each site is reported exactly once.

  What stays here: `String.to_atom/1`, `:erlang.list_to_atom/1`, and
  `binary_to_atom` on a non-literal first argument — where swapping in
  the existing-atom variant is the right fix as written.

  ## Not flagged

  - **Test files**: a file under a `test` directory, a `*_test.exs`
    file, or a module that uses `ExUnit.Case`.
  - **A value checked against an allowlist**: the argument is a
    variable that a surrounding guard or condition tests with `in` —
    a `when` guard on the function head or on a `case` / `fn` clause,
    a `cond` clause, the `if` whose `do` block holds the call, or a
    `for` filter.

        def language(name) when name in ["elixir", "erlang"], do: String.to_atom(name)

        if level in levels, do: String.to_atom(level)

  - **A value drawn from a fixed collection**: the argument is a
    variable that iterates a literal list, a `~w` sigil, a literal
    range or a module attribute, in a `for` generator or an `Enum`
    function.
  - **The name of an atom, read back**: the argument is, or is a
    variable matched from, `Atom.to_string/1`, iterates a list built
    from it, or is bound from a `defp` parameter whose every call site
    in the module passes `Atom.to_string/1`. The atom exists already.

        names = for {var, _} <- vars, name = Atom.to_string(var), do: name
        for name <- names, do: Keyword.get(binding, String.to_atom(name))

  - **A call to a project function returning string literals**: the
    argument (or every dynamic part of an interpolated string) calls a
    project function whose every clause returns a string literal.
  - **An environment variable**: the argument is, or is a variable
    matched from, `System.get_env/1,2` or `System.fetch_env!/1`, also
    through `String.trim/1`, `String.downcase/1`, `String.upcase/1`,
    `String.capitalize/1` and `String.split/2,3`. The operator sets it
    once, for the life of the node.

        if keys = System.get_env("LOG_METADATA") do
          for key <- String.split(keys, ","), do: String.to_atom(key)
        end

  - **An internal name built around an argument**: the argument is an
    interpolated string with literal text in which every interpolated
    value is a parameter of the enclosing `defp`, or an allowlisted or
    iterated variable as above: `String.to_atom("old_\#{flag}")`.
  - **Node names and cookies**: the argument, or the variable the
    result is matched into, is named for a node or a cookie
    (`String.to_atom(cookie)`, `node = String.to_atom(data.name)`,
    `String.to_atom(NodePool.get_name())`,
    `String.to_atom(System.fetch_env!("RELEASE_COOKIE"))`).
    Distribution takes both as atoms, so a new atom is the only option.

  ## Allowlist

  When you legitimately need to mint new atoms from a bounded source
  (e.g. test-rule discovery, codegen), suppress with a reason:

      # credence:string_to_atom_unsafe — bounded: keys come from the
      #   compile-time @rule_names list, not from user input
      type = String.to_atom(name)
  """

  @behaviour CredenceRules.CrossFile.Rule

  alias Credence.Issue
  alias CredenceRules.{AstKeyword, AtomSource, SourcerorAst, TestPath}
  alias CredenceRules.Pattern.AtomInterpolation

  @distribution_words ~w(node nodes cookie cookies)
  @def_forms [:def, :defp, :defmacro, :defmacrop]

  @doc false
  def confidence, do: :medium

  @doc false
  def do_not,
    do: "Do not swap to `List.to_atom/1` or `Module.concat/1`: the atom table still grows with the input."

  @impl true
  def check(files, _opts) do
    prod_files =
      for {path, ast} <- files,
          ast = SourcerorAst.unwrap_literals(ast),
          not TestPath.test_code?(ast, source_path: path),
          do: {path, ast}

    literal_funs = collect_literal_string_funs(prod_files)

    prod_files
    |> Enum.flat_map(fn {path, ast} -> check_file(path, ast, literal_funs) end)
    |> Enum.sort_by(&{&1.meta.path, &1.meta.line})
  end

  defp check_file(path, ast, literal_funs) do
    modules = extract_modules(ast)

    Enum.flat_map(modules, fn {mod, body} ->
      aliases = collect_aliases(body)
      atom_param_vars = defp_atom_to_string_vars(body)

      for {node, context} <- AtomSource.sites(body, &(conversion(&1) != nil)),
          {meta, arg, name, replacement} = conversion(node),
          not bounded?(arg, context, mod, aliases, literal_funs, atom_param_vars),
          not distribution_name?(arg, context),
          do: build_issue(path, meta, name, replacement)
    end)
  end

  defp conversion({{:., _, [{:__aliases__, _, [:String]}, :to_atom]}, meta, [arg]}),
    do: {meta, arg, "String.to_atom/1", "String.to_existing_atom/1"}

  # `:"a_#{b}"` lowers to `:erlang.binary_to_atom/2` and belongs to
  # `atom_interpolation`.
  defp conversion({{:., _, [:erlang, :binary_to_atom]}, meta, [arg | _] = args})
       when length(args) in [1, 2] do
    if not AtomInterpolation.interpolated_binary?(arg),
      do: {meta, arg, ":erlang.binary_to_atom/#{length(args)}", ":erlang.binary_to_existing_atom"}
  end

  defp conversion({{:., _, [:erlang, :list_to_atom]}, meta, [arg]}),
    do: {meta, arg, ":erlang.list_to_atom/1", ":erlang.list_to_existing_atom"}

  defp conversion(_node), do: nil

  defp bounded?(arg, context, mod, aliases, literal_funs, atom_param_vars) do
    AtomSource.bounded_value?(arg, context) or
      atom_param_var?(arg, context, atom_param_vars) or
      literal_string_call?(arg, mod, aliases, literal_funs) or
      (AtomSource.literal_text(arg) != "" and
         bounded_interpolation?(arg, context, mod, aliases, literal_funs, atom_param_vars))
  end

  defp atom_param_var?({name, _, var_context}, context, atom_param_vars)
       when is_atom(name) and is_atom(var_context) do
    context.function == :defp and
      MapSet.member?(context.params, name) and
      not MapSet.member?(context.rebound, name) and
      case Map.get(atom_param_vars, context.function_key) do
        %MapSet{} = vars -> MapSet.member?(vars, name)
        nil -> false
      end
  end

  defp atom_param_var?(_arg, _context, _atom_param_vars), do: false

  defp bounded_interpolation?({:<<>>, _, parts}, context, mod, aliases, literal_funs, atom_param_vars)
       when is_list(parts) do
    internal = MapSet.difference(AtomInterpolation.internal_names(context), context.rebound)

    Enum.all?(parts, fn
      part when is_binary(part) ->
        true

      {:"::", _, [{{:., _, [Kernel, :to_string]}, _, [expr]}, {:binary, _, _}]} ->
        bounded_interp_expr?(expr, context, internal, mod, aliases, literal_funs, atom_param_vars)

      {:"::", _, [{{:., _, [{:__aliases__, _, [:Kernel]}, :to_string]}, _, [expr]}, {:binary, _, _}]} ->
        bounded_interp_expr?(expr, context, internal, mod, aliases, literal_funs, atom_param_vars)

      {:"::", _, [expr, {:binary, _, _}]} ->
        bounded_interp_expr?(expr, context, internal, mod, aliases, literal_funs, atom_param_vars)

      _ ->
        false
    end)
  end

  defp bounded_interpolation?(_arg, _context, _mod, _aliases, _literal_funs, _atom_param_vars), do: false

  defp bounded_interp_expr?(expr, context, internal, mod, aliases, literal_funs, atom_param_vars) do
    case expr do
      {name, _, var_context} when is_atom(name) and is_atom(var_context) ->
        MapSet.member?(internal, name) or atom_param_var?(expr, context, atom_param_vars)

      _ ->
        AtomSource.bounded_value?(expr, context) or
          literal_string_call?(expr, mod, aliases, literal_funs)
    end
  end

  defp literal_string_call?({:|>, _, [_lhs, {{:., _, [mod_ast, fun]}, _, args}]}, mod, aliases, literal_funs)
       when is_atom(fun) and is_list(args) do
    remote_literal_fun?(mod_ast, fun, length(args) + 1, mod, aliases, literal_funs)
  end

  defp literal_string_call?({:|>, _, [_lhs, {fun, _, args}]}, mod, _aliases, literal_funs)
       when is_atom(fun) and is_list(args) do
    local_literal_fun?(mod, fun, length(args) + 1, literal_funs)
  end

  defp literal_string_call?({{:., _, [mod_ast, fun]}, _, args}, mod, aliases, literal_funs)
       when is_atom(fun) and is_list(args) do
    remote_literal_fun?(mod_ast, fun, length(args), mod, aliases, literal_funs)
  end

  defp literal_string_call?({fun, _, args}, mod, _aliases, literal_funs)
       when is_atom(fun) and is_list(args) do
    local_literal_fun?(mod, fun, length(args), literal_funs)
  end

  defp literal_string_call?(_expr, _mod, _aliases, _literal_funs), do: false

  defp remote_literal_fun?(mod_ast, fun, arity, mod, aliases, literal_funs) do
    case resolve_module(mod_ast, mod, aliases) do
      {:ok, resolved} -> MapSet.member?(literal_funs, {resolved, :def, fun, arity})
      :error -> false
    end
  end

  defp local_literal_fun?(mod, fun, arity, literal_funs) do
    MapSet.member?(literal_funs, {mod, :def, fun, arity}) or
      MapSet.member?(literal_funs, {mod, :defp, fun, arity})
  end

  # Collects `{mod, def_kind, fun, arity}` for every function in `files`
  # whose every clause (including `rescue`/`catch`/`else` branches)
  # returns a string literal.
  defp collect_literal_string_funs(files) do
    {clauses_by_key, arities_by_key} =
      Enum.reduce(files, {%{}, %{}}, fn {_path, ast}, acc ->
        Enum.reduce(extract_modules(ast), acc, &collect_module_literal_funs/2)
      end)

    for {{mod, def_kind, name, max_arity} = key, bodies} <- clauses_by_key,
        bodies != [],
        Enum.all?(bodies, &returns_string_literal?/1),
        arity <- Map.get(arities_by_key, key, [max_arity]),
        into: MapSet.new(),
        do: {mod, def_kind, name, arity}
  end

  defp collect_module_literal_funs({mod, body}, acc) do
    {_body, updated} =
      Macro.prewalk(body, acc, fn
        {def_kind, _, [head, blocks]} = node, {clauses, arities}
        when def_kind in [:def, :defp] and is_list(blocks) ->
          case def_name_arities(head) do
            {:ok, name, max_arity, callable_arities} ->
              key = {mod, def_kind, name, max_arity}
              branch_bodies = def_block_bodies(blocks)
              clauses = Map.update(clauses, key, branch_bodies, &(branch_bodies ++ &1))
              arities = merge_arities(arities, key, callable_arities)
              {node, {clauses, arities}}

            :error ->
              {node, {clauses, arities}}
          end

        {def_kind, _, [head]} = node, {clauses, arities} when def_kind in [:def, :defp] ->
          case def_name_arities(head) do
            {:ok, name, max_arity, callable_arities} ->
              key = {mod, def_kind, name, max_arity}
              {node, {clauses, merge_arities(arities, key, callable_arities)}}

            :error ->
              {node, {clauses, arities}}
          end

        node, state ->
          {node, state}
      end)

    updated
  end

  defp merge_arities(arities, key, callable_arities) do
    Map.update(arities, key, callable_arities, &Enum.uniq(callable_arities ++ &1))
  end

  defp def_block_bodies(blocks) do
    do_bodies =
      case AstKeyword.get(blocks, :do) do
        nil -> []
        body -> [body]
      end

    clause_bodies =
      for key <- [:rescue, :catch, :else],
          clauses = AstKeyword.get(blocks, key),
          is_list(clauses),
          clause <- clauses do
        case clause do
          {:->, _, [_, body]} -> body
          other -> other
        end
      end

    do_bodies ++ clause_bodies
  end

  defp returns_string_literal?(expr) when is_binary(expr), do: true

  defp returns_string_literal?({:__block__, _, [_ | _] = exprs}),
    do: exprs |> List.last() |> returns_string_literal?()

  defp returns_string_literal?({:if, _, [_cond, blocks]}) when is_list(blocks) do
    case {AstKeyword.get(blocks, :do), AstKeyword.get(blocks, :else)} do
      {do_branch, else_branch} when not is_nil(do_branch) and not is_nil(else_branch) ->
        returns_string_literal?(do_branch) and returns_string_literal?(else_branch)

      _ ->
        false
    end
  end

  defp returns_string_literal?({:case, _, [_expr, blocks]}) when is_list(blocks) do
    case AstKeyword.get(blocks, :do) do
      [_ | _] = clauses -> Enum.all?(clauses, fn {:->, _, [_, body]} -> returns_string_literal?(body) end)
      _ -> false
    end
  end

  defp returns_string_literal?({:cond, _, [blocks]}) when is_list(blocks) do
    case AstKeyword.get(blocks, :do) do
      [_ | _] = clauses -> Enum.all?(clauses, fn {:->, _, [_, body]} -> returns_string_literal?(body) end)
      _ -> false
    end
  end

  defp returns_string_literal?(_), do: false

  # Maps `{fun, arity}` to the set of parameter variables bound in that
  # `defp` where every call site in the module passes `Atom.to_string/1`.
  defp defp_atom_to_string_vars(body) do
    state = %{heads: %{}, defaults: %{}, calls: %{}, disqualified: MapSet.new()}
    {_body, collected} = Macro.prewalk(body, state, &collect_defp_usage/2)

    for {{fun, max_arity} = key, param_lists} <- collected.heads,
        vars = safe_defp_vars(fun, max_arity, param_lists, collected),
        MapSet.size(vars) > 0,
        into: %{} do
      {key, vars}
    end
  end

  defp collect_defp_usage({def_kind, _, [head, blocks]}, state)
       when def_kind in @def_forms and is_list(blocks) do
    state = if def_kind == :defp, do: record_defp_head(state, head, true), else: state
    {default_exprs(head) ++ blocks, state}
  end

  defp collect_defp_usage({def_kind, _, [head]}, state) when def_kind in @def_forms do
    state = if def_kind == :defp, do: record_defp_head(state, head, false), else: state
    {default_exprs(head), state}
  end

  defp collect_defp_usage({:|>, _, [lhs, {fun, _, args}]}, state)
       when is_atom(fun) and (is_list(args) or is_nil(args)) do
    all_args = [lhs | args || []]
    {all_args, record_call(state, fun, all_args)}
  end

  defp collect_defp_usage({:&, _, [{:/, _, [{fun, _, ctx}, arity]}]} = node, state)
       when is_atom(fun) and is_atom(ctx) and is_integer(arity) do
    {node, disqualify(state, {fun, arity})}
  end

  defp collect_defp_usage({:&, _, [capture_body]} = node, state) do
    {node, disqualify_capture_calls(capture_body, state)}
  end

  defp collect_defp_usage({:apply, _, [fun, args]} = node, state) when is_atom(fun) do
    {node, disqualify_apply(state, fun, args)}
  end

  defp collect_defp_usage({:apply, _, [_mod, fun, args]} = node, state) when is_atom(fun) do
    {node, disqualify_apply(state, fun, args)}
  end

  defp collect_defp_usage({{:., _, [mod_ast, :apply]}, _, apply_args} = node, state)
       when is_list(apply_args) do
    case apply_target(mod_ast, apply_args) do
      {:ok, fun, args} -> {node, disqualify_apply(state, fun, args)}
      :error -> {node, state}
    end
  end

  defp collect_defp_usage({fun, _, args} = node, state) when is_atom(fun) and is_list(args) do
    {node, record_call(state, fun, args)}
  end

  defp collect_defp_usage(node, state), do: {node, state}

  defp apply_target(mod_ast, [fun, args]) when is_atom(fun) do
    if apply_module?(mod_ast), do: {:ok, fun, args}, else: :error
  end

  defp apply_target(mod_ast, [_target_mod, fun, args]) when is_atom(fun) do
    if apply_module?(mod_ast), do: {:ok, fun, args}, else: :error
  end

  defp apply_target(_mod_ast, _apply_args), do: :error

  defp apply_module?(:erlang), do: true
  defp apply_module?({:__aliases__, _, [:Kernel]}), do: true
  defp apply_module?(_), do: false

  defp record_defp_head(state, head, include_clause?) do
    case def_head_params(head) do
      {:ok, {_fun, max_arity} = key, params} ->
        defaults = record_defaults(state.defaults, key, params, max_arity)

        heads =
          if include_clause?,
            do: Map.update(state.heads, key, [params], &[params | &1]),
            else: state.heads

        %{state | heads: heads, defaults: defaults}

      :error ->
        state
    end
  end

  defp record_defaults(defaults_map, key, params, max_arity) do
    default_indices =
      for {param, idx} <- Enum.with_index(params),
          match?({:\\, _, [_, _]}, param),
          do: idx

    case default_indices do
      [] ->
        defaults_map

      indices ->
        min_arity = max_arity - length(indices)
        trailing? = indices == Enum.to_list(min_arity..(max_arity - 1)//1)
        Map.put(defaults_map, key, {min_arity, trailing?})
    end
  end

  defp record_call(state, fun, args) do
    key = {fun, length(args)}
    %{state | calls: Map.update(state.calls, key, [args], &[args | &1])}
  end

  defp disqualify(state, entry) do
    %{state | disqualified: MapSet.put(state.disqualified, entry)}
  end

  defp disqualify_apply(state, fun, args) do
    entry = if is_list(args), do: {fun, length(args)}, else: {fun, :any}
    disqualify(state, entry)
  end

  defp disqualify_capture_calls(ast, state) do
    {_ast, updated} =
      Macro.prewalk(ast, state, fn
        {:|>, _, [lhs, {fun, _, args}]}, acc when is_atom(fun) and (is_list(args) or is_nil(args)) ->
          all_args = [lhs | args || []]
          {all_args, disqualify(acc, {fun, length(all_args)})}

        {fun, _, args} = node, acc when is_atom(fun) and is_list(args) ->
          {node, disqualify(acc, {fun, length(args)})}

        node, acc ->
          {node, acc}
      end)

    updated
  end

  defp safe_defp_vars(fun, max_arity, param_lists, collected) do
    {min_arity, trailing_defaults?} = Map.get(collected.defaults, {fun, max_arity}, {max_arity, true})
    arities = min_arity..max_arity
    all_calls = Enum.flat_map(arities, &Map.get(collected.calls, {fun, &1}, []))

    cond do
      all_calls == [] ->
        MapSet.new()

      Enum.any?(arities, &disqualified?({fun, &1}, collected.disqualified)) ->
        MapSet.new()

      not trailing_defaults? and Enum.any?(all_calls, &(length(&1) < max_arity)) ->
        MapSet.new()

      true ->
        safe_indices =
          for idx <- 0..(max_arity - 1)//1,
              Enum.all?(all_calls, &safe_call_arg?(&1, idx)),
              into: MapSet.new(),
              do: idx

        extract_consistent_safe_vars(param_lists, safe_indices)
    end
  end

  defp safe_call_arg?(call_args, idx) do
    idx < length(call_args) and atom_to_string_call?(Enum.at(call_args, idx))
  end

  defp extract_consistent_safe_vars(param_lists, safe_indices) do
    {safe_vars, unsafe_vars} =
      Enum.reduce(param_lists, {MapSet.new(), MapSet.new()}, fn params, {safe, unsafe} ->
        {safe, unsafe, _idx} =
          Enum.reduce(params, {safe, unsafe, 0}, fn param, {safe_acc, unsafe_acc, idx} ->
            vars = bound_vars(param)

            if MapSet.member?(safe_indices, idx),
              do: {Enum.into(vars, safe_acc), unsafe_acc, idx + 1},
              else: {safe_acc, Enum.into(vars, unsafe_acc), idx + 1}
          end)

        {safe, unsafe}
      end)

    MapSet.difference(safe_vars, unsafe_vars)
  end

  defp default_exprs({:when, _, [head, _guard]}), do: default_exprs(head)

  defp default_exprs({_name, _, args}) when is_list(args) do
    for {:\\, _, [_param, default]} <- args, do: default
  end

  defp default_exprs(_head), do: []

  defp disqualified?({fun, _arity} = key, disqualified) do
    MapSet.member?(disqualified, key) or MapSet.member?(disqualified, {fun, :any})
  end

  defp atom_to_string_call?({{:., _, [{:__aliases__, _, [:Atom]}, :to_string]}, _, [_]}), do: true
  defp atom_to_string_call?(_), do: false

  defp def_head_params({:when, _, [head, _guard]}), do: def_head_params(head)

  defp def_head_params({name, _, args}) when is_atom(name) and is_list(args),
    do: {:ok, {name, length(args)}, args}

  defp def_head_params(_), do: :error

  defp bound_vars(pattern) do
    {_ast, vars} =
      Macro.prewalk(pattern, [], fn
        {:^, _, _}, acc -> {[], acc}
        {:\\, _, [param, _default]}, acc -> {param, acc}
        {:"::", _, [left, _spec]}, acc -> {left, acc}
        {name, _, ctx} = node, acc when is_atom(name) and is_atom(ctx) and name != :_ -> {node, [name | acc]}
        node, acc -> {node, acc}
      end)

    vars
  end

  defp extract_modules(ast) do
    {top_level, modules} = extract_nested_modules(ast, [])

    case modules do
      [] -> [{nil, ast}]
      list -> [{nil, top_level} | Enum.reverse(list)]
    end
  end

  defp extract_nested_modules(ast, parent_parts) do
    Macro.prewalk(ast, [], fn
      {:defmodule, _, [{:__aliases__, _, parts}, blocks]} = node, acc when is_list(blocks) ->
        case AstKeyword.get(blocks, :do) do
          nil ->
            {node, acc}

          body ->
            full_parts = parent_parts ++ parts
            {stripped_body, nested} = extract_nested_modules(body, full_parts)
            {nil, nested ++ [{full_parts, stripped_body} | acc]}
        end

      node, acc ->
        {node, acc}
    end)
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

  defp resolve_module({:__MODULE__, _, _}, current_mod, _aliases) when not is_nil(current_mod),
    do: {:ok, current_mod}

  defp resolve_module({:__aliases__, _, [first | rest]}, _current_mod, aliases) when is_atom(first) do
    parts =
      case Map.get(aliases, first) do
        nil -> [first | rest]
        expanded -> expanded ++ rest
      end

    {:ok, parts}
  end

  defp resolve_module(_, _, _), do: :error

  defp def_name_arities({:when, _, [{name, _, args}, _guard]}), do: classify_def(name, args)
  defp def_name_arities({name, _, args}), do: classify_def(name, args)
  defp def_name_arities(_), do: :error

  defp classify_def(name, nil) when is_atom(name), do: {:ok, name, 0, [0]}

  defp classify_def(name, args) when is_atom(name) and is_list(args) do
    max_arity = length(args)
    defaults = Enum.count(args, &match?({:\\, _, _}, &1))
    {:ok, name, max_arity, Enum.to_list((max_arity - defaults)..max_arity)}
  end

  defp classify_def(_, _), do: :error

  defp distribution_name?(arg, context) do
    [context.assigned_to | subject_names(arg)]
    |> Enum.flat_map(&words/1)
    |> Enum.any?(&(&1 in @distribution_words))
  end

  # The names that say what the argument is: a variable, the field read,
  # or the function called with its module and string arguments.
  defp subject_names({name, _, var_context}) when is_atom(name) and is_atom(var_context), do: [name]

  defp subject_names({{:., _, [target, name]}, _, args}) when is_atom(name) and is_list(args) do
    segments =
      case target do
        {:__aliases__, _, segments} -> segments
        _target -> []
      end

    [name | segments] ++ Enum.filter(args, &is_binary/1)
  end

  defp subject_names({name, _, args}) when is_atom(name) and is_list(args), do: [name]
  defp subject_names(_arg), do: []

  defp words(nil), do: []

  defp words(name) do
    name
    |> to_string()
    |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1_\\2")
    |> String.downcase()
    |> String.split(~r/[^a-z0-9]+/, trim: true)
  end

  defp build_issue(path, meta, name, replacement) do
    %Issue{
      rule: :string_to_atom_unsafe,
      message:
        "`#{name}` grows the atom table without bound — DoS risk on " <>
          "untrusted input. Use `#{replacement}` to require the atom to " <>
          "already exist, or suppress with a comment if the input set is " <>
          "demonstrably bounded.",
      meta: %{line: Keyword.get(meta, :line), path: path}
    }
  end
end
