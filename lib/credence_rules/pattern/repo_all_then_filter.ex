defmodule CredenceRules.Pattern.RepoAllThenFilter do
  @moduledoc """
  Performance / boundary rule: `Repo.all(query) |> Enum.filter(...)`
  loads every row from the database into the BEAM heap and then
  filters in-process. The predicate belongs in the query: in `where`
  when it tests a column, in `having` when it tests an aggregate of a
  grouped query.

  Ecto's query builder is the predicate-pushdown boundary. Filtering
  in `Enum.filter` after `Repo.all` means:

  - **Wire transfer is unbounded** — even rows you'll immediately
    discard travel from PostgreSQL/MySQL to BEAM.
  - **No index usage** — Postgres can't use a btree on the
    predicate the filter encodes because it never sees that
    predicate.
  - **Memory grows with table size** — the in-memory list is
    proportional to the *unfiltered* row count.

  The Ecto API is built around this: `from p in Post, where: ...`
  composes with `Repo.all/1` so the WHERE goes to the DB, and
  `group_by: ..., having: sum(...) >= ^minimum` does the same for a
  filter on an aggregate.

  ## Bad

      users = Repo.all(User)
      active_users = Enum.filter(users, & &1.active)

      # Pipe form is the same:
      User |> Repo.all() |> Enum.filter(&Map.get(&1, :active))

  ## Good

      import Ecto.Query

      active_users =
        from(u in User, where: u.active == true)
        |> Repo.all()

  ## Detection

  Flags `Repo.all(_)` feeding one of `Enum.filter`, `Enum.reject`,
  `Enum.find`, `Enum.any?`, `Enum.all?`, `Enum.count` or
  `Enum.partition`, in any of these shapes:

      Repo.all(query) |> Enum.filter(pred)
      query |> Repo.all() |> Enum.filter(pred)
      Enum.filter(Repo.all(query), pred)

  `Repo` is any alias whose last segment is `Repo`.

  The message names `having` when the expression passed to `Repo.all/1`
  shows grouping or an aggregate — a `group_by`, or `sum/1`, `avg/1`,
  `min/1`, `max/1`, `count/0,1` — and names both `where` and `having`
  otherwise, since a query built by helper functions may group out of
  sight.

  Not flagged:

  - A predicate that calls application code — a named function
    (`&valid?/1`, `&Policy.allowed?/1`) or a lambda that calls a local
    function or a project module
    (`fn podcast -> Policy.index(user, podcast) end`). That logic
    lives in Elixir and has no `where:` to move into. A predicate
    built from field access, operators and standard-library calls is
    the pushdown candidate.
  - Test files. A test that reads back the rows it inserted and picks
    some of them has no table scan to avoid.
  - The multi-statement form `xs = Repo.all(Q); Enum.filter(xs, ...)`,
    which needs dataflow analysis.
  """

  use CredenceRules.Rule

  @do_not "Do not bind the `Repo.all/1` result to a variable first: every row is still loaded before the filter runs."

  alias CredenceRules.{TestModule, TestPath}

  @flagged_enum_funs MapSet.new(~w(filter reject find any? all? count partition)a)

  @aggregates ~w(sum avg min max count)a

  @impl true
  def priority, do: 460

  @impl true
  def check(ast, opts), do: TestPath.unless_test(opts, fn -> scan(ast) end)

  defp scan(ast) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {:|>, meta, [lhs, rhs]} = node, acc ->
          if repo_all_result?(lhs) and pushdownable_enum?(rhs, 0),
            do: {node, [build_issue(meta, lhs) | acc]},
            else: {node, acc}

        {{:., meta, [{:__aliases__, _, [:Enum]}, _fun]}, _, [first | _]} = node, acc ->
          if repo_all_result?(first) and pushdownable_enum?(node, 1),
            do: {node, [build_issue(meta, first) | acc]},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  # `Repo.all(q)`, or a pipe whose last stage is `Repo.all()`.
  defp repo_all_result?({:|>, _, [_lhs, rhs]}), do: repo_all?(rhs)
  defp repo_all_result?(expr), do: repo_all?(expr)

  defp repo_all?({{:., _, [{:__aliases__, _, segments}, :all]}, _, _}) when is_list(segments),
    do: List.last(segments) == :Repo

  defp repo_all?(_), do: false

  # `skip` is the number of leading arguments before the predicate:
  # 0 for a piped call, 1 for a direct call.
  defp pushdownable_enum?({{:., _, [{:__aliases__, _, [:Enum]}, fun]}, _, args}, skip)
       when is_atom(fun) and is_list(args) do
    MapSet.member?(@flagged_enum_funs, fun) and
      args |> Enum.drop(skip) |> Enum.all?(&query_predicate?/1)
  end

  defp pushdownable_enum?(_, _), do: false

  # A named function capture is application code.
  defp query_predicate?({:&, _, [{:/, _, [_function, _arity]}]}), do: false
  defp query_predicate?(predicate), do: not TestModule.calls_application?(predicate)

  # The query expression shows a `group_by` (keyword or call) or an
  # Ecto aggregate. `min`/`max` with two arguments are `Kernel`.
  defp aggregated?(query) do
    {_ast, found?} =
      Macro.prewalk(query, false, fn
        _node, true -> {[], true}
        {:group_by, _value} = node, false -> {node, true}
        {:group_by, _, args} = node, false when is_list(args) -> {node, true}
        {{:., _, [_module, :group_by]}, _, _} = node, false -> {node, true}
        {name, _, [_]} = node, false when name in @aggregates -> {node, true}
        {:count, _, []} = node, false -> {node, true}
        node, false -> {node, false}
      end)

    found?
  end

  defp build_issue(meta, query) do
    fix =
      if aggregated?(query) do
        "The query groups or aggregates: filter on the aggregate with " <>
          "`having: sum(r.x) >= ^min`, and on a column with `where: ...`, " <>
          "so the DB does the work."
      else
        "Push the predicate into the query — `from r in Q, where: ...` for " <>
          "a test on a column, `having: ...` for a test on an aggregate of a " <>
          "grouped query — so the DB does the work and indexes apply."
      end

    %Issue{
      rule: :repo_all_then_filter,
      message:
        "`Repo.all/1 |> Enum.filter/reject/find/...` pulls every row into " <>
          "the BEAM heap before filtering. " <> fix,
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
