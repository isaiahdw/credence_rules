defmodule CredenceRules.AstNormalize do
  @moduledoc """
  Canonical-form + hashing helpers for AST subtrees — the foundation
  for the DRY rules (`repeated_subtree_in_function`,
  `repeated_subtree_in_module`, `repeated_case_arm_body`,
  `cross_file_duplicate_block`, `cross_file_near_duplicate`).

  ## What "normalised" means

  Two subtrees have the same canonical form if they differ only in:

  - Variable names. Variables become placeholders numbered by order of
    first occurrence inside the subtree, so `f(a, b, a)` matches
    `f(x, y, x)` and differs from `f(a, b, c)`.
  - Literal values (numbers and string contents become `:_lit_`).
  - The name of a definition (`def`/`defp`/`defmacro`/`defmacrop`
    head). A helper copied under another name keeps its shape.
  - Spelling of boolean operators: `&&`/`||`/`!` read as
    `and`/`or`/`not`.
  - Spelling of word lists: `~w(a b)` reads as `["a", "b"]`, and
    `~w(a b)a` as `[:a, :b]`.
  - Field order of map and struct literals (and of the fields in a
    `%{map | ...}` update).
  - Metadata (line numbers, trivia) and Sourceror's single-literal
    `__block__` wrappers, so a Sourceror parse and a
    `Code.string_to_quoted/2` parse of the same source agree.

  Operator names, called and captured function names (`&name/1`),
  module aliases, keyword keys, atom values, capture indices (`&1`),
  and control-flow constructs are preserved. Atoms are values in Elixir (`:ok`, `:error`, state-machine
  states, message tags), not labels.

  ## Choosing a minimum size

  `meaningful?/2` filters out trivial subtrees (bare atoms, single
  variables, two-element tuples). The default threshold is 5 AST
  nodes, tuneable per rule.

  ## Public API

  - `canonicalize/2` — the canonical form, a deterministic Elixir term.
  - `hash/2` — a 64-bit digest of `canonicalize/2`, for clustering
    subtrees.
  - `meaningful?/2` — true if the subtree has at least `min_nodes`
    AST nodes.
  - `count_nodes/1` — node count of an AST subtree.
  """

  @type canonical :: term()

  @empty_env {%{}, 0}
  @special_vars [:__MODULE__, :__ENV__, :__DIR__, :__CALLER__, :__STACKTRACE__, :_]
  @def_forms [:def, :defp, :defmacro, :defmacrop]
  @boolean_spelling %{&&: :and, ||: :or, !: :not}

  @doc """
  Returns the canonical form of `ast`.

  ## Options

  - `:preserve_literals` — keep number and string values verbatim, for
    rules that distinguish lookup tables (`:a -> 1; :b -> 2`) from
    duplicates. Defaults to `false`.
  - `:variables` — `:positional` numbers each variable by first
    occurrence; `:collapsed` maps every variable to one placeholder,
    which keeps two trees comparable node-by-node when one of them has
    an extra binding. Defaults to `:positional`.
  """
  @spec canonicalize(Macro.t(), keyword()) :: canonical()
  def canonicalize(ast, opts \\ []) do
    mode = %{
      keep_literals?: Keyword.get(opts, :preserve_literals, false),
      positional?: Keyword.get(opts, :variables, :positional) == :positional
    }

    {canon, _env} = walk(ast, mode, @empty_env)
    canon
  end

  @doc """
  Hash of the canonical form, suitable for clustering. Takes the same
  options as `canonicalize/2`.
  """
  @spec hash(Macro.t(), keyword()) :: non_neg_integer()
  def hash(ast, opts \\ []) do
    # 64 bits of SHA-256: clustering groups by this value alone, and a
    # scan hashes enough fragments that a 27-bit `:erlang.phash2/1`
    # would put unrelated subtrees in one cluster.
    <<digest::unsigned-64, _rest::binary>> =
      :crypto.hash(:sha256, :erlang.term_to_binary(canonicalize(ast, opts), [:deterministic]))

    digest
  end

  @doc """
  True if the subtree has at least `min_nodes` AST nodes. A "node"
  is anything `Macro.prewalk` visits: tuples, atoms, literals.

  The default of 5 filters single statements (`x = y`, `foo(x)`,
  `:ok`) and admits short two-call sequences.
  """
  @spec meaningful?(Macro.t(), non_neg_integer()) :: boolean()
  def meaningful?(ast, min_nodes \\ 5) do
    count_nodes(ast) >= min_nodes
  end

  @doc "Count AST nodes (anything `Macro.prewalk` visits)."
  @spec count_nodes(Macro.t()) :: non_neg_integer()
  def count_nodes(ast) do
    {_ast, count} =
      Macro.prewalk(ast, 0, fn node, acc -> {node, acc + 1} end)

    count
  end

  # `env` is `{names, next}`: the placeholder index of each variable
  # name in scope, and the next free index. It threads through the walk
  # in source order, except inside map fields, which are sorted first
  # so the numbering follows the sorted order.
  #
  # Scopes follow the language: a definition numbers its variables from
  # zero and shares none with its surroundings, and the patterns of a
  # `->` clause bind fresh variables that last for that clause.

  defp walk({:__block__, _meta, [literal]} = node, mode, env) do
    if wrapped_literal?(literal), do: walk(literal, mode, env), else: walk_call(node, mode, env)
  end

  defp walk({sigil, _meta, [{:<<>>, _, [words]}, modifiers]}, mode, env)
       when sigil in [:sigil_w, :sigil_W] and is_binary(words) and is_list(modifiers) do
    walk(expand_words(words, modifiers), mode, env)
  end

  defp walk({:&, _meta, [index]}, _mode, env) when is_integer(index) do
    {{:&, [], [index]}, env}
  end

  defp walk({:&, meta, [{:/, slash_meta, [target, {:__block__, _, [arity]}]}]}, mode, env)
       when is_integer(arity) do
    walk({:&, meta, [{:/, slash_meta, [target, arity]}]}, mode, env)
  end

  # `&Mod.name/arity`: the arity selects the function, so it is kept.
  defp walk({:&, _meta, [{:/, _, [{{:., _, _}, _, []} = remote, arity]}]}, mode, env)
       when is_integer(arity) do
    {remote, env} = walk(remote, mode, env)
    {{:&, [], [{:/, [], [remote, arity]}]}, env}
  end

  # `&name/arity`: the name parses like a variable and is a function.
  defp walk({:&, _meta, [{:/, _, [{name, _, context}, arity]}]}, _mode, env)
       when is_atom(name) and is_atom(context) and is_integer(arity) do
    {{:&, [], [{:/, [], [name, arity]}]}, env}
  end

  defp walk({kind, _meta, [head | rest]}, mode, env) when kind in @def_forms do
    {definition, _inner} = walk_headed(kind, head, rest, mode, @empty_env)
    {definition, env}
  end

  # The left side of a `cond` clause is an expression, not a pattern.
  defp walk({:cond, _meta, [[{key, clauses}]]}, mode, env) when is_list(clauses) do
    clauses =
      Enum.map(clauses, fn
        {:->, meta, args} -> {:_cond_clause_, meta, args}
        other -> other
      end)

    walk_call({:cond, [], [[{key, clauses}]]}, mode, env)
  end

  defp walk({:->, _meta, [patterns, body]}, mode, {names, next}) when is_list(patterns) do
    {shadowed, next} =
      patterns
      |> bound_names()
      |> Enum.reduce({names, next}, fn name, {acc, index} ->
        {Map.put(acc, name, index), index + 1}
      end)

    {patterns, env} = walk_list(patterns, mode, {shadowed, next})
    {body, {_clause_names, next}} = walk(body, mode, env)
    {{:->, [], [patterns, body]}, {names, next}}
  end

  defp walk({:%{}, _meta, fields}, mode, env) when is_list(fields) do
    {fields, env} = fields |> sort_fields() |> walk_list(mode, env)
    {{:%{}, [], fields}, env}
  end

  defp walk({name, _meta, context}, _mode, env)
       when name in @special_vars and is_atom(context),
       do: {{name, [], nil}, env}

  defp walk({name, _meta, context}, mode, env) when is_atom(name) and is_atom(context) do
    variable(name, mode, env)
  end

  defp walk({_form, _meta, args} = node, mode, env) when is_list(args) do
    walk_call(node, mode, env)
  end

  defp walk({left, right}, mode, env) do
    {left, env} = walk(left, mode, env)
    {right, env} = walk(right, mode, env)
    {{left, right}, env}
  end

  defp walk(list, mode, env) when is_list(list), do: walk_list(list, mode, env)

  defp walk(literal, %{keep_literals?: false}, env)
       when is_binary(literal) or is_number(literal),
       do: {:_lit_, env}

  defp walk(other, _mode, env), do: {other, env}

  defp walk_list(list, mode, env), do: Enum.map_reduce(list, env, &walk(&1, mode, &2))

  # Local call, operator, or control-flow construct: the form is kept.
  defp walk_call({form, _meta, args}, mode, env) when is_atom(form) do
    {args, env} = walk_list(args, mode, env)
    {{Map.get(@boolean_spelling, form, form), [], args}, env}
  end

  # Remote or anonymous call: the callee is itself an AST node.
  defp walk_call({form, _meta, args}, mode, env) do
    {form, env} = walk(form, mode, env)
    {args, env} = walk_list(args, mode, env)
    {{form, [], args}, env}
  end

  # A definition, or the `when` of its head: the first argument is the
  # definition head, the rest is ordinary AST.
  defp walk_headed(form, head, rest, mode, env) do
    {head, env} = walk_def_head(head, mode, env)
    {rest, env} = walk_list(rest, mode, env)
    {{form, [], [head | rest]}, env}
  end

  defp walk_def_head({:when, _meta, [call | guards]}, mode, env) do
    walk_headed(:when, call, guards, mode, env)
  end

  defp walk_def_head({name, _meta, args}, mode, env) when is_atom(name) and is_list(args) do
    {args, env} = walk_list(args, mode, env)
    {{:_def_, [], args}, env}
  end

  # `def name` without parentheses parses like a variable.
  defp walk_def_head({name, _meta, context}, _mode, env) when is_atom(name) and is_atom(context),
    do: {{:_def_, [], []}, env}

  defp walk_def_head(other, mode, env), do: walk(other, mode, env)

  defp variable(_name, %{positional?: false}, env), do: {{:_var_, [], nil}, env}

  defp variable(name, _mode, {names, next} = env) do
    case names do
      %{^name => index} -> {{:_var_, [], index}, env}
      _ -> {{:_var_, [], next}, {Map.put(names, name, next), next + 1}}
    end
  end

  # The variables a clause's patterns bind, in source order: every
  # variable outside a pin and outside the guard.
  defp bound_names([{:when, _meta, args}]), do: args |> Enum.drop(-1) |> bound_names()

  defp bound_names(patterns) do
    {_ast, names} =
      Macro.prewalk(patterns, [], fn
        {:^, _, _}, acc ->
          {nil, acc}

        {name, _, context} = node, acc when is_atom(name) and is_atom(context) ->
          if name in @special_vars, do: {node, acc}, else: {node, [name | acc]}

        node, acc ->
          {node, acc}
      end)

    names |> Enum.reverse() |> Enum.uniq()
  end

  defp wrapped_literal?(term)
       when is_atom(term) or is_number(term) or is_binary(term) or is_list(term),
       do: true

  defp wrapped_literal?({_left, _right}), do: true
  defp wrapped_literal?(_), do: false

  defp expand_words(words, modifiers) do
    words = String.split(words)

    case modifiers do
      ~c"a" -> Enum.map(words, &String.to_atom/1)
      ~c"c" -> Enum.map(words, &String.to_charlist/1)
      _ -> words
    end
  end

  # Fields sort by key with literal values kept and variables collapsed,
  # so the order is independent of both the written field order and the
  # variable numbering. The sort is stable for equal keys.
  defp sort_fields([{:|, meta, [base, fields]}]) when is_list(fields) do
    [{:|, meta, [base, sort_fields(fields)]}]
  end

  defp sort_fields(fields) do
    if Enum.all?(fields, &match?({_key, _value}, &1)) do
      Enum.sort_by(fields, fn {key, _value} -> sort_key(key) end)
    else
      fields
    end
  end

  defp sort_key(key) do
    {canon, _env} = walk(key, %{keep_literals?: true, positional?: false}, @empty_env)
    canon
  end
end
