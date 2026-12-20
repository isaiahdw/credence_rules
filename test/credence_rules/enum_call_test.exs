defmodule CredenceRules.EnumCallTest do
  use ExUnit.Case, async: true

  alias CredenceRules.{EnumCall, SourcerorAst}

  defp matching(source, funs, arg_pred) do
    for {fun, meta} <- source |> Code.string_to_quoted!() |> EnumCall.matching(funs, arg_pred) do
      {fun, meta[:line]}
    end
  end

  defp lambda?(arg), do: match?({:fn, _, _}, arg)

  describe "matching/3" do
    test "returns the function name and metadata of a matching call" do
      assert matching("Enum.map(xs, fn x -> x end)", [:map], &lambda?/1) == [{:map, 1}]
    end

    test "skips a function that is not listed" do
      assert matching("Enum.each(xs, fn x -> x end)", [:map], &lambda?/1) == []
    end

    test "skips a call with no argument satisfying the predicate" do
      assert matching("Enum.map(xs, mapper)", [:map], &lambda?/1) == []
    end

    test "skips another module's function of the same name" do
      assert matching("Stream.map(xs, fn x -> x end)", [:map], &lambda?/1) == []
      assert matching("MyApp.Enum.map(xs, fn x -> x end)", [:map], &lambda?/1) == []
    end

    test "matches the call on the right of a pipe by its written arguments" do
      assert matching("xs |> Enum.map(fn x -> x end)", [:map], &lambda?/1) == [{:map, 1}]
    end

    test "returns an enclosing call before the calls nested in it" do
      source = """
      Enum.map(xs, fn x ->
        Enum.each(x, fn y -> y end)
      end)
      Enum.each(zs, fn z -> z end)
      """

      assert matching(source, [:map, :each], &lambda?/1) == [{:map, 1}, {:each, 2}, {:each, 4}]
    end

    test "works on a Sourceror AST with literal wrappers removed" do
      ast =
        "Enum.map(xs, fn x -> x end)"
        |> Sourceror.parse_string!()
        |> SourcerorAst.unwrap_literals()

      assert [{:map, meta}] = EnumCall.matching(ast, [:map], &lambda?/1)
      assert meta[:line] == 1
    end
  end
end
