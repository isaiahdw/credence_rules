defmodule CredenceRules.SourcerorAst do
  @moduledoc """
  Converts a Sourceror AST into the shape `Code.string_to_quoted/2`
  produces, keeping node metadata.

  Sourceror wraps every literal — atoms, numbers, strings, lists,
  2-tuples, and the keys of `do:`/`else:` keyword blocks — in
  `{:__block__, meta, [literal]}` so the literal has somewhere to carry
  its position and comments. A rule that matches `rhs == 0` or
  `[do: body]` does not match the wrapped form.

  `unwrap_literals/1` removes those wrappers, so a rule written against
  the plain AST matches a Sourceror parse too. Calls, operators,
  variables and real multi-expression blocks keep their Sourceror
  metadata (`:line`, `:column`, `:leading_comments`, `:end_of_expression`,
  …). A wrapped literal's own metadata is dropped with its wrapper.

  Sourceror also keeps escape sequences as written (`"a\\nb"` holds a
  backslash and an `n`). Quoted strings, charlists and atoms are
  unescaped here, so a literal holds the value the compiler sees.
  Sigil contents stay as written, as they do in the plain AST.
  """

  @string_delimiters ["\"", "\"\"\""]
  @charlist_delimiters ["'", "'''"]

  @doc """
  Removes the single-literal `__block__` wrappers from a Sourceror AST.
  """
  @spec unwrap_literals(Macro.t()) :: Macro.t()
  def unwrap_literals(ast), do: Macro.prewalk(ast, &unwrap/1)

  defp unwrap({:__block__, meta, [literal]} = node) do
    if literal?(literal), do: unescape(literal, Keyword.get(meta, :delimiter)), else: node
  end

  # An interpolated string: its literal segments are bare binaries.
  defp unwrap({:<<>>, meta, parts} = node) when is_list(parts) do
    case Keyword.get(meta, :delimiter) do
      delimiter when delimiter in @string_delimiters ->
        {:<<>>, meta, Enum.map(parts, &unescape(&1, delimiter))}

      _ ->
        node
    end
  end

  defp unwrap(node), do: node

  defp unescape(binary, delimiter) when is_binary(binary) and delimiter in @string_delimiters,
    do: unescape_string(binary)

  defp unescape(charlist, delimiter) when is_list(charlist) and delimiter in @charlist_delimiters do
    if Enum.all?(charlist, &is_integer/1),
      do: charlist |> List.to_string() |> unescape_string() |> String.to_charlist(),
      else: charlist
  end

  defp unescape(atom, "\"") when is_atom(atom) and atom not in [nil, true, false],
    do: atom |> Atom.to_string() |> unescape_string() |> String.to_atom()

  defp unescape(literal, _delimiter), do: literal

  # Sourceror does not validate escapes, so an invalid one stays as written.
  defp unescape_string(binary) do
    Macro.unescape_string(binary)
  rescue
    ArgumentError -> binary
  end

  defp literal?(term)
       when is_atom(term) or is_number(term) or is_binary(term) or is_list(term),
       do: true

  defp literal?({_left, _right}), do: true
  defp literal?(_), do: false
end
