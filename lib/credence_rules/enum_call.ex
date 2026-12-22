defmodule CredenceRules.EnumCall do
  @moduledoc """
  Finds remote `Enum.<fun>(…)` calls by function name and argument
  shape, for rules that flag what is passed to an `Enum` function
  (`query_in_enum_map`, and the reduce rules through
  `CredenceRules.ReduceAccumulator`).

  Only the fully written `Enum.<fun>(…)` call is matched. In a pipe,
  the call's argument list holds the arguments written after the piped
  value.
  """

  @doc """
  Returns `{fun, meta}` for every `Enum.<fun>(…)` call in `ast` whose
  `fun` is in `funs` and that has at least one argument satisfying
  `arg_pred`, in source order (an enclosing call before the calls
  nested in it). `meta` is the call node's metadata.
  """
  @spec matching(Macro.t(), [atom()], (Macro.t() -> boolean())) :: [{atom(), keyword()}]
  def matching(ast, funs, arg_pred) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {{:., _, [{:__aliases__, _, [:Enum]}, fun]}, meta, args} = node, acc
        when is_atom(fun) and is_list(args) ->
          if fun in funs and Enum.any?(args, arg_pred),
            do: {node, [{fun, meta} | acc]},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(found)
  end
end
