defmodule CredenceRules.AtomSource do
  @moduledoc """
  Finds the places a file mints atoms at runtime, together with what the
  surrounding code says about where the value comes from, for
  `string_to_atom_unsafe` and `atom_interpolation`.

  `sites/2` walks the AST and returns each node the caller's matcher
  accepts with a context:

  - `:function` — the kind of the enclosing definition (`:def`, `:defp`,
    `:defmacro`, `:defmacrop`), or `nil` outside one.
  - `:compile_time?` — the node sits in a module body outside any
    definition, or inside `unquote/1`: it runs when the module compiles.
  - `:params` — the variables bound in the head of that definition.
  - `:bounded` — the variables in scope whose value is drawn from a
    fixed set (see below).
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
    earlier in the same block (`color = Enum.at(@colors, n)`).
  """

  alias CredenceRules.AstKeyword

  @typedoc "What the code around a site says about the value."
  @type context :: %{
          function: :def | :defp | :defmacro | :defmacrop | nil,
          params: MapSet.t(atom()),
          bounded: MapSet.t(atom()),
          assigned_to: atom() | nil,
          compile_time?: boolean()
        }

  @definitions [:def, :defp, :defmacro, :defmacrop]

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
      params: MapSet.new(),
      bounded: MapSet.new(),
      assigned_to: nil,
      compile_time?: false
    }

    ast |> visit(context, [], match?) |> Enum.reverse()
  end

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

  defp descend({kind, _, [head, blocks]}, context, acc, match?)
       when kind in @definitions and is_list(blocks) do
    {head, guards} = split_guard(head)

    context = %{
      context
      | function: kind,
        params: head |> variables() |> MapSet.new(),
        bounded: tested_with_in(guards),
        compile_time?: false
    }

    visit(blocks, context, acc, match?)
  end

  defp descend({:->, _, [patterns, body]}, context, acc, match?) do
    acc = visit(patterns, context, acc, match?)
    visit(body, bound(context, tested_with_in(patterns)), acc, match?)
  end

  defp descend({:if, _, [condition, blocks]}, context, acc, match?) when is_list(blocks) do
    acc = visit(condition, context, acc, match?)
    then_block = AstKeyword.get(blocks, :do)
    acc = visit(then_block, bound(context, tested_with_in(condition)), acc, match?)
    visit(AstKeyword.get(blocks, :else), context, acc, match?)
  end

  defp descend({:for, _, args}, context, acc, match?) when is_list(args) do
    {acc, _context} =
      Enum.reduce(args, {acc, context}, fn arg, {acc, context} ->
        {visit(arg, context, acc, match?), bound(context, comprehension_names(arg))}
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

    if fixed_collection?(source),
      do: Enum.reduce(rest, acc, &visit_iterator(&1, context, &2, match?)),
      else: visit(rest, context, acc, match?)
  end

  defp descend({:__block__, _, statements}, context, acc, match?) when is_list(statements) do
    {acc, _context} =
      Enum.reduce(statements, {acc, context}, fn statement, {acc, context} ->
        {visit(statement, context, acc, match?), bound(context, drawn_names(statement))}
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

  defp descend({:defmodule, _, [_alias, blocks]}, context, acc, match?) when is_list(blocks),
    do: visit(blocks, %{context | function: nil, compile_time?: true}, acc, match?)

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
      {:->, _, [patterns, _body]} = clause, acc ->
        visit(clause, bound(context, variables(patterns)), acc, match?)

      clause, acc ->
        visit(clause, context, acc, match?)
    end)
  end

  defp visit_iterator(arg, context, acc, match?), do: visit(arg, context, acc, match?)

  defp bound(context, names), do: %{context | bounded: Enum.into(names, context.bounded)}

  defp split_guard({:when, _, [head, guards]}), do: {head, guards}
  defp split_guard(head), do: {head, nil}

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

  # `x <- fixed collection` generators and `x in list` filters.
  defp comprehension_names({:<-, _, [pattern, source]}),
    do: if(fixed_collection?(source), do: variables(pattern), else: [])

  defp comprehension_names(filter) when is_tuple(filter), do: tested_with_in(filter)
  defp comprehension_names(_options), do: []

  # `var = Enum.at(@colors, n)`.
  defp drawn_names({:=, _, [pattern, {{:., _, [{:__aliases__, _, [module]}, _]}, _, [source | _]}]})
       when module in [:Enum, :List],
       do: if(fixed_collection?(source), do: variables(pattern), else: [])

  defp drawn_names(_statement), do: []

  defp fixed_collection?(list) when is_list(list),
    do: list != [] and Enum.all?(list, &(is_atom(&1) or is_binary(&1) or is_number(&1)))

  defp fixed_collection?({:@, _, [{name, _, context}]}) when is_atom(name), do: is_atom(context)

  defp fixed_collection?({sigil, _, _}) when sigil in [:sigil_w, :sigil_W], do: true
  defp fixed_collection?({:.., _, [first, last]}), do: is_integer(first) and is_integer(last)
  defp fixed_collection?({:..//, _, [first, last, step]}), do: Enum.all?([first, last, step], &is_integer/1)
  defp fixed_collection?(_source), do: false

  defp variables(ast) do
    {_ast, names} =
      Macro.prewalk(ast, [], fn
        {name, _, context} = node, acc when is_atom(name) and is_atom(context) -> {node, [name | acc]}
        node, acc -> {node, acc}
      end)

    names
  end
end
