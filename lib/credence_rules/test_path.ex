defmodule CredenceRules.TestPath do
  @moduledoc """
  Tells whether the file a rule is checking is test code, from the
  `:source_path` the analyser puts in the rule's opts and from the
  file's AST.
  """

  @doc """
  True if `opts[:source_path]` has a `test` directory in it or names a
  `*_test.exs` file. False when no path is given.
  """
  @spec test_file?(keyword()) :: boolean()
  def test_file?(opts) do
    case Keyword.get(opts, :source_path) do
      path when is_binary(path) ->
        "test" in Path.split(path) or String.ends_with?(path, "_test.exs")

      _ ->
        false
    end
  end

  @doc """
  True if the file is test code by its path (`test_file?/1`) or by its
  content: a module that uses `ExUnit.Case` or `ExUnit.CaseTemplate`.

      iex> ast = Code.string_to_quoted!("defmodule MyTest do\\n  use ExUnit.Case\\nend")
      iex> CredenceRules.TestPath.test_code?(ast, [])
      true
      iex> CredenceRules.TestPath.test_code?(ast, source_path: "lib/my_app/checks.ex")
      true
      iex> CredenceRules.TestPath.test_code?(quote(do: :ok), source_path: "lib/my_app/checks.ex")
      false
  """
  @spec test_code?(Macro.t(), keyword()) :: boolean()
  def test_code?(ast, opts), do: test_file?(opts) or CredenceRules.TestModule.exunit_file?(ast)

  @doc "The issues `scan` returns, or `[]` when the file is test code."
  @spec unless_test(keyword(), (-> [issue])) :: [issue] when issue: term()
  def unless_test(opts, scan) when is_function(scan, 0) do
    if test_file?(opts), do: [], else: scan.()
  end
end
