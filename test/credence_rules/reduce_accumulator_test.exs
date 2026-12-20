defmodule CredenceRules.ReduceAccumulatorTest do
  use ExUnit.Case, async: true

  alias CredenceRules.{ReduceAccumulator, SourcerorAst}

  # The misuse under test: passing the accumulator to `grow/2`.
  defp grows?({:grow, _, [target | _]}, acc_name), do: ReduceAccumulator.var?(target, acc_name)
  defp grows?(_node, _acc_name), do: false

  defp lines(source) do
    source
    |> Code.string_to_quoted!()
    |> ReduceAccumulator.calls(&grows?/2)
    |> Enum.map(&Keyword.get(&1, :line))
  end

  describe "calls/2" do
    test "returns the call whose reducer misuses its accumulator" do
      assert lines("Enum.reduce(xs, [], fn x, acc -> grow(acc, x) end)") == [1]
    end

    test "matches `Enum.reduce_while`" do
      assert lines("Enum.reduce_while(xs, [], fn x, acc -> {:cont, grow(acc, x)} end)") == [1]
    end

    test "matches the piped form" do
      assert lines("xs |> Enum.reduce([], fn x, acc -> grow(acc, x) end)") == [1]
    end

    test "names the accumulator after the reducer's second parameter" do
      assert lines("Enum.reduce(xs, [], fn x, list -> grow(list, x) end)") == [1]
      assert lines("Enum.reduce(xs, [], fn x, list -> grow(x, list) end)") == []
    end

    test "skips a reducer that does not misuse the accumulator" do
      assert lines("Enum.reduce(xs, [], fn x, acc -> [x | acc] end)") == []
    end

    test "skips a reducer whose second parameter is a pattern" do
      assert lines("Enum.reduce(xs, {[], 0}, fn x, {acc, n} -> {grow(acc, x), n} end)") == []
    end

    test "skips a multi-clause reducer and a captured reducer" do
      assert lines("Enum.reduce(xs, [], fn\n  nil, acc -> acc\n  x, acc -> grow(acc, x)\nend)") == []
      assert lines("Enum.reduce(xs, [], &append/2)") == []
    end

    test "skips other Enum functions" do
      assert lines("Enum.map_reduce(xs, [], fn x, acc -> {x, grow(acc, x)} end)") == []
    end

    test "returns calls in source order" do
      source = """
      a = Enum.reduce(xs, [], fn x, acc -> grow(acc, x) end)
      b = Enum.reduce(xs, [], fn x, acc -> [x | acc] end)
      c = Enum.reduce(ys, [], fn y, acc -> grow(acc, y) end)
      """

      assert lines(source) == [1, 3]
    end

    test "works on a Sourceror AST with literal wrappers removed" do
      ast =
        "Enum.reduce(xs, [], fn x, acc -> grow(acc, x) end)"
        |> Sourceror.parse_string!()
        |> SourcerorAst.unwrap_literals()

      assert [meta] = ReduceAccumulator.calls(ast, &grows?/2)
      assert meta[:line] == 1
    end
  end

  describe "var?/2" do
    test "true for a reference to the named variable" do
      assert ReduceAccumulator.var?(quote(do: acc), :acc)
    end

    test "false for another variable" do
      refute ReduceAccumulator.var?(quote(do: other), :acc)
    end

    test "false for a call of the same name" do
      refute ReduceAccumulator.var?(quote(do: acc()), :acc)
    end
  end

  describe "span/1" do
    test "ends at the closing parenthesis when the parser recorded it" do
      assert ReduceAccumulator.span(line: 3, closing: [line: 5, column: 4]) == %{line: 3, last_line: 5}
    end

    test "is one line without closing metadata" do
      assert ReduceAccumulator.span(line: 3) == %{line: 3, last_line: 3}
    end
  end
end
