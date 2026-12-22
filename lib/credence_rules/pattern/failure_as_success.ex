defmodule CredenceRules.Pattern.FailureAsSuccess do
  @moduledoc """
  Error-handling rule: a handler that catches every failure must not
  answer with a bare success value.

  `catch _, _ -> :ok` turns an exit, a throw and a raised error into
  the same reply as the working path. The caller carries on
  as if the work was done and nothing records that it was not.

  ## Bad

      defp close(port) do
        Port.close(port)
      catch
        _, _ -> :ok
      end

      def load(path) do
        try do
          {:ok, parse(File.read!(path))}
        catch
          _kind, _reason -> {:ok, []}
        end
      end

  ## Good

      defp close(port) do
        Port.close(port)
      catch
        :error, :badarg -> :ok
      end

      def load(path) do
        with {:ok, raw} <- File.read(path), do: parse(raw)
      end

  ## Detection

  A `catch` clause of a `try`, or of a `def` / `defp` body, is flagged
  when both hold:

  - it matches everything: its pattern is made only of `_` and
    variables, with no guard;
  - its body is exactly `:ok`, `true`, `[]`, `%{}`, or an `:ok` tuple
    of literals.

  ## Not flagged

  - A clause that names what it handles: `:exit, _`, `:throw, :halt`.
  - `rescue` clauses, which `rescue_catch_all` reads.
  - A body that does anything else: logs, re-raises, builds a value
    from the exception.
  - `nil`, `false`, `:error` and `{:error, _}` bodies, which do not
    claim success.
  - `case` and `with ... else` clauses, which `false_success_error`
    reads.
  - Files under a `test` directory.
  """

  use CredenceRules.Rule

  alias CredenceRules.{FunctionDef, LiteralValue, TestPath}

  @severity :medium
  @confidence :medium

  @hint """
  Match the failures the code expects (`:exit, _`, `:throw, value`) and
  return `{:error, reason}` for them. Let everything else crash.
  """

  @carve_outs [
    "Best-effort cleanup whose outcome no caller reads, such as closing a handle during shutdown"
  ]

  @do_not "Do not add a log line or bind the success value to a variable to change the clause body: every failure still comes back as success."

  @impl true
  def priority, do: 427

  @impl true
  def check(ast, opts) do
    if TestPath.test_file?(opts) do
      []
    else
      ast
      |> handler_clauses()
      |> Enum.filter(&failure_as_success?/1)
      |> Enum.map(&build_issue/1)
      |> Enum.uniq_by(& &1.meta.line)
      |> Enum.sort_by(& &1.meta.line)
    end
  end

  # Every `catch` clause of the function bodies and `try` expressions
  # in `ast`.
  defp handler_clauses(ast) do
    for blocks <- function_blocks(ast) ++ try_blocks(ast),
        clause <- List.wrap(Keyword.get(blocks, :catch)),
        do: clause
  end

  defp function_blocks(ast), do: ast |> FunctionDef.clauses() |> Enum.map(& &1.blocks)

  defp try_blocks(ast) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:try, _, [blocks]} = node, acc when is_list(blocks) ->
          if Keyword.keyword?(blocks), do: {node, [blocks | acc]}, else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp failure_as_success?({:->, _, [patterns, body]}),
    do: Enum.all?(patterns, &variable?/1) and success?(body)

  defp failure_as_success?(_other), do: false

  defp variable?({name, _, context}) when is_atom(name) and is_atom(context), do: true
  defp variable?(_pattern), do: false

  defp success?(body),
    do: body in [:ok, true] or LiteralValue.empty_collection?(body) or LiteralValue.ok_tuple?(body)

  defp build_issue({:->, meta, [patterns, body]}) do
    pattern = Enum.map_join(patterns, ", ", &Macro.to_string/1)

    %Issue{
      rule: :failure_as_success,
      message:
        "`catch #{pattern} -> #{Macro.to_string(body)}` answers every failure " <>
          "with a success value: the caller cannot tell the work was not done. " <>
          "Match the failures the code expects and return an error for them.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
