defmodule CredenceRules.FunctionDefTest do
  use ExUnit.Case, async: true

  alias CredenceRules.FunctionDef

  defp clauses(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    FunctionDef.clauses(ast)
  end

  describe "clauses/1" do
    test "returns public and private clauses in source order" do
      source = ~S"""
      defmodule M do
        def a(x), do: x
        defp b(x) when is_integer(x), do: x
      end
      """

      assert [
               %{kind: :def, name: :a, meta: a_meta, blocks: [do: _]},
               %{kind: :defp, name: :b, meta: b_meta}
             ] = clauses(source)

      assert a_meta[:line] == 2
      assert b_meta[:line] == 3
    end

    test "lists the function-level blocks under plain keys" do
      source = ~S"""
      def run(x) do
        work(x)
      rescue
        e -> {:error, e}
      catch
        :exit, _ -> :error
      else
        value -> {:ok, value}
      after
        cleanup()
      end
      """

      assert [%{blocks: blocks}] = clauses(source)
      assert Keyword.keys(blocks) == [:do, :rescue, :catch, :else, :after]
    end

    test "reads a def written without parentheses" do
      assert [%{name: :version}] = clauses("def version, do: 1")
    end

    test "reads a Sourceror AST" do
      ast = Sourceror.parse_string!("def run(x) do\n  work(x)\nrescue\n  _ -> :ok\nend")

      assert [%{name: :run, blocks: blocks}] = FunctionDef.clauses(ast)
      assert Keyword.keys(blocks) == [:do, :rescue]
    end

    test "leaves out bodiless heads and unquoted names" do
      source = ~S"""
      defmodule M do
        def a(x, opts \\ [])
        def unquote(name)(x), do: x
      end
      """

      assert clauses(source) == []
    end
  end
end
