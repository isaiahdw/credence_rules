defmodule CredenceRules.Pattern.QueryInEnumMap do
  @moduledoc """
  Performance / boundary rule: a `Repo.<fun>` call inside an
  `Enum.map`/`Enum.each`/`Enum.flat_map`/etc. lambda is the
  canonical N+1 query pattern.

  Issuing one query per list element scales linearly with N: 100
  users → 100 round trips → 100× the latency, ~10× the DB load,
  potential connection-pool exhaustion under concurrency.

  The Ecto idioms that avoid this:

  - **`Repo.preload/3`** — preload an association in one query
    instead of one-per-parent.
  - **`Repo.all(query)` with `where: x.id in ^ids`** — batch the
    lookups into a single IN query.
  - **`Repo.insert_all/3` / `Repo.update_all/3`** — bulk writes in
    one round trip.

  ## Bad

      Enum.map(user_ids, fn id -> Repo.get(User, id) end)
      # → N queries

      Enum.each(orders, fn o ->
        Repo.update(o |> Order.changeset(%{status: :paid}))
      end)
      # → N writes

  ## Good

      Repo.all(from u in User, where: u.id in ^user_ids)
      # → 1 query

      Repo.update_all(from o in Order, where: o.id in ^ids,
                      update: [set: [status: :paid]])
      # → 1 write

  ## Detection

  Flags `Enum.{map, each, flat_map, filter, reject, find, count,
  reduce, partition, group_by}` calls whose lambda body contains any
  `Repo.<fun>(_)` call (or `MyApp.Repo.<fun>` — any module ending
  in `.Repo`).

  Captured-form lambdas (`Enum.map(ids, &Repo.get(User, &1))`) are
  also flagged.

  A `for` comprehension whose `do` body contains a `Repo` call is the
  same pattern and is flagged:

      for feed <- feeds do
        feed |> Feed.changeset(%{active: false}) |> Repo.update()
      end

  A `Repo` call that produces the collection
  (`for u <- Repo.all(User), …`, `Enum.map(Repo.all(User), & &1.name)`)
  runs once and is not flagged.

  ## Not flagged

  - **Test files.** A test that inserts or reloads a handful of rows
    in a loop has no N to scale with.
  - **Ecto migrations** — a file under `priv/…/migrations` or a module
    that uses `Ecto.Migration`. A data backfill runs once, against the
    schema as it is at that migration.
  - **A literal list** — `Enum.each([:a, :b], …)`, `for t <- ~w(a b)a`,
    or a call to a local function in the same module whose every clause
    returns a literal list. The number of round trips is fixed in the
    source.
  - **One transaction per element** — `Repo` calls inside
    `Repo.transaction(fn -> … end)` / `Repo.transact/1`, and the
    transaction call itself. The loop commits each element on its own,
    so one failure or one lock does not hold the others; a single
    batched statement is a different unit of work.
  - **One bulk write per batch** — the collection comes from
    `Enum.chunk_every`, `Enum.chunk_by`, `Enum.group_by` or the `Stream`
    chunk functions and the only `Repo` calls are `insert_all`,
    `update_all` or `delete_all`. That loop is the batched form.
  - **A list of queries** — the element is itself the query handed to
    `Repo.all`, `Repo.one` or `Repo.exists?`
    (`Enum.flat_map(queries, &Repo.all/1)`,
    `fn query -> Repo.one(query) end`). The collection is built by
    code, one entry per query to run. A query derived from the element
    (`user |> posts_query() |> Repo.all()`) is flagged.

  This rule is a tripwire on Ecto-less projects. Worth keeping for
  cross-project portability: if the codebase ever adopts Ecto, the
  rule will catch the first N+1 introduced.
  """

  use CredenceRules.Rule

  @do_not "Do not move the `Repo` call into a helper the lambda calls, or switch the loop to `Stream.map/2`: it is still one query per element."

  alias CredenceRules.{AstKeyword, TestPath}

  @flagged_enum_funs ~w(map each flat_map filter reject find count reduce
                        partition group_by any? all? count_by min_by max_by)a

  @transaction_funs ~w(transaction transact)a
  @bulk_writes ~w(insert_all update_all delete_all)a
  @query_reads ~w(all one one! exists?)a
  @batching_funs ~w(chunk_every chunk_by chunk_while group_by)a

  @impl true
  def priority, do: 480

  @impl true
  def check(ast, opts) do
    if TestPath.test_file?(opts) or migration?(ast, opts) do
      []
    else
      fixed_list_funs = literal_list_funs(ast)

      # When one line holds several flagged calls, the last of them is
      # the one reported.
      ast
      |> loops()
      |> Enum.filter(&per_element_query?(&1, fixed_list_funs))
      |> Enum.map(&build_issue/1)
      |> Enum.reverse()
      |> Enum.uniq_by(& &1.meta.line)
      |> Enum.sort_by(& &1.meta.line)
    end
  end

  defp migration?(ast, opts) do
    in_migrations_dir?(Keyword.get(opts, :source_path)) or uses_ecto_migration?(ast)
  end

  defp in_migrations_dir?(path) when is_binary(path) do
    parts = Path.split(path)
    "priv" in parts and "migrations" in parts
  end

  defp in_migrations_dir?(_path), do: false

  defp uses_ecto_migration?(ast) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        {:use, _, [{:__aliases__, _, [:Ecto, :Migration]} | _]} = node, _ -> {node, true}
        node, acc -> {node, acc}
      end)

    found?
  end

  # Every loop in the file as `%{site, meta, sources, bodies}`:
  # `sources` are the expressions that produce the collection (nil when
  # it is not written at the call), `bodies` the code run per element.
  #
  # A piped `Enum` call is rewritten to a block of its parts once
  # recorded, so the walk goes on into them without meeting the call a
  # second time.
  defp loops(ast) do
    {_ast, loops} =
      Macro.prewalk(ast, [], fn
        {:|>, _, [source, {{:., _, [{:__aliases__, _, [:Enum]}, fun]}, meta, args}]} = node, acc
        when is_atom(fun) and is_list(args) ->
          if fun in @flagged_enum_funs,
            do: {{:__block__, [], [source | args]}, [enum_loop(fun, meta, source, args) | acc]},
            else: {node, acc}

        {{:., _, [{:__aliases__, _, [:Enum]}, fun]}, meta, [source | [_ | _] = bodies]} = node, acc
        when is_atom(fun) ->
          if fun in @flagged_enum_funs,
            do: {node, [enum_loop(fun, meta, source, bodies) | acc]},
            else: {node, acc}

        {:for, meta, [_ | _] = args} = node, acc ->
          with blocks when is_list(blocks) <- List.last(args),
               body when not is_nil(body) <- AstKeyword.get(blocks, :do) do
            {node, [for_loop(meta, Enum.drop(args, -1), body) | acc]}
          else
            _ -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(loops)
  end

  defp enum_loop(fun, meta, source, bodies) do
    %{site: "`Enum.#{fun}` lambda", meta: meta, sources: [source], bodies: Enum.map(bodies, &body/1)}
  end

  defp for_loop(meta, qualifiers, body) do
    generators = for {:<-, _, [pattern, source]} <- qualifiers, do: {pattern, source}

    element =
      case generators do
        [{{name, _, context}, _source}] when is_atom(name) and is_atom(context) -> name
        _ -> nil
      end

    %{
      site: "`for` comprehension body",
      meta: meta,
      sources: Enum.map(generators, &elem(&1, 1)),
      bodies: [%{code: body, element: element}]
    }
  end

  # The code a function argument runs per element, with the name its
  # element goes by: the single parameter of a `fn`, or `:capture` for
  # `&1` and for a `&Mod.fun/1` capture.
  defp body({:fn, _, [{:->, _, [[{name, _, context} | _], code]}]})
       when is_atom(name) and is_atom(context),
       do: %{code: code, element: name}

  defp body({:&, _, [code]}), do: %{code: code, element: :capture}
  defp body(code), do: %{code: code, element: nil}

  defp per_element_query?(%{sources: sources, bodies: bodies}, fixed_list_funs) do
    calls = Enum.flat_map(bodies, &repo_calls/1)

    calls != [] and
      not Enum.all?(sources, &fixed_list?(&1, fixed_list_funs)) and
      not (Enum.any?(sources, &batches?/1) and Enum.all?(calls, &(&1.fun in @bulk_writes))) and
      not Enum.all?(calls, &(&1.fun in @query_reads and &1.element_query?))
  end

  defp fixed_list?(source, fixed_list_funs) do
    literal_list?(source) or local_literal_list_call?(source, fixed_list_funs)
  end

  defp literal_list?(source) when is_list(source), do: true
  defp literal_list?({sigil, _, [_, _]}) when sigil in [:sigil_w, :sigil_W], do: true
  defp literal_list?(_source), do: false

  defp local_literal_list_call?({:|>, _, [_lhs, {name, _, args}]}, fixed_list_funs)
       when is_atom(name) and is_list(args) do
    MapSet.member?(fixed_list_funs, {name, length(args) + 1})
  end

  defp local_literal_list_call?({name, _, args}, fixed_list_funs)
       when is_atom(name) and is_list(args) do
    MapSet.member?(fixed_list_funs, {name, length(args)})
  end

  defp local_literal_list_call?(_source, _fixed_list_funs), do: false

  # `{name, arity}` of every local `def`/`defp` whose every clause
  # returns a literal list.
  defp literal_list_funs(ast) do
    {_ast, clauses} =
      Macro.prewalk(ast, %{}, fn
        {def_kind, _, [head, [{:do, body}]]} = node, acc when def_kind in [:def, :defp] ->
          case def_name_arity(head) do
            {:ok, key} -> {node, Map.update(acc, key, [body], &[body | &1])}
            :error -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    for {key, bodies} <- clauses,
        Enum.all?(bodies, &returns_literal_list?/1),
        into: MapSet.new(),
        do: key
  end

  defp def_name_arity({:when, _, [head, _guard]}), do: def_name_arity(head)
  defp def_name_arity({name, _, nil}) when is_atom(name), do: {:ok, {name, 0}}
  defp def_name_arity({name, _, args}) when is_atom(name) and is_list(args), do: {:ok, {name, length(args)}}
  defp def_name_arity(_), do: :error

  defp returns_literal_list?({:__block__, _, [_ | _] = exprs}),
    do: exprs |> List.last() |> returns_literal_list?()

  defp returns_literal_list?({:if, _, [_cond, blocks]}) when is_list(blocks) do
    case {AstKeyword.get(blocks, :do), AstKeyword.get(blocks, :else)} do
      {do_branch, else_branch} when not is_nil(do_branch) and not is_nil(else_branch) ->
        returns_literal_list?(do_branch) and returns_literal_list?(else_branch)

      _ ->
        false
    end
  end

  defp returns_literal_list?(expr), do: literal_list?(expr)

  # `Enum.chunk_every(...)`, `Enum.group_by(...)`, or a pipe that ends
  # in one.
  defp batches?({:|>, _, [_lhs, rhs]}), do: batches?(rhs)

  defp batches?({{:., _, [{:__aliases__, _, [module]}, fun]}, _, _})
       when module in [:Enum, :Stream],
       do: fun in @batching_funs

  defp batches?(_source), do: false

  # The `Repo` calls a loop body makes per element, as
  # `%{fun, element_query?}`. `Repo.transaction/1` and `Repo.transact/1`
  # and everything inside them are left out.
  defp repo_calls(%{code: code, element: element}) do
    {_ast, calls} =
      Macro.prewalk(code, [], fn
        {:|>, _, [lhs, {{:., _, [{:__aliases__, _, parts}, fun]}, _, args}]} = node, acc
        when is_list(parts) and is_atom(fun) and is_list(args) ->
          cond do
            List.last(parts) != :Repo -> {node, acc}
            fun in @transaction_funs -> {lhs, acc}
            true -> {{:__block__, [], [lhs | args]}, [repo_call(fun, lhs, element) | acc]}
          end

        {{:., _, [{:__aliases__, _, parts}, fun]}, _, args} = node, acc
        when is_list(parts) and is_atom(fun) and is_list(args) ->
          cond do
            List.last(parts) != :Repo -> {node, acc}
            fun in @transaction_funs -> {[], acc}
            true -> {{:__block__, [], args}, [repo_call(fun, queryable(args, element), element) | acc]}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(calls)
  end

  # `&Repo.all/1` has no written argument: the element is the queryable.
  defp queryable([], :capture), do: {:&, [], [1]}
  defp queryable(args, _element), do: List.first(args)

  defp repo_call(fun, queryable, element),
    do: %{fun: fun, element_query?: element?(queryable, element)}

  defp element?({:&, _, [1]}, :capture), do: true

  defp element?({name, _, context}, element) when is_atom(name) and is_atom(context),
    do: element != nil and name == element

  defp element?(_expr, _element), do: false

  defp build_issue(%{site: site, meta: meta}) do
    %Issue{
      rule: :query_in_enum_map,
      message:
        "#{site} calls `Repo.<fun>` — N+1 query pattern. One " <>
          "DB round trip per element. Batch via `Repo.all(from x in Q, " <>
          "where: x.id in ^ids)` for reads, `Repo.preload/3` for " <>
          "associations, or `Repo.{insert,update,delete}_all/3` for writes.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
