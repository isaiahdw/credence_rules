defmodule CredenceRules.Pattern.IdentityPassthrough do
  @moduledoc """
  Shape rule: a `case` whose every clause returns exactly what it
  matched is a no-op — just return the expression directly.

  LLMs ship these in two flavours: as nervous "preserve the tagged-tuple
  shape" boilerplate, or as half-finished branches where every arm was
  going to do something different and then ended up identical.

  ## Bad

      case do_something() do
        {:ok, value} -> {:ok, value}
        {:error, reason} -> {:error, reason}
      end

  ## Good

      do_something()

  ## Detection

  Fires when a `case` has two or more clauses and each body rebuilds
  its own pattern.

  A clause whose pattern contains a map or struct is not an identity:
  `%{a: a} -> %{a: a}` drops every other key.

  Without a catch-all clause (`other -> other`) the `case` raises
  `CaseClauseError` on an unmatched value, while the bare expression
  returns it. The finding says so when that applies.

  Companion rules: `CredenceRules.Pattern.WithIdentityDo` and
  `CredenceRules.Pattern.WithIdentityElse` cover the equivalent
  `with` shapes.

  Ported from
  [`ExSlop.Check.Refactor.IdentityPassthrough`](https://hex.pm/packages/ex_slop).
  """

  use CredenceRules.Rule

  alias CredenceRules.IdentityClause

  @impl true
  def priority, do: 450

  @impl true
  def check(ast, _opts) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {:case, meta, [_expr, [do: clauses]]} = node, acc when is_list(clauses) ->
          if match?([_, _ | _], clauses) and Enum.all?(clauses, &IdentityClause.identity?/1),
            do: {node, [build_issue(meta, Enum.any?(clauses, &IdentityClause.catch_all?/1)) | acc]},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  defp build_issue(meta, exhaustive?) do
    %Issue{
      rule: :identity_passthrough,
      message:
        "Identity `case` — every clause returns exactly what it matched. Drop the " <>
          "`case` and use the expression directly." <> non_exhaustive_note(exhaustive?),
      meta: %{line: Keyword.get(meta, :line)}
    }
  end

  defp non_exhaustive_note(true), do: ""

  defp non_exhaustive_note(false),
    do:
      " The `case` raises `CaseClauseError` on a value no clause matches; " <>
        "the bare expression returns that value instead."
end
