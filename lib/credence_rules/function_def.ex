defmodule CredenceRules.FunctionDef do
  @moduledoc """
  Finds the `def` / `defp` clauses of a file together with their
  keyword blocks, for rules that look at the shape of a whole function
  clause (`function_level_else`, `stub_function`, `failure_as_success`).

  A clause's blocks are the keyword list after its head: `do`, and the
  `rescue`, `catch`, `else` and `after` blocks written at function
  level.
  """

  alias CredenceRules.AstKeyword

  @block_keys [:do, :rescue, :catch, :else, :after]

  @typedoc """
  One function clause. `meta` is the metadata of the `def` node and
  `blocks` holds the blocks the clause has, keyed by plain atoms.
  """
  @type clause :: %{
          kind: :def | :defp,
          name: atom(),
          meta: keyword(),
          blocks: keyword()
        }

  @doc """
  Returns every `def` / `defp` clause in `ast` that has a body, in
  source order. Bodiless heads are left out, as are definitions whose
  name is not a plain atom (`def unquote(name)(...)`).
  """
  @spec clauses(Macro.t()) :: [clause()]
  def clauses(ast) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {kind, meta, [head, blocks]} = node, acc when kind in [:def, :defp] and is_list(blocks) ->
          case name(head) do
            nil -> {node, acc}
            name -> {node, [%{kind: kind, name: name, meta: meta, blocks: blocks(blocks)} | acc]}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(found)
  end

  defp name({:when, _, [head | _guards]}), do: name(head)
  defp name({name, _, args}) when is_atom(name) and (is_list(args) or is_nil(args)), do: name
  defp name(_head), do: nil

  defp blocks(blocks) do
    for key <- @block_keys, AstKeyword.has_key?(blocks, key) do
      {key, AstKeyword.get(blocks, key)}
    end
  end
end
