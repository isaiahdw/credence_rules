defmodule CredenceRules.Pattern.FunctionLevelElse do
  @moduledoc """
  Error-handling rule: a function body must not carry an `else` block
  on its own.

  `def ... do ... else ... end` is `try` sugar: the `else` clauses match
  the value of the body when nothing was raised or thrown. Without a
  `rescue` or `catch` beside it there is no `try` to speak of, and the
  block reads as the `else` of a `with` whose opening line is gone. Any
  body value that no clause matches raises `TryClauseError`.

  ## Bad

      def fetch_user(id) do
        {:ok, user} <- Accounts.get(id)
        {:ok, user}
      else
        {:error, reason} -> {:error, reason}
      end

  ## Good

      def fetch_user(id) do
        with {:ok, user} <- Accounts.get(id) do
          {:ok, user}
        else
          {:error, reason} -> {:error, reason}
        end
      end

  ## Detection

  A `def` or `defp` clause whose keyword blocks include `else` and
  neither `rescue` nor `catch`. The finding is reported on the `def`
  line.

  ## Not flagged

  - `else` next to `rescue` or `catch`, where it handles the value of a
    body that did not fail.
  - `else` of an `if`, `with` or `try` inside the body.
  - `defmacro` and `defmacrop`.
  """

  use CredenceRules.Rule

  alias CredenceRules.FunctionDef

  @severity :high
  @confidence :high

  @hint """
  Wrap the body in the `with` (or `case`) the `else` clauses belong to,
  or delete the `else` block if the body's value needs no matching.
  """

  @carve_outs [
    "The `else` clauses deliberately match the body's value and a `TryClauseError` on any other value is intended"
  ]

  @do_not "Do not wrap the body in an explicit `try` or add a `rescue` clause to keep the `else`: its clauses still raise `TryClauseError` on any other value."

  @impl true
  def priority, do: 430

  @impl true
  def check(ast, _opts) do
    for %{blocks: blocks} = clause <- FunctionDef.clauses(ast),
        Keyword.has_key?(blocks, :else),
        not Keyword.has_key?(blocks, :rescue),
        not Keyword.has_key?(blocks, :catch) do
      build_issue(clause)
    end
  end

  defp build_issue(%{kind: kind, name: name, meta: meta}) do
    %Issue{
      rule: :function_level_else,
      message:
        "`#{kind} #{name}` has an `else` block with no `rescue` or `catch`: the " <>
          "clauses match the body's value and raise `TryClauseError` on anything " <>
          "else. Put the body in the `with` or `case` the clauses belong to, or " <>
          "delete the block.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
