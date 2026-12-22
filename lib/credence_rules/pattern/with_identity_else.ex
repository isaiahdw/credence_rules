defmodule CredenceRules.Pattern.WithIdentityElse do
  @moduledoc """
  Shape rule: a `with` whose `else` clauses all return exactly what they
  matched is doing nothing — drop the `else`.

  When every `else` arm has the form `pattern -> pattern`, the block is
  preserving the failure shape that `with` already preserves for free.

  ## Bad

      with {:ok, result} <- do_something() do
        format(result)
      else
        {:error, reason} -> {:error, reason}
      end

  ## Good

      with {:ok, result} <- do_something() do
        format(result)
      end

  ## Detection

  Fires when every `else` clause rebuilds its own pattern.

  A clause whose pattern contains a map or struct is not an identity:
  `%{a: a} -> %{a: a}` drops every other key.

  Without a catch-all clause (`other -> other`) the `else` raises
  `WithClauseError` on an unmatched value, while a `with` that has no
  `else` returns it. The finding says so when that applies.

  Companion: `CredenceRules.Pattern.WithIdentityDo` catches the
  no-else identity case.

  Ported from
  [`ExSlop.Check.Refactor.WithIdentityElse`](https://hex.pm/packages/ex_slop).
  """

  use CredenceRules.Rule

  alias CredenceRules.IdentityClause

  alias CredenceRules.AstKeyword

  @impl true
  def priority, do: 450

  @impl true
  def check(ast, _opts) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {:with, meta, args} = node, acc when is_list(args) ->
          case identity_else(args) do
            {:ok, exhaustive?} -> {node, [build_issue(meta, exhaustive?) | acc]}
            :error -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  # `{:ok, exhaustive?}` when every `else` clause is an identity.
  defp identity_else(args) do
    with kw when is_list(kw) <- last_arg(args),
         [_ | _] = clauses <- AstKeyword.get(kw, :else),
         true <- Enum.all?(clauses, &IdentityClause.identity?/1) do
      {:ok, Enum.any?(clauses, &IdentityClause.catch_all?/1)}
    else
      _ -> :error
    end
  end

  defp last_arg([arg]), do: arg
  defp last_arg([_ | rest]), do: last_arg(rest)
  defp last_arg([]), do: nil

  defp build_issue(meta, exhaustive?) do
    %Issue{
      rule: :with_identity_else,
      message:
        "Identity `else` in `with` — every clause returns exactly what it matched. " <>
          "Drop the `else` block; `with` already passes failure shapes through." <>
          non_exhaustive_note(exhaustive?),
      meta: %{line: Keyword.get(meta, :line)}
    }
  end

  defp non_exhaustive_note(true), do: ""

  defp non_exhaustive_note(false),
    do:
      " The `else` raises `WithClauseError` on a value no clause matches; " <>
        "without it `with` returns that value."
end
