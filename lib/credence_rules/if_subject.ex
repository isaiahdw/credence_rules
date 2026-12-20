defmodule CredenceRules.IfSubject do
  @moduledoc """
  Shared detector for the "test, then read again" rules
  (`map_has_key_then_get`, `match_test_then_extract`): an `if` whose
  condition tests something about a subject and whose branch then
  reads that same subject a second time.

      if Map.has_key?(params, "id") do   # tests `params` / `"id"`
        Map.get(params, "id")            # reads it again
      end

  The rule supplies both halves: how to pull the subject out of the
  condition, and what counts as a branch reading it again.
  """

  @typedoc "Pulls the tested subject out of an `if` condition."
  @type extract(subject) :: (Macro.t() -> {:ok, subject} | :no)

  @typedoc "Decides whether a branch body reads the subject again."
  @type reread(subject) :: (Macro.t(), subject -> boolean())

  @doc """
  Returns `{meta, subject}` for every `if` in `ast` whose condition
  yields a subject through `extract` and whose `do` or `else` branch
  satisfies `reread?` for that subject, in source order. `meta` is the
  `if` node's metadata.

  `reread?` is called only for branches that are present.
  """
  @spec reread(Macro.t(), extract(subject), reread(subject)) :: [{keyword(), subject}]
        when subject: term()
  def reread(ast, extract, reread?) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:if, meta, [condition, kw]} = node, acc when is_list(kw) ->
          with {:ok, subject} <- extract.(condition),
               true <- Enum.any?([:do, :else], &branch_rereads?(kw, &1, subject, reread?)) do
            {node, [{meta, subject} | acc]}
          else
            _ -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(found)
  end

  defp branch_rereads?(kw, key, subject, reread?) do
    case Keyword.get(kw, key) do
      nil -> false
      branch -> reread?.(branch, subject)
    end
  end
end
