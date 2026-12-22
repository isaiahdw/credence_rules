defmodule CredenceRules.IfSubjectTest do
  use ExUnit.Case, async: true

  alias CredenceRules.{IfSubject, SourcerorAst}

  # The subject is the variable tested by `ready?(var)`; a branch
  # rereads it by calling `use(var)`.
  defp extract({:ready?, _, [{name, _, ctx}]}) when is_atom(ctx), do: {:ok, name}
  defp extract(_condition), do: :no

  defp rereads?(branch, name) do
    {_ast, found?} =
      Macro.prewalk(branch, false, fn node, found? ->
        {node, found? or match?({:use, _, [{^name, _, _}]}, node)}
      end)

    found?
  end

  defp reread(source) do
    for {meta, subject} <- source |> Code.string_to_quoted!() |> IfSubject.reread(&extract/1, &rereads?/2) do
      {meta[:line], subject}
    end
  end

  describe "reread/3" do
    test "returns the `if` whose `do` branch rereads the subject" do
      assert reread("if ready?(x), do: use(x)") == [{1, :x}]
    end

    test "returns the `if` whose `else` branch rereads the subject" do
      assert reread("if ready?(x), do: :ok, else: use(x)") == [{1, :x}]
    end

    test "skips an `if` whose branches do not reread the subject" do
      assert reread("if ready?(x), do: use(y), else: :error") == []
    end

    test "skips an `if` whose condition yields no subject" do
      assert reread("if other?(x), do: use(x)") == []
    end

    test "calls the branch predicate only for branches that are present" do
      test_pid = self()

      seen = fn branch, _subject ->
        send(test_pid, {:branch, branch})
        false
      end

      "if ready?(x), do: :only"
      |> Code.string_to_quoted!()
      |> IfSubject.reread(&extract/1, seen)

      assert_received {:branch, :only}
      refute_received {:branch, _}
    end

    test "returns matches in source order, an enclosing `if` first" do
      source = """
      if ready?(a) do
        if ready?(b), do: use(b)
        use(a)
      end

      if ready?(c), do: use(c)
      """

      assert reread(source) == [{1, :a}, {2, :b}, {6, :c}]
    end

    test "works on a Sourceror AST with literal wrappers removed" do
      ast =
        "if ready?(x) do\n  use(x)\nend"
        |> Sourceror.parse_string!()
        |> SourcerorAst.unwrap_literals()

      assert [{meta, :x}] = IfSubject.reread(ast, &extract/1, &rereads?/2)
      assert meta[:line] == 1
    end
  end
end
