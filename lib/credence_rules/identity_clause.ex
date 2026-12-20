defmodule CredenceRules.IdentityClause do
  @moduledoc """
  Clause predicates shared by the identity rules (`identity_passthrough`,
  `with_identity_else`): a `case` or `else` block whose every clause
  returns exactly what it matched.
  """

  @doc """
  True if the `->` clause returns exactly the value its pattern matched.

  A map or struct pattern matches a value with extra keys, and the
  rebuilt literal drops them, so a clause with one is not an identity.
  """
  @spec identity?(Macro.t()) :: boolean()
  def identity?({:->, _, [[pattern], body]}),
    do: strip(pattern) == strip(body) and not projection?(pattern)

  def identity?(_clause), do: false

  @doc """
  True if the `->` clause matches any value: its pattern is a bare
  variable or `_`.
  """
  @spec catch_all?(Macro.t()) :: boolean()
  def catch_all?({:->, _, [[{name, _, context}], _body]}) when is_atom(name) and is_atom(context),
    do: true

  def catch_all?(_clause), do: false

  defp projection?(pattern) do
    {_ast, found?} =
      Macro.prewalk(pattern, false, fn
        {form, _, _} = node, _acc when form in [:%{}, :%] -> {node, true}
        node, acc -> {node, acc}
      end)

    found?
  end

  defp strip(ast) do
    Macro.prewalk(ast, fn
      {form, _meta, args} -> {form, [], args}
      other -> other
    end)
  end
end
