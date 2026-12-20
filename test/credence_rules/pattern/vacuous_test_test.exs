defmodule CredenceRules.Pattern.VacuousTestTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.NoTestWithoutAssertion
  alias CredenceRules.Pattern.VacuousTest
  alias CredenceRules.TestSupport.AnalyserFindings

  @path "test/my_app/calculator_test.exs"

  defp analyze(source) do
    source |> Code.string_to_quoted!() |> VacuousTest.check(source_path: @path)
  end

  defp in_test(body), do: analyze("test \"subject\" do\n#{body}\nend")

  describe "check/2 — flagged" do
    test "flags arithmetic on literals" do
      source = ~S"""
      test "adds" do
        assert 1 + 1 == 2
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :vacuous_test
      assert issue.meta.line == 1
      assert issue.message =~ ~s(Test "adds" calls no application code)
    end

    test "flags standard-library calls on locally built values" do
      body = ~S"""
      attrs = %{name: "Ada", roles: [:admin]}
      names = attrs |> Map.get(:name) |> String.split(" ")
      assert names == ["Ada"]
      assert length(attrs.roles) == 1
      refute Enum.member?(attrs.roles, :guest)
      """

      assert [_issue] = in_test(body)
    end

    test "flags control flow, anonymous functions, sigils and interpolation" do
      body = ~S"""
      double = fn x -> x * 2 end
      label = "#{double.(2)} items"

      result =
        case Integer.parse("4") do
          {n, ""} -> n
          :error -> 0
        end

      assert label =~ ~r/^4/
      assert Enum.map([1, 2], &(&1 + result)) == [5, 6]
      """

      assert [_issue] = in_test(body)
    end

    test "flags assert_raise around a standard-library call" do
      body = ~S"""
      assert_raise ArgumentError, fn -> String.to_integer("x") end
      """

      assert [_issue] = in_test(body)
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.CalculatorTest do
        use ExUnit.Case, async: true

        test "adds" do
          assert 1 + 1 == 2
        end
      end
      """

      assert [%{line: 4, severity: :medium, confidence: :medium}] =
               AnalyserFindings.for_rule(source, :vacuous_test, source_path: @path)
    end
  end

  describe "check/2 — not flagged" do
    test "ignores a remote call to a module outside the standard library" do
      assert in_test("assert Calculator.add(1, 1) == 2") == []
      assert in_test("assert MyApp.Calculator.add(1, 1) == 2") == []
      assert in_test("assert Enum.map([1], &Calculator.double/1) == [2]") == []
    end

    test "ignores a call to a local or imported helper" do
      assert in_test("assert add(1, 1) == 2") == []
      assert in_test("assert Enum.map([1], &double/1) == [2]") == []
      assert in_test("assert ~MONEY[1.00] == 100") == []
      assert in_test("assert 1 |> double() == 2") == []
    end

    test "ignores a test that takes the context" do
      source = ~S"""
      test "has a user", %{user: user} do
        assert user.name == "Ada"
      end

      test "has a context", context do
        assert Map.has_key?(context, :user)
      end
      """

      assert analyze(source) == []
    end

    test "ignores module references" do
      assert in_test("assert %User{}.name == nil") == []
      assert in_test("assert function_exported?(Calculator, :add, 2)") == []
      assert in_test("assert __MODULE__.add(1, 1) == 2") == []
      assert in_test("assert @fixture == %{}") == []
      assert in_test("assert Code.ensure_loaded?(Calculator)") == []
    end

    test "ignores Erlang modules and computed targets" do
      assert in_test("assert :calculator.add(1, 1) == 2") == []
      assert in_test("mod = String\nassert mod.upcase(\"a\") == \"A\"") == []
    end

    test "ignores process and message machinery" do
      assert in_test("send(self(), :ping)\nassert_received :ping") == []
      assert in_test("pid = spawn(fn -> :ok end)\nassert is_pid(pid)") == []
      assert in_test("assert self() == self()") == []
      assert in_test("assert Process.alive?(Process.whereis(:worker))") == []
      assert in_test("assert apply(Enum, :count, [[1]]) == 1") == []
    end

    test "ignores standard-library modules outside the data set" do
      assert in_test("assert File.exists?(\"mix.exs\")") == []
      assert in_test("assert System.get_env(\"HOME\") != nil") == []
      assert in_test("assert Application.get_env(:my_app, :key) == 1") == []
    end

    test "ignores quoted code" do
      assert in_test("ast = quote do: 1 + 1\nassert Macro.to_string(ast) == \"1 + 1\"") == []
      assert in_test("assert {:+, _, [1, 1]} = quote(do: 1 + 1)") == []
    end

    test "leaves a test with no assertion to no_test_without_assertion" do
      source = ~S"""
      defmodule MyApp.CalculatorTest do
        use ExUnit.Case

        test "adds" do
          1 + 1
        end
      end
      """

      ast = Code.string_to_quoted!(source)

      assert VacuousTest.check(ast, source_path: @path) == []
      assert [%{rule: :no_test_without_assertion}] = NoTestWithoutAssertion.check(ast, [])
    end

    test "leaves assertions on literals to no_trivially_truthy_assertion" do
      assert in_test("assert true") == []
      assert in_test("x = 1 + 1\nassert :ok") == []
    end

    test "ignores files that are not test code" do
      ast = Code.string_to_quoted!("test \"adds\" do\n  assert 1 + 1 == 2\nend")

      assert VacuousTest.check(ast, source_path: "lib/my_dsl/examples.ex") == []
    end
  end
end
