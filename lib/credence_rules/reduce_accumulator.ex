defmodule CredenceRules.ReduceAccumulator do
  @moduledoc """
  Shared detector for the "quadratic accumulator" rules
  (`list_append_in_reduce`, `string_concat_in_reduce`): an
  `Enum.reduce` / `Enum.reduce_while` whose reducer rebuilds the
  accumulator with an operator that copies it on every iteration.

  The reducer must be written inline as a single-clause
  `fn item, acc -> … end` whose second parameter is a plain variable.
  """

  alias CredenceRules.EnumCall

  @reduce_funs [:reduce, :reduce_while]

  @typedoc """
  Decides whether one node of the reducer body misuses the accumulator
  variable named by the second argument.
  """
  @type misuse :: (Macro.t(), atom() -> boolean())

  @doc """
  Returns the metadata of every `Enum.reduce` / `Enum.reduce_while`
  call in `ast` whose inline reducer body has a node for which
  `misuse?` returns true, in source order.
  """
  @spec calls(Macro.t(), misuse()) :: [keyword()]
  def calls(ast, misuse?) do
    ast
    |> EnumCall.matching(@reduce_funs, &reducer_misuses?(&1, misuse?))
    |> Enum.map(fn {_fun, meta} -> meta end)
  end

  @doc """
  Finding metadata for the call with metadata `meta`: its first line
  as `:line`, and as `:last_line` the line of its closing parenthesis
  when the parser recorded one, otherwise the first line.
  """
  @spec span(keyword()) :: %{line: pos_integer() | nil, last_line: pos_integer() | nil}
  def span(meta) do
    line = Keyword.get(meta, :line)

    case Keyword.get(meta, :closing) do
      closing when is_list(closing) -> %{line: line, last_line: Keyword.get(closing, :line, line)}
      _ -> %{line: line, last_line: line}
    end
  end

  @doc """
  True if `node` is a reference to the variable `name`.
  """
  @spec var?(Macro.t(), atom()) :: boolean()
  def var?({name, _, ctx}, name) when is_atom(name) and is_atom(ctx), do: true
  def var?(_, _), do: false

  defp reducer_misuses?({:fn, _, [{:->, _, [[_item, {acc_name, _, ctx}], body]}]}, misuse?)
       when is_atom(acc_name) and is_atom(ctx) do
    {_ast, found?} =
      Macro.prewalk(body, false, fn node, found? ->
        {node, found? or misuse?.(node, acc_name)}
      end)

    found?
  end

  defp reducer_misuses?(_arg, _misuse?), do: false
end
