defmodule CredenceRules.Pattern.RescueSwallowInTest do
  @moduledoc """
  Test-quality rule: a `try` inside a test whose catch-all clause
  returns a value, so a crash in the code under test passes.

  `rescue _ -> :ok` catches every exception raised in the `try` body,
  including the `ExUnit.AssertionError` of a failed `assert`. The test
  reports success for a crash and for a failed assertion alike.

  ## Bad

      test "imports the file" do
        try do
          assert {:ok, _} = Importer.run(path)
        rescue
          _ -> :ok
        end
      end

      test "does not crash on bad input" do
        try do
          Parser.parse(nil)
        catch
          _kind, _reason -> nil
        end
      end

  ## Good

      test "imports the file" do
        assert {:ok, _} = Importer.run(path)
      end

      test "rejects bad input" do
        assert_raise ArgumentError, fn -> Parser.parse(nil) end
      end

  ## Detection

  Inside a `test` block, a `try` is flagged when all of these hold:

  - its value is discarded: it is a statement of the test body, or a
    statement other than the last one of a nested block;
  - its body contains an assertion or a call into application code;
  - a `rescue` clause matches `_` or a bare variable, or a `catch`
    clause matches `kind, reason` with variables or `:error, reason`;
  - that clause contains no assertion, `flunk`, `raise`, `reraise`,
    `throw`, `exit` or `send`.

  ## Not flagged

  - Clauses that name the exception (`rescue e in [ArgumentError]`,
    `rescue ArgumentError`).
  - Clauses that assert on the exception, re-raise it, or send it to a
    process.
  - `catch :exit, _` and `catch :throw, _`, and the one-argument `catch`
    form, which catches throws only.
  - A `try` whose value is bound, matched or passed on
    (`result = try do ... end`): the clause's value reaches a later
    assertion.
  - A `try` around standard-library calls only (`File.rm!/1`,
    `GenServer.stop/1`), and any `try` inside `on_exit`.
  - `assert_raise`, `catch_error` and the other ExUnit forms.
  """

  use CredenceRules.Rule

  @supersedes [:rescue_catch_all]

  alias CredenceRules.TestModule

  @severity :high
  @confidence :high

  @hint """
  Remove the `try` and let the exception fail the test. When the raise
  is the expected behaviour, use `assert_raise Module, fn -> ... end`;
  when only one exception is acceptable, rescue that module by name and
  assert on it.
  """

  @carve_outs [
    "The `try` body is best-effort teardown reached through an application helper"
  ]

  @do_not "Do not bind the `try` to an unused variable or move it into a helper outside the `test` block: a crash in the code under test still passes."

  @signals [:raise, :reraise, :throw, :exit, :send]

  @impl true
  def priority, do: 357

  @impl true
  def check(ast, opts) do
    for test <- TestModule.tests(ast, opts),
        {:try, _, [blocks]} <- discarded_tries(test.body),
        under_test?(blocks),
        clause <- swallowing_clauses(blocks) do
      build_issue(clause, test.name)
    end
  end

  # The `try` expressions whose value nothing reads: the statements of
  # the test body, and the non-final statements of every nested block.
  defp discarded_tries(body) do
    {_ast, nested} =
      Macro.prewalk(body, [], fn
        {:on_exit, _, _}, acc -> {nil, acc}
        {:__block__, _, [_ | _] = statements} = node, acc -> {node, Enum.drop(statements, -1) ++ acc}
        node, acc -> {node, acc}
      end)

    (statements(body) ++ nested)
    |> Enum.filter(&match?({:try, _, [blocks]} when is_list(blocks), &1))
    |> Enum.uniq()
  end

  defp statements({:__block__, _, statements}), do: statements
  defp statements(expression), do: [expression]

  defp under_test?(blocks) do
    body = Keyword.get(blocks, :do)

    TestModule.asserts?(body) or TestModule.calls_application?(body)
  end

  defp swallowing_clauses(blocks) do
    rescues =
      for {:->, _, [[pattern], _]} = clause <- clauses(blocks, :rescue), variable?(pattern), do: clause

    catches =
      for {:->, _, [[kind, reason], _]} = clause <- clauses(blocks, :catch),
          kind == :error or variable?(kind),
          variable?(reason),
          do: clause

    Enum.reject(rescues ++ catches, fn {:->, _, [_patterns, body]} -> signals?(body) end)
  end

  defp clauses(blocks, key) do
    case Keyword.get(blocks, key) do
      clauses when is_list(clauses) -> clauses
      _ -> []
    end
  end

  defp variable?({name, _, context}) when is_atom(name) and is_atom(context), do: true
  defp variable?(_pattern), do: false

  defp signals?(body) do
    body
    |> TestModule.calls()
    |> Enum.any?(&(&1.kind == :assertion or &1.name in @signals))
  end

  defp build_issue({:->, meta, [patterns, body]}, test_name) do
    pattern = Enum.map_join(patterns, ", ", &Macro.to_string/1)

    %Issue{
      rule: :rescue_swallow_in_test,
      message:
        "Test #{inspect(test_name)} catches `#{pattern}` and returns " <>
          "`#{Macro.to_string(body)}`: a crash or a failed assertion inside the `try` " <>
          "passes the test. Let the exception propagate, or use `assert_raise` for " <>
          "the exception the test expects.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
