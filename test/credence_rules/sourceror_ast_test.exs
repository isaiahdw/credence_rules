defmodule CredenceRules.SourcerorAstTest do
  use ExUnit.Case, async: true

  alias CredenceRules.SourcerorAst

  defp strip_meta(ast), do: Macro.prewalk(ast, &Macro.update_meta(&1, fn _ -> [] end))

  defp unwrapped(source) do
    source |> Sourceror.parse_string!() |> SourcerorAst.unwrap_literals()
  end

  describe "unwrap_literals/1" do
    for source <- [
          "length(xs) == 0",
          ~S|m[:email] or m["email"]|,
          "if x > 1, do: {:ok, x}, else: :error",
          "def f(a) do\n  [1, 2.0, :three, a]\nend",
          "case x do\n  {:ok, v} -> v\n  _ -> nil\nend",
          "try do\n  f()\nrescue\n  e -> {:error, e}\nend",
          ~S|"tab\there" <> "line\nbreak" <> "\u00e9"|,
          ~S|"count: #{n}\n"|,
          ~S|'single\nquoted'|,
          ~S|:"quoted\natom"|,
          ~S|~r/raw\n/ == ~S"raw\n"|,
          ~s|\"\"\"\nheredoc\\tline\n\"\"\"|
        ] do
      test "matches the plain AST for #{inspect(source)}" do
        assert strip_meta(unwrapped(unquote(source))) ==
                 strip_meta(Code.string_to_quoted!(unquote(source)))
      end
    end

    test "keeps position metadata on calls" do
      assert {:==, meta, [{:length, call_meta, _}, 0]} = unwrapped("length(xs) == 0")
      assert meta[:line] == 1
      assert call_meta[:column] == 1
    end

    test "keeps a multi-expression block" do
      assert {:__block__, _, [_, _]} = unwrapped("a = 1\nb = 2")
    end
  end
end
