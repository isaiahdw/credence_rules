defmodule CredenceRules.AtomSource do
  @moduledoc """
  Finds the places a file mints atoms at runtime, together with what the
  surrounding code says about where the value comes from, for
  `string_to_atom_unsafe` and `atom_interpolation`.

  `sites/2` walks the AST and returns each node the caller's matcher
  accepts with a context:

  - `:function` — the kind of the enclosing definition (`:def`, `:defp`,
    `:defmacro`, `:defmacrop`), or `nil` outside one.
  - `:function_key` — `{name, arity}` of the enclosing definition, or
    `nil` outside one.
  - `:compile_time?` — the node sits in a module body outside any
    definition, or inside `unquote/1`: it runs when the module compiles.
  - `:params` — the variables bound in the head of that definition.
  - `:rebound` — the variables reassigned or shadowed to an unbounded
    value in the current scope.
  - `:bounded` — the variables in scope whose value is drawn from a
    fixed set (see below).
  - `:collections` — the variables in scope that hold a list of such
    values.
  - `:assigned_to` — the variable the node is matched into
    (`node = String.to_atom(name)`), or `nil`.

  A variable is bounded when:

  - a guard or condition around the node tests it with `in`: a `when`
    guard on the function head or on a `case` / `fn` clause, a `cond`
    clause, the condition of the `if` whose `do` block holds the node,
    or a `for` filter;
  - it iterates a literal list of atoms, strings or numbers, a `~w`
    sigil, a literal range or a module attribute, in a `for` generator
    or as the argument of a function passed to `Enum`;
  - it is matched from an `Enum` or `List` call on such a collection
    earlier in the same block (`color = Enum.at(@colors, n)`);
  - it is matched from the name of an atom (`name = Atom.to_string(var)`:
    the atom exists) or from an environment variable
    (`level = System.get_env("LOG_LEVEL")`: set once by the operator),
    directly or through `String.trim/1`, `String.downcase/1`,
    `String.upcase/1` or `String.capitalize/1`. The match is a
    statement earlier in the same block, the condition of an enclosing
    `if` or `cond` clause, or a `for` filter;
  - it iterates `String.split/2,3` of such a value, a variable matched
    from a collection above, or a variable matched from a `for` whose
    body is such a value.
  """

  alias CredenceRules.AstKeyword

  @typedoc "What the code around a site says about the value."
  @type context :: %{
          function: :def | :defp | :defmacro | :defmacrop | nil,
          function_key: {atom(), non_neg_integer()} | nil,
          params: MapSet.t(atom()),
          rebound: MapSet.t(atom()),
          bounded: MapSet.t(atom()),
          collections: MapSet.t(atom()),
          assigned_to: atom() | nil,
          compile_time?: boolean()
        }

  @definitions [:def, :defp, :defmacro, :defmacrop]

  @env_reads [get_env: 1, get_env: 2, fetch_env!: 1]

  @string_transforms [:trim, :trim_leading, :trim_trailing, :downcase, :upcase, :capitalize]

  @doc """
  Returns `{node, context}` for every node in `ast` that `match?`
  accepts, in source order.

      iex> ast = Code.string_to_quoted!("defp key(type) when type in @types, do: mint(type)")
      iex> [{_node, context}] = CredenceRules.AtomSource.sites(ast, &match?({:mint, _, _}, &1))
      iex> {context.function, context.compile_time?, MapSet.to_list(context.bounded)}
      {:defp, false, [:type]}
  """
  @spec sites(Macro.t(), (Macro.t() -> boolean())) :: [{Macro.t(), context()}]
  def sites(ast, match?) when is_function(match?, 1) do
    context = %{
      function: nil,
      function_key: nil,
      params: MapSet.new(),
      rebound: MapSet.new(),
      bounded: MapSet.new(),
      collections: MapSet.new(),
      assigned_to: nil,
      compile_time?: false
    }

    ast |> visit(context, [], match?) |> Enum.reverse()
  end

  @doc """
  True if `value` is drawn from a fixed set: a bounded variable of
  `context`, the name of an atom, or an environment variable, directly
  or through a `String` function that keeps it one value.

      iex> [{{_, _, [value]}, context}] =
      ...>   CredenceRules.AtomSource.sites(
      ...>     Code.string_to_quoted!("mint(String.trim(System.get_env(name)))"),
      ...>     &match?({:mint, _, _}, &1)
      ...>   )
      iex> CredenceRules.AtomSource.bounded_value?(value, context)
      true
      iex> CredenceRules.AtomSource.bounded_value?(Code.string_to_quoted!("name"), context)
      false
  """
  @spec bounded_value?(Macro.t(), context()) :: boolean()
  def bounded_value?({name, _, var_context}, context) when is_atom(name) and is_atom(var_context),
    do: MapSet.member?(context.bounded, name)

  def bounded_value?({:|>, _, [piped, {callee, meta, args}]}, context) when is_list(args),
    do: bounded_value?({callee, meta, [piped | args]}, context)

  def bounded_value?({{:., _, [{:__aliases__, _, [:Atom]}, :to_string]}, _, [_atom]}, _context), do: true

  def bounded_value?({{:., _, [{:__aliases__, _, [:System]}, function]}, _, args}, _context)
      when is_list(args),
      do: {function, length(args)} in @env_reads

  def bounded_value?({{:., _, [{:__aliases__, _, [:String]}, function]}, _, [subject | _]}, context)
      when function in @string_transforms,
      do: bounded_value?(subject, context)

  def bounded_value?(_value, _context), do: false

  @doc """
  True if every value interpolated into `binary` is a variable in
  `names`. False for a binary with no interpolation.

      iex> {_, _, [binary]} = Code.string_to_quoted!(~S|f("old_\#{flag}")|)
      iex> CredenceRules.AtomSource.interpolates_only?(binary, MapSet.new([:flag]))
      true
      iex> CredenceRules.AtomSource.interpolates_only?(binary, MapSet.new())
      false
  """
  @spec interpolates_only?(Macro.t(), MapSet.t(atom())) :: boolean()
  def interpolates_only?({:<<>>, _, segments}, names) when is_list(segments) do
    interpolated = for {:"::", _, [{_to_string, _, [value]} | _]} <- segments, do: value

    interpolated != [] and
      Enum.all?(interpolated, fn
        {name, _, context} when is_atom(name) and is_atom(context) -> MapSet.member?(names, name)
        _value -> false
      end)
  end

  def interpolates_only?(_node, _names), do: false

  @doc """
  Returns the literal text of an interpolated binary, without the
  interpolated values.

      iex> {_, _, [binary]} = Code.string_to_quoted!(~S|f("\#{base}@\#{host}")|)
      iex> CredenceRules.AtomSource.literal_text(binary)
      "@"
  """
  @spec literal_text(Macro.t()) :: String.t()
  def literal_text({:<<>>, _, segments}) when is_list(segments),
    do: segments |> Enum.filter(&is_binary/1) |> Enum.join()

  def literal_text(binary) when is_binary(binary), do: binary
  def literal_text(_node), do: ""

  defp visit(node, context, acc, match?) do
    acc = if match?.(node), do: [{node, context} | acc], else: acc
    descend(node, %{context | assigned_to: nil}, acc, match?)
  end

  defp head_key({name, _, args}) when is_atom(name) and is_list(args), do: {name, length(args)}
  defp head_key({name, _, _}) when is_atom(name), do: {name, 0}
  defp head_key(_), do: nil

  defp head_params({_name, _, args}) when is_list(args) do
    args |> Enum.flat_map(&pattern_vars/1) |> MapSet.new()
  end

  defp head_params(_head), do: MapSet.new()

  defp descend({kind, _, [head, blocks]}, context, acc, match?)
       when kind in @definitions and is_list(blocks) do
    {head, guards} = split_guard(head)

    context = %{
      context
      | function: kind,
        function_key: head_key(head),
        params: head_params(head),
        rebound: MapSet.new(),
        bounded: tested_with_in(guards),
        collections: MapSet.new(),
        compile_time?: false
    }

    visit(blocks, context, acc, match?)
  end

  defp descend({:cond, _, [blocks]}, context, acc, match?) when is_list(blocks) do
    case AstKeyword.get(blocks, :do) do
      clauses when is_list(clauses) ->
        Enum.reduce(clauses, acc, fn
          {:->, _, [conditions, body]}, acc ->
            acc = visit(conditions, context, acc, match?)
            body_context = Enum.reduce(conditions, context, &after_condition(&2, &1))
            visit(body, body_context, acc, match?)

          clause, acc ->
            visit(clause, context, acc, match?)
        end)

      other ->
        visit(other, context, acc, match?)
    end
  end

  defp descend({:with, _, [_ | _] = args}, context, acc, match?) do
    case List.pop_at(args, -1) do
      {blocks, clauses} when is_list(blocks) ->
        {acc, with_context} =
          Enum.reduce(clauses, {acc, context}, fn clause, {acc, ctx} ->
            {visit(clause, ctx, acc, match?), after_with_clause(ctx, clause)}
          end)

        acc = visit(AstKeyword.get(blocks, :do), with_context, acc, match?)
        visit(AstKeyword.get(blocks, :else), context, acc, match?)

      _ ->
        visit(args, context, acc, match?)
    end
  end

  defp descend({:->, _, [patterns, body]}, context, acc, match?) do
    acc = visit(patterns, context, acc, match?)

    body_context =
      context
      |> rebind(pattern_vars(patterns))
      |> bound(tested_with_in(clause_guards(patterns)))

    visit(body, body_context, acc, match?)
  end

  defp descend({:if, _, [condition, blocks]}, context, acc, match?) when is_list(blocks) do
    acc = visit(condition, context, acc, match?)
    then_block = AstKeyword.get(blocks, :do)
    then_context = after_condition(context, condition)
    acc = visit(then_block, then_context, acc, match?)
    visit(AstKeyword.get(blocks, :else), context, acc, match?)
  end

  defp descend({:for, _, args}, context, acc, match?) when is_list(args) do
    {acc, _context} =
      Enum.reduce(args, {acc, context}, fn arg, {acc, context} ->
        {visit(arg, context, acc, match?), after_clause(context, arg)}
      end)

    acc
  end

  defp descend(
         {:|>, _, [source, {{:., _, [{:__aliases__, _, [:Enum]}, _]} = callee, meta, args}]},
         context,
         acc,
         match?
       )
       when is_list(args),
       do: descend({callee, meta, [source | args]}, context, acc, match?)

  defp descend({{:., _, [{:__aliases__, _, [:Enum]}, _]}, _, [source | rest]}, context, acc, match?) do
    acc = visit(source, context, acc, match?)

    if bounded_collection?(source, context),
      do: Enum.reduce(rest, acc, &visit_iterator(&1, context, &2, match?)),
      else: visit(rest, context, acc, match?)
  end

  defp descend({:__block__, _, statements}, context, acc, match?) when is_list(statements) do
    {acc, _context} =
      Enum.reduce(statements, {acc, context}, fn statement, {acc, context} ->
        {visit(statement, context, acc, match?), after_match(context, statement)}
      end)

    acc
  end

  defp descend({:=, _, [{name, _, var_context} = left, right]}, context, acc, match?)
       when is_atom(name) and is_atom(var_context) do
    acc = visit(left, context, acc, match?)
    visit(right, %{context | assigned_to: name}, acc, match?)
  end

  defp descend({:unquote, _, args}, context, acc, match?) when is_list(args),
    do: visit(args, %{context | compile_time?: true}, acc, match?)

  defp descend({:defmodule, _, [_alias, blocks]}, context, acc, match?) when is_list(blocks) do
    module_context = %{
      context
      | function: nil,
        function_key: nil,
        params: MapSet.new(),
        rebound: MapSet.new(),
        bounded: MapSet.new(),
        collections: MapSet.new(),
        compile_time?: true
    }

    visit(blocks, module_context, acc, match?)
  end

  defp descend({form, _, args}, context, acc, match?) when is_list(args) do
    acc = if is_tuple(form), do: visit(form, context, acc, match?), else: acc
    visit(args, context, acc, match?)
  end

  defp descend({left, right}, context, acc, match?) do
    acc = visit(left, context, acc, match?)
    visit(right, context, acc, match?)
  end

  defp descend(list, context, acc, match?) when is_list(list),
    do: Enum.reduce(list, acc, &visit(&1, context, &2, match?))

  defp descend(_leaf, _context, acc, _match?), do: acc

  # A function passed to `Enum` over a fixed collection: its arguments
  # iterate the collection.
  defp visit_iterator({:fn, _, clauses}, context, acc, match?) do
    Enum.reduce(clauses, acc, fn
      {:->, _, [patterns, body]}, acc ->
        acc = visit(patterns, context, acc, match?)

        body_context =
          context
          |> bound(pattern_vars(patterns))
          |> bound(tested_with_in(clause_guards(patterns)))

        visit(body, body_context, acc, match?)

      clause, acc ->
        visit(clause, context, acc, match?)
    end)
  end

  defp visit_iterator(arg, context, acc, match?), do: visit(arg, context, acc, match?)

  defp bound(context, names) do
    %{
      context
      | bounded: Enum.into(names, context.bounded),
        rebound: Enum.reduce(names, context.rebound, &MapSet.delete(&2, &1))
    }
  end

  defp rebind(context, names) do
    %{
      context
      | bounded: Enum.reduce(names, context.bounded, &MapSet.delete(&2, &1)),
        collections: Enum.reduce(names, context.collections, &MapSet.delete(&2, &1)),
        rebound: Enum.into(names, context.rebound)
    }
  end

  defp split_guard({:when, _, [head, guards]}), do: {head, guards}
  defp split_guard(head), do: {head, nil}

  defp clause_guards(patterns) when is_list(patterns) do
    for {:when, _, [_ | _] = args} <- patterns, do: List.last(args)
  end

  defp clause_guards({:when, _, [_ | _] = args}), do: List.last(args)
  defp clause_guards(_patterns), do: nil

  # The variables on the left of an `in` test. `x not in list` parses as
  # `not (x in list)`, which bounds nothing.
  defp tested_with_in(ast) do
    {_ast, names} =
      Macro.prewalk(ast, MapSet.new(), fn
        {negation, _, [_operand]}, acc when negation in [:not, :!] ->
          {[], acc}

        {:in, _, [{name, _, context}, _collection]} = node, acc when is_atom(name) and is_atom(context) ->
          {node, MapSet.put(acc, name)}

        node, acc ->
          {node, acc}
      end)

    names
  end

  # The context after a `for` clause: an `x <- collection` generator,
  # an `x = value` match or an `x in list` filter.
  defp after_clause(context, {:<-, _, [pattern, source]}) do
    vars = pattern_vars(pattern)

    if bounded_collection?(source, context),
      do: bound(context, vars),
      else: rebind(context, vars)
  end

  defp after_clause(context, {:<<>>, _, [{:<-, _, [pattern, _source]}]}),
    do: rebind(context, pattern_vars(pattern))

  defp after_clause(context, {:=, _, _} = match), do: after_match(context, match)
  defp after_clause(context, filter) when is_tuple(filter), do: bound(context, tested_with_in(filter))
  defp after_clause(context, _options), do: context

  # The context after a `with` clause: `pattern <- expr` or `pattern = expr`.
  defp after_with_clause(context, {:<-, _, [pattern, expr]}) do
    vars = pattern_vars(pattern)

    context =
      if bounded_value?(expr, context) or drawn_from_collection?(expr, context),
        do: bound(context, vars),
        else: rebind(context, vars)

    bound(context, tested_with_in(clause_guards(pattern)))
  end

  defp after_with_clause(context, {:=, _, _} = match), do: after_match(context, match)
  defp after_with_clause(context, _clause), do: context

  # The context after an `if` or `cond` condition.
  defp after_condition(context, {:__block__, _, statements}) when is_list(statements) do
    Enum.reduce(statements, context, &after_condition(&2, &1))
  end

  defp after_condition(context, {op, _, [lhs, rhs]}) when op in [:and, :&&] do
    context |> after_condition(lhs) |> after_condition(rhs)
  end

  defp after_condition(context, condition) do
    context |> after_match(condition) |> bound(tested_with_in(condition))
  end

  # The context after `pattern = value`.
  defp after_match(context, {:=, _, [{name, _, var_context}, value]})
       when is_atom(name) and is_atom(var_context) and name != :_ do
    cond do
      bounded_value?(value, context) ->
        bound(context, [name])

      bounded_collection?(value, context) ->
        context
        |> rebind([name])
        |> Map.update!(:collections, &MapSet.put(&1, name))

      drawn_from_collection?(value, context) ->
        bound(context, [name])

      true ->
        rebind(context, [name])
    end
  end

  defp after_match(context, {:=, _, [pattern, value]}) do
    vars = pattern_vars(pattern)

    if drawn_from_collection?(value, context) or bounded_value?(value, context),
      do: bound(context, vars),
      else: rebind(context, vars)
  end

  defp after_match(context, _statement), do: context

  # `Enum.at(@colors, n)`.
  defp drawn_from_collection?({{:., _, [{:__aliases__, _, [module]}, _]}, _, [source | _]}, context)
       when module in [:Enum, :List],
       do: bounded_collection?(source, context)

  defp drawn_from_collection?(_value, _context), do: false

  defp bounded_collection?({name, _, var_context}, context) when is_atom(name) and is_atom(var_context),
    do: MapSet.member?(context.collections, name)

  defp bounded_collection?({:|>, _, [piped, {callee, meta, args}]}, context) when is_list(args),
    do: bounded_collection?({callee, meta, [piped | args]}, context)

  defp bounded_collection?({{:., _, [{:__aliases__, _, [:String]}, :split]}, _, [subject | _]}, context),
    do: bounded_value?(subject, context)

  # `for var <- vars, name = Atom.to_string(var), do: name`.
  defp bounded_collection?({:for, _, [_ | _] = args}, context) do
    {options, clauses} = List.pop_at(args, -1)
    inner = Enum.reduce(clauses, context, &after_clause(&2, &1))

    is_list(options) and bounded_value?(AstKeyword.get(options, :do), inner)
  end

  defp bounded_collection?(source, _context), do: fixed_collection?(source)

  defp fixed_collection?(list) when is_list(list),
    do: list != [] and Enum.all?(list, &(is_atom(&1) or is_binary(&1) or is_number(&1)))

  defp fixed_collection?({:@, _, [{name, _, context}]}) when is_atom(name), do: is_atom(context)

  defp fixed_collection?({sigil, _, _}) when sigil in [:sigil_w, :sigil_W], do: true
  defp fixed_collection?({:.., _, [first, last]}), do: is_integer(first) and is_integer(last)
  defp fixed_collection?({:..//, _, [first, last, step]}), do: Enum.all?([first, last, step], &is_integer/1)
  defp fixed_collection?(_source), do: false

  defp pattern_vars(ast) do
    {_ast, names} =
      Macro.prewalk(ast, [], fn
        {:^, _, _}, acc ->
          {[], acc}

        {:when, _, [_ | _] = args}, acc ->
          {Enum.slice(args, 0..-2//1), acc}

        {:\\, _, [param, _default]}, acc ->
          {param, acc}

        {:"::", _, [left, _spec]}, acc ->
          {left, acc}

        {name, _, context} = node, acc
        when is_atom(name) and is_atom(context) and name != :_ ->
          {node, [name | acc]}

        node, acc ->
          {node, acc}
      end)

    names
  end
end
