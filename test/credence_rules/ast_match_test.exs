defmodule CredenceRules.AstMatchTest do
  use ExUnit.Case, async: true

  alias CredenceRules.AstMatch

  @source ~S"""
  defmodule M do
    @top Path.expand("a", __DIR__)

    def one, do: Path.expand("b", __DIR__)

    defp two do
      "c" |> Path.expand(__DIR__)
    end
  end
  """

  defp plain, do: Code.string_to_quoted!(@source)

  defp unwrapped,
    do: @source |> Sourceror.parse_string!() |> CredenceRules.SourcerorAst.unwrap_literals()

  describe "find/3" do
    test "matches nested and piped calls, with lines and captures" do
      for ast <- [plain(), unwrapped()] do
        assert [
                 %{line: 2, captures: %{path: "a"}},
                 %{line: 4, captures: %{path: "b"}},
                 %{line: 7, captures: %{path: "c"}}
               ] = AstMatch.find(ast, "Path.expand(path, __DIR__)")
      end
    end

    test ":inside keeps matches under any of the given scopes" do
      matches =
        AstMatch.find(unwrapped(), "Path.expand(path, __DIR__)",
          inside: ["def _ do ... end", "defp _ do ... end"]
        )

      assert Enum.map(matches, & &1.captures.path) == ["b", "c"]
    end

    test "returns no matches when the pattern is absent" do
      assert [] = AstMatch.find(unwrapped(), "File.read!(_)")
    end
  end

  describe "find_many/2" do
    test "labels each match with the pattern it matched" do
      patterns = %{"expand" => "Path.expand(path, __DIR__)", "read" => "File.read!(_)"}

      matches = AstMatch.find_many(unwrapped(), patterns)

      assert [_ | _] = matches
      assert matches |> Enum.map(& &1.pattern) |> Enum.uniq() == ["expand"]
      assert matches |> Enum.map(& &1.line) |> Enum.reject(&is_integer/1) == []
    end
  end
end
