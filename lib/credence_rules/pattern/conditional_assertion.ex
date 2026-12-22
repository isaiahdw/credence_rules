defmodule CredenceRules.Pattern.ConditionalAssertion do
  @moduledoc """
  Test-quality rule: an assertion that holds on more than one outcome,
  or that runs on one outcome only.

  `assert a == 1 or b == 2` passes when either comparison holds, so the
  test does not say which result the code produces. An `assert` inside
  one branch of an `if` or `case` on the result does the same thing
  across statements: the branch the author did not expect asserts
  nothing and the test passes.

  ## Bad

      assert status == :ok or count == 0

      case Importer.run(path) do
        {:ok, rows} -> assert length(rows) == 3
        {:error, _} -> :ok
      end

      result = Importer.run(path)

      if result.rows != [] do
        assert hd(result.rows).name == "Ada"
      end

  ## Good

      assert status == :ok
      assert count == 0

      assert {:ok, rows} = Importer.run(path)
      assert length(rows) == 3

      assert [%{name: "Ada"} | _] = Importer.run(path).rows

  ## Detection

  Inside a `test` block:

  - **Disjunction.** The argument of `assert` is an `or`/`||` chain
    with two or more comparisons (`==`, `!=`, `===`, `!==`, `<`, `>`,
    `<=`, `>=`, `=~`) among its operands. For `refute`, the same with
    `and`/`&&`, which passes when either comparison is false.
  - **Branch.** An `if`, `unless`, `case` or `cond` in which one branch
    contains an assertion and another is missing or is a bare literal
    (`:ok`, `nil`), and whose condition or subject comes from the code
    under test: it contains a call into application code that takes
    arguments, or a variable bound from such a call.

  ## Not flagged

  - `assert x in [a, b]`.
  - Type unions: `assert is_nil(x) or is_binary(x)`.
  - `assert match?(a, x) or match?(b, x)`.
  - Alternatives for one value, `assert x == 1 or x == 2`: every
    operand is an equality on the same expression, which is `in`.
  - Branches where every arm asserts, calls `flunk` or raises.
  - Branches whose other arm does work (calls a function, returns a
    variable).
  - Conditions on the environment or on test data: `System`,
    `Version`, `Code` and other standard-library calls, zero-argument
    helpers (`windows?()`), module attributes, context variables,
    comprehension variables.
  """

  use CredenceRules.Rule

  alias CredenceRules.TestModule

  @severity :medium
  @confidence :medium

  @hint """
  State the one outcome the test expects. Split a disjunction into
  separate assertions, or pin the input so only one side applies. For a
  branch, match the expected shape first (`assert {:ok, rows} = ...`)
  and assert on the bound values after it; if both outcomes are valid,
  write one test per outcome.
  """

  @carve_outs [
    "The result is nondeterministic by contract (a race, a randomised choice) and both outcomes are correct",
    "The silent branch covers a platform or version where the behaviour does not apply"
  ]

  @do_not "Do not fill the silent branch with `assert true` or a no-op call, or fold the alternatives into `Enum.any?/1`: the test still passes on more than one outcome."

  @comparisons ~w(== != === !== < > <= >= =~)a
  @equalities ~w(== ===)a
  @chains %{assert: [:or, :||], refute: [:and, :&&]}

  @impl true
  def priority, do: 354

  @impl true
  def check(ast, opts) do
    for test <- TestModule.tests(ast, opts),
        issue <- disjunctions(test.body) ++ branches(test.body) do
      issue
    end
    |> Enum.uniq_by(& &1.meta.line)
  end

  defp disjunctions(body) do
    for %{kind: :assertion, name: macro, args: [argument | _], line: line} <- TestModule.calls(body),
        [operator | _] = operators <- [Map.get(@chains, macro)],
        operands = operands(argument, operators),
        comparisons = Enum.filter(operands, &comparison?/1),
        match?([_, _ | _], comparisons),
        not alternatives?(operands) do
      disjunction_issue(macro, operator, line)
    end
  end

  defp operands({operator, _, [left, right]} = node, operators) do
    if operator in operators,
      do: operands(left, operators) ++ operands(right, operators),
      else: [node]
  end

  defp operands(node, _operators), do: [node]

  defp comparison?({operator, _, [_left, _right]}), do: operator in @comparisons
  defp comparison?(_operand), do: false

  # Every operand is an equality and one expression is a side of all of
  # them: `x == 1 or x == 2`.
  defp alternatives?(operands) do
    sides =
      Enum.map(operands, fn
        {operator, _, [left, right]} when operator in @equalities ->
          MapSet.new([Macro.to_string(left), Macro.to_string(right)])

        _operand ->
          MapSet.new()
      end)

    sides |> Enum.reduce(&MapSet.intersection/2) |> MapSet.size() > 0
  end

  defp branches(body) do
    produced = produced_variables(body)

    {_ast, issues} =
      Macro.prewalk(body, [], fn node, acc ->
        with {kind, line, subjects, arms} <- branch(node),
             true <- Enum.any?(arms, &TestModule.asserts?/1),
             true <- Enum.any?(arms, &silent?/1),
             true <- Enum.any?(subjects, &under_test?(&1, produced)) do
          {node, [branch_issue(kind, line) | acc]}
        else
          _ -> {node, acc}
        end
      end)

    Enum.reverse(issues)
  end

  # `{kind, line, subjects, arms}` for a branching expression; a missing
  # `else` is a `nil` arm.
  defp branch({kind, meta, [condition, blocks]}) when kind in [:if, :unless] and is_list(blocks),
    do: {kind, meta[:line], [condition], [Keyword.get(blocks, :do), Keyword.get(blocks, :else)]}

  defp branch({:case, meta, [subject, [{:do, clauses}]]}) when is_list(clauses),
    do: {:case, meta[:line], [subject], clause_bodies(clauses)}

  defp branch({:cond, meta, [[{:do, clauses}]]}) when is_list(clauses) do
    conditions = for {:->, _, [[condition], _body]} <- clauses, do: condition
    {:cond, meta[:line], conditions, clause_bodies(clauses)}
  end

  defp branch(_node), do: nil

  defp clause_bodies(clauses), do: for({:->, _, [_patterns, body]} <- clauses, do: body)

  defp silent?(arm), do: is_atom(arm) or is_number(arm) or is_binary(arm)

  defp under_test?(subject, produced) do
    application_call_with_arguments?(subject) or
      Enum.any?(TestModule.variables(subject), &MapSet.member?(produced, &1))
  end

  defp application_call_with_arguments?(ast) do
    ast
    |> TestModule.calls()
    |> Enum.any?(&(TestModule.application_call?(&1) and &1.args != []))
  end

  # Variables bound by a match whose right side calls application code
  # or reads a variable bound that way.
  defp produced_variables(body) do
    {_ast, produced} =
      Macro.prewalk(body, MapSet.new(), fn
        {:=, _, [pattern, value]} = node, acc ->
          if under_test?(value, acc),
            do: {node, pattern |> TestModule.variables() |> MapSet.new() |> MapSet.union(acc)},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    produced
  end

  defp disjunction_issue(macro, operator, line) do
    %Issue{
      rule: :conditional_assertion,
      message:
        "`#{macro}` on comparisons joined by `#{operator}` passes when only one of them " <>
          "#{if macro == :assert, do: "holds", else: "is false"}, so the test does not pin the " <>
          "outcome. Write one assertion per comparison, or fix the input so one applies.",
      meta: %{line: line}
    }
  end

  defp branch_issue(kind, line) do
    %Issue{
      rule: :conditional_assertion,
      message:
        "This `#{kind}` asserts in one branch and does nothing in another: when the code " <>
          "under test takes the other branch the test passes without checking anything. " <>
          "Assert the expected shape first, then assert on its values.",
      meta: %{line: line}
    }
  end
end
