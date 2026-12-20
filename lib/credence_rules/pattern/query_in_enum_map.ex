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

  A `Repo` call in a generator (`for u <- Repo.all(User), …`) runs
  once and is not flagged.

  Test files are not checked: a test that inserts or reloads a
  handful of rows in a loop has no N to scale with.

  This rule is a tripwire on Ecto-less projects. Worth keeping for
  cross-project portability: if the codebase ever adopts Ecto, the
  rule will catch the first N+1 introduced.
  """

  use CredenceRules.Rule

  @do_not "Do not move the `Repo` call into a helper the lambda calls, or switch the loop to `Stream.map/2`: it is still one query per element."

  alias CredenceRules.{AstKeyword, EnumCall, TestPath}

  @flagged_enum_funs ~w(map each flat_map filter reject find count reduce
                        partition group_by any? all? count_by min_by max_by)a

  @impl true
  def priority, do: 480

  @impl true
  def check(ast, opts) do
    if TestPath.test_file?(opts) do
      []
    else
      # When one line holds several flagged calls, the last of them is
      # the one reported.
      (enum_issues(ast) ++ comprehension_issues(ast))
      |> Enum.reverse()
      |> Enum.uniq_by(& &1.meta.line)
      |> Enum.sort_by(& &1.meta.line)
    end
  end

  # Covers both `Enum.map(enum, fn -> ... end)` and
  # `Enum.map(enum, &captured)`.
  defp enum_issues(ast) do
    ast
    |> EnumCall.matching(@flagged_enum_funs, &contains_repo_call?/1)
    |> Enum.map(fn {fun, meta} -> build_issue(meta, "`Enum.#{fun}` lambda") end)
  end

  # `for … do body end` with a Repo call in `body`.
  defp comprehension_issues(ast) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {:for, meta, [_ | _] = args} = node, acc ->
          with blocks when is_list(blocks) <- List.last(args),
               body when not is_nil(body) <- AstKeyword.get(blocks, :do),
               true <- contains_repo_call?(body) do
            {node, [build_issue(meta, "`for` comprehension body") | acc]}
          else
            _ -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  defp contains_repo_call?(ast) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        _node, true ->
          {[], true}

        # `Repo.fun(...)` or `MyApp.Repo.fun(...)` — match any alias path
        # whose last segment is `:Repo`.
        {{:., _, [{:__aliases__, _, parts}, _fun]}, _, _} = node, _
        when is_list(parts) ->
          if List.last(parts) == :Repo,
            do: {node, true},
            else: {node, false}

        node, acc ->
          {node, acc}
      end)

    found?
  end

  defp build_issue(meta, site) do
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
