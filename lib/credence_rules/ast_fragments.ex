defmodule CredenceRules.AstFragments do
  @moduledoc """
  Breaks an AST into the fragments the duplication rules compare, and
  clusters fragments that share a canonical hash.

  ## Fragment kinds

  - `:subtree` — one AST node with everything below it.
  - `:clauses` — every clause of one function (consecutive
    `def`/`defp`/`defmacro`/`defmacrop` forms with the same name and
    arity), taken as one unit. Clauses that are each too small to
    report add up to a reportable function.
  - `:window` — a run of adjacent sibling forms inside a block
    (statements of a function body, definitions of a module body). A
    multi-clause function counts as one sibling, so a window never
    starts or ends between two clauses of the same function.
    A window starts and ends with code: a run whose first or last form
    is a `use` / `alias` / `import` / `require` line or a module
    attribute other than a typespec is not a window.

  `:clauses` and `:window` fragments carry a synthetic
  `{:__block__, [], forms}` node. Its canonical form equals that of a
  real block holding the same forms, so a run inside a longer block in
  one place matches a whole block in another.

  A sequence covering every form of its block is not emitted: the
  block node itself is already the `:subtree` fragment for it.

  ## Sizes and ranges

  `size` is the node count `Macro.prewalk/3` would visit — the same
  number `CredenceRules.AstNormalize.count_nodes/1` returns. `range` is
  `{first_line, last_line}` over the `:line` metadata in the fragment,
  or `nil` when the fragment carries none.
  """

  alias CredenceRules.{AstKeyword, AstNormalize}

  @type range :: {pos_integer(), pos_integer()} | nil
  @type kind :: :subtree | :clauses | :window
  @type fragment :: %{node: Macro.t(), range: range(), size: pos_integer(), kind: kind()}
  @type function_unit :: %{
          node: Macro.t(),
          name: atom(),
          arity: non_neg_integer(),
          range: range(),
          size: pos_integer()
        }
  @type cluster :: %{hash: non_neg_integer(), size: pos_integer(), occurrences: [map()]}

  @def_forms [:def, :defp, :defmacro, :defmacrop]
  @default_max_window 4

  # Blocks with more forms than this get no windows. Generated modules
  # with thousands of clauses would otherwise dominate the run.
  @max_block_forms 200

  @doc """
  Every fragment of `ast` with at least `:min_nodes` nodes.

  ## Options

  - `:min_nodes` — smallest fragment to return. Defaults to `1`.
  - `:max_window` — longest run of adjacent siblings to return as a
    `:window`. `1` turns windows off. Defaults to `4`.
  """
  @spec collect(Macro.t(), keyword()) :: [fragment()]
  def collect(ast, opts \\ []) do
    {_size, _range, fragments} = walk(ast, context(opts), [])
    fragments
  end

  @doc """
  The multi-clause functions among sibling `forms`, one `:clauses`
  fragment each. Takes the `:min_nodes` option of `collect/2`.
  """
  @spec clause_groups([Macro.t()], keyword()) :: [fragment()]
  def clause_groups(forms, opts \\ []) do
    forms
    |> units()
    |> emit_clause_groups(context(opts), [])
    |> Enum.reverse()
  end

  @doc """
  The functions defined directly in the `defmodule` bodies of `ast`.
  All clauses of one name and arity form one unit; a single-clause
  function's `node` is its definition, a multi-clause function's is a
  synthetic block of its clauses.
  """
  @spec functions(Macro.t()) :: [function_unit()]
  def functions(ast) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _meta, [_alias, kw]} = node, acc when is_list(kw) ->
          functions = kw |> AstKeyword.get(:do) |> module_functions()
          {node, Enum.reverse(functions, acc)}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(found)
  end

  @doc """
  Groups fragments by canonical hash and returns the groups with two
  or more members. Fragments keep their order inside a cluster, and
  any extra keys the caller attached (a path, a function index).
  """
  @spec cluster([map()]) :: [cluster()]
  def cluster(fragments) do
    fragments
    |> Enum.group_by(&AstNormalize.hash(&1.node))
    |> Enum.flat_map(fn
      {hash, [_, _ | _] = occurrences} ->
        size = occurrences |> Enum.map(& &1.size) |> Enum.max()
        [%{hash: hash, size: size, occurrences: occurrences}]

      _single ->
        []
    end)
  end

  @doc """
  Drops clusters already covered by a larger one, largest first.

  A cluster is covered when each of its occurrences either lies inside
  an occurrence of a kept cluster, or is a `:window` overlapping a kept
  `:window`. The overlap case collapses the staggered windows a
  duplicated run longer than `:max_window` produces into one cluster.

  Occurrences compare within one scope: the `:path` key when present.
  """
  @spec drop_subsumed([cluster()]) :: [cluster()]
  def drop_subsumed(clusters) do
    {kept, _taken} =
      clusters
      |> Enum.sort_by(&{-&1.size, &1.hash})
      |> Enum.reduce({[], %{}}, fn cluster, {kept, taken} ->
        if Enum.all?(cluster.occurrences, &covered?(&1, taken)) do
          {kept, taken}
        else
          {[cluster | kept], take(cluster.occurrences, taken)}
        end
      end)

    Enum.reverse(kept)
  end

  @default_min_lines 3
  @default_large_nodes 30

  @doc """
  True if a cluster is more than a call written twice: one of its
  copies spans at least `:min_lines` lines (default 3), or the cluster
  has at least `:large_nodes` nodes (default 30).
  """
  @spec reportable_size?(cluster(), keyword()) :: boolean()
  def reportable_size?(%{size: size, occurrences: occurrences}, opts \\ []) do
    min_lines = Keyword.get(opts, :min_lines, @default_min_lines)

    size >= Keyword.get(opts, :large_nodes, @default_large_nodes) or
      Enum.any?(occurrences, fn
        %{range: {lo, hi}} -> hi - lo + 1 >= min_lines
        %{range: nil} -> false
      end)
  end

  defp take(occurrences, taken) do
    Enum.reduce(occurrences, taken, fn occurrence, acc ->
      Map.update(acc, scope(occurrence), [occurrence], &[occurrence | &1])
    end)
  end

  defp covered?(occurrence, taken) do
    taken
    |> Map.get(scope(occurrence), [])
    |> Enum.any?(fn kept ->
      contains?(kept.range, occurrence.range) or
        (kept.kind == :window and occurrence.kind == :window and
           overlaps?(kept.range, occurrence.range))
    end)
  end

  defp scope(occurrence), do: Map.get(occurrence, :path)

  defp contains?({a_lo, a_hi}, {b_lo, b_hi}), do: a_lo <= b_lo and b_hi <= a_hi
  defp contains?(_, _), do: false

  defp overlaps?({a_lo, a_hi}, {b_lo, b_hi}), do: a_lo <= b_hi and b_lo <= a_hi
  defp overlaps?(_, _), do: false

  defp context(opts) do
    %{
      min_nodes: Keyword.get(opts, :min_nodes, 1),
      max_window: Keyword.get(opts, :max_window, @default_max_window)
    }
  end

  # Each `walk/3` clause returns `{size, range, fragments}`. Sizes
  # follow `Macro.prewalk/3`'s visit count: a 3-tuple counts itself and
  # its args but not the args list; a 2-tuple or a bare list counts
  # itself plus its elements.

  defp walk({:__block__, meta, [_, _ | _] = forms} = node, ctx, acc) do
    {measured, acc} =
      Enum.map_reduce(forms, acc, fn form, acc ->
        {size, range, acc} = walk(form, ctx, acc)
        {%{nodes: [form], size: size, range: range}, acc}
      end)

    size = 1 + sum_sizes(measured)
    range = merge_range(merge_ranges(measured), own_range(meta))
    {size, range, acc} = subtree(node, size, range, ctx, acc)
    {size, range, sequences(group_clauses(measured), ctx, acc)}
  end

  defp walk({form, meta, args} = node, ctx, acc) when is_atom(form) and is_list(args) do
    {args_size, args_range, acc} = walk_args(args, ctx, acc)
    subtree(node, 1 + args_size, merge_range(args_range, own_range(meta)), ctx, acc)
  end

  defp walk({form, meta, context} = node, ctx, acc) when is_atom(form) and is_atom(context) do
    subtree(node, 1, own_range(meta), ctx, acc)
  end

  # Remote or anonymous call: the callee is an AST node of its own.
  defp walk({form, meta, args} = node, ctx, acc) when is_list(meta) and is_list(args) do
    {form_size, form_range, acc} = walk(form, ctx, acc)
    {args_size, args_range, acc} = walk_args(args, ctx, acc)
    range = args_range |> merge_range(form_range) |> merge_range(own_range(meta))
    subtree(node, 1 + form_size + args_size, range, ctx, acc)
  end

  defp walk({left, right}, ctx, acc) do
    {left_size, left_range, acc} = walk(left, ctx, acc)
    {right_size, right_range, acc} = walk(right, ctx, acc)
    {1 + left_size + right_size, merge_range(left_range, right_range), acc}
  end

  defp walk(list, ctx, acc) when is_list(list) do
    {size, range, acc} = walk_args(list, ctx, acc)
    {1 + size, range, acc}
  end

  defp walk(_leaf, _ctx, acc), do: {1, nil, acc}

  defp walk_args(args, ctx, acc) do
    Enum.reduce(args, {0, nil, acc}, fn arg, {size, range, acc} ->
      {arg_size, arg_range, acc} = walk(arg, ctx, acc)
      {size + arg_size, merge_range(range, arg_range), acc}
    end)
  end

  defp subtree(node, size, range, ctx, acc) do
    {size, range, emit(acc, ctx, %{node: node, range: range, size: size, kind: :subtree})}
  end

  defp emit(acc, %{min_nodes: min_nodes}, %{size: size} = fragment)
       when is_integer(min_nodes) and size >= min_nodes,
       do: [fragment | acc]

  defp emit(acc, _ctx, _fragment), do: acc

  # `units` are the siblings of one block with each multi-clause
  # function merged into a single unit.
  defp sequences(units, ctx, acc) do
    total = length(units)
    acc = if total > 1, do: emit_clause_groups(units, ctx, acc), else: acc

    if total > @max_block_forms do
      acc
    else
      for length <- 2..min(ctx.max_window, total - 1)//1,
          run <- Enum.chunk_every(units, length, 1, :discard),
          reduce: acc do
        acc -> if window?(run, ctx), do: emit(acc, ctx, sequence_fragment(run, :window)), else: acc
      end
    end
  end

  # A window counts as a duplicate candidate on the strength of its
  # code: module attributes other than typespecs, and `use` / `alias` /
  # `import` / `require` lines, do not count toward `:min_nodes`. A run
  # that starts or ends with one is not a window: the same code without
  # that line is already a shorter window or a single form, and the
  # line would add its nodes and its line span to the cluster.
  @type_attributes [:spec, :type, :typep, :opaque, :callback, :macrocallback]

  defp window?([first | _] = run, ctx) do
    not declaration?(first) and not declaration?(List.last(run)) and substantial?(run, ctx)
  end

  defp substantial?(_run, %{min_nodes: :none}), do: true

  defp substantial?(run, %{min_nodes: min_nodes}) do
    run |> Enum.reject(&declaration?/1) |> sum_sizes() >= min_nodes
  end

  defp declaration?(%{nodes: [{:@, _, [{name, _, _}]}]}), do: name not in @type_attributes
  defp declaration?(%{nodes: [{kind, _, _}]}) when kind in [:use, :alias, :import, :require], do: true
  defp declaration?(_unit), do: false

  defp emit_clause_groups(units, ctx, acc) do
    units
    |> Enum.filter(&match?(%{nodes: [_, _ | _]}, &1))
    |> Enum.reduce(acc, &emit(&2, ctx, sequence_fragment([&1], :clauses)))
  end

  defp sequence_fragment(units, kind) do
    %{
      node: {:__block__, [], Enum.flat_map(units, & &1.nodes)},
      range: merge_ranges(units),
      size: 1 + sum_sizes(units),
      kind: kind
    }
  end

  defp units(forms) do
    forms
    |> Enum.map(fn form ->
      {size, range, _fragments} = walk(form, %{min_nodes: :none, max_window: 1}, [])
      %{nodes: [form], size: size, range: range}
    end)
    |> group_clauses()
  end

  defp group_clauses(measured) do
    measured
    |> Enum.with_index()
    |> Enum.chunk_by(fn {%{nodes: [form]}, index} -> def_identity(form) || index end)
    |> Enum.map(fn chunk ->
      members = Enum.map(chunk, &elem(&1, 0))

      %{
        nodes: Enum.flat_map(members, & &1.nodes),
        size: sum_sizes(members),
        range: merge_ranges(members)
      }
    end)
  end

  defp module_functions(nil), do: []
  defp module_functions({:__block__, _meta, forms}) when is_list(forms), do: unit_functions(forms)
  defp module_functions(form), do: unit_functions([form])

  defp unit_functions(forms) do
    forms
    |> units()
    |> Enum.flat_map(fn %{nodes: [first | rest] = clauses} = unit ->
      case def_identity(first) do
        {_kind, name, arity} ->
          node = if rest == [], do: first, else: {:__block__, [], clauses}
          size = if rest == [], do: unit.size, else: 1 + unit.size
          [%{node: node, name: name, arity: arity, range: unit.range, size: size}]

        nil ->
          []
      end
    end)
  end

  defp def_identity({kind, _meta, [head | _body]}) when kind in @def_forms do
    case head_call(head) do
      {name, _, args} when is_atom(name) and is_list(args) -> {kind, name, length(args)}
      {name, _, context} when is_atom(name) and is_atom(context) -> {kind, name, 0}
      _ -> nil
    end
  end

  defp def_identity(_form), do: nil

  defp head_call({:when, _meta, [call | _guards]}), do: call
  defp head_call(call), do: call

  defp sum_sizes(measured), do: Enum.sum_by(measured, & &1.size)

  defp merge_ranges(measured) do
    Enum.reduce(measured, nil, &merge_range(&2, &1.range))
  end

  defp own_range(meta) do
    case Keyword.get(meta, :line) do
      nil -> nil
      line -> {line, line}
    end
  end

  defp merge_range(nil, other), do: other
  defp merge_range(range, nil), do: range
  defp merge_range({a_lo, a_hi}, {b_lo, b_hi}), do: {min(a_lo, b_lo), max(a_hi, b_hi)}
end
