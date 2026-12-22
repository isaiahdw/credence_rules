defmodule CredenceRules.Pattern.ConditionalAssertionTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.ConditionalAssertion
  alias CredenceRules.TestSupport.AnalyserFindings

  @path "test/my_app/importer_test.exs"

  defp analyze(source) do
    source |> Code.string_to_quoted!() |> ConditionalAssertion.check(source_path: @path)
  end

  defp in_test(body), do: analyze("test \"subject\" do\n#{body}\nend")

  describe "check/2 — flagged disjunctions" do
    test "flags `assert` on comparisons joined by `or`" do
      source = ~S"""
      test "imports the file" do
        {status, count} = Importer.run("a.csv")
        assert status == :ok or count == 0
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :conditional_assertion
      assert issue.meta.line == 3
      assert issue.message =~ "`assert` on comparisons joined by `or`"
      assert issue.message =~ "only one of them holds"
    end

    test "flags `||`, mixed operators and longer chains" do
      assert [_] = in_test("assert a == 1 || b == 2")
      assert [_] = in_test("assert a > 1 or b =~ \"x\"")
      assert [_] = in_test("assert a == 1 or b == 2 or c != 3")
      assert [_] = in_test("assert a == 1 or b == 2, \"one of them\"")
    end

    test "flags comparisons of one value against different operators" do
      assert [_] = in_test("assert log =~ \"retry\" or log =~ \"revert\"")
      assert [_] = in_test("assert count == 0 or count > 10")
    end

    test "flags `refute` on comparisons joined by `and`" do
      assert [issue] = in_test("refute status == :error and count == 0")
      assert issue.message =~ "`refute` on comparisons joined by `and`"
      assert issue.message =~ "only one of them is false"
    end
  end

  describe "check/2 — flagged branches" do
    test "flags a case with an asserting clause and a silent clause" do
      source = ~S"""
      test "imports the file" do
        case Importer.run("a.csv") do
          {:ok, rows} -> assert length(rows) == 3
          {:error, _} -> :ok
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.line == 2
      assert issue.message =~ "This `case` asserts in one branch and does nothing in another"
    end

    test "flags an if without else on a value bound from the code under test" do
      body = ~S"""
      result = Importer.run("a.csv")

      if result.rows != [] do
        assert hd(result.rows).name == "Ada"
      end
      """

      assert [%{meta: %{line: 4}} = issue] = in_test(body)
      assert issue.message =~ "This `if` asserts"
    end

    test "follows a value through later bindings and asserted patterns" do
      body = ~S"""
      assert {:ok, report} = Reports.build(order)
      lines = report.lines

      if length(lines) > 0 do
        assert hd(lines).sku == "A1"
      else
        nil
      end
      """

      assert [%{meta: %{line: 5}}] = in_test(body)
    end

    test "flags unless and cond" do
      unless_body = ~S"""
      user = Accounts.get_user(1)

      unless is_nil(user) do
        assert user.name == "Ada"
      end
      """

      cond_body = ~S"""
      user = Accounts.get_user(1)

      cond do
        user.admin -> assert user.role == :admin
        true -> :ok
      end
      """

      assert [%{message: "This `unless`" <> _}] = in_test(unless_body)
      assert [%{message: "This `cond`" <> _}] = in_test(cond_body)
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.ImporterTest do
        use MyApp.DataCase

        test "imports the file" do
          case Importer.run("a.csv") do
            {:ok, rows} -> assert length(rows) == 3
            {:error, _} -> :ok
          end
        end
      end
      """

      assert [%{line: 5, severity: :medium, confidence: :medium}] =
               AnalyserFindings.for_rule(source, :conditional_assertion, source_path: @path)
    end
  end

  describe "check/2 — not flagged" do
    test "ignores membership" do
      assert in_test("assert status in [:ok, :noop]") == []
    end

    test "ignores type unions" do
      assert in_test("assert is_nil(name) or is_binary(name)") == []
      assert in_test("assert is_nil(name) or name == \"Ada\"") == []
    end

    test "ignores match? alternatives" do
      assert in_test("assert match?({:ok, _}, result) or match?({:error, :timeout}, result)") == []
    end

    test "ignores alternatives for one value" do
      assert in_test("assert status == :ok or status == :noop") == []
      assert in_test("assert :ok == status or status === :noop or status == :skipped") == []
    end

    test "ignores conjunctions under assert and disjunctions under refute" do
      assert in_test("assert status == :ok and count == 0") == []
      assert in_test("refute status == :error or count == 0") == []
    end

    test "ignores branches where every arm asserts, flunks or raises" do
      body = ~S"""
      case Importer.run("a.csv") do
        {:ok, rows} -> assert length(rows) == 3
        {:error, reason} -> assert reason == :enoent
      end

      case Importer.run("b.csv") do
        {:ok, rows} -> assert rows == []
        other -> flunk("unexpected #{inspect(other)}")
      end

      result = Importer.run("c.csv")

      if result.ok? do
        assert result.rows == []
      else
        raise "import failed"
      end
      """

      assert in_test(body) == []
    end

    test "ignores a branch whose other arm does work" do
      body = ~S"""
      result = Importer.run("a.csv")

      if result.rows == [] do
        assert result.empty?
      else
        Importer.rollback(result)
      end
      """

      assert in_test(body) == []
    end

    test "ignores conditions on the environment" do
      body = ~S"""
      rows = Importer.run("a.csv")

      if System.get_env("CI") do
        assert rows == []
      end

      if Version.match?(System.version(), ">= 1.18.0") do
        assert rows == []
      end

      if windows?() do
        assert rows == []
      end

      if function_exported?(Importer, :stream, 1) do
        assert rows == []
      end

      if @strict do
        assert rows == []
      end
      """

      assert in_test(body) == []
    end

    test "ignores conditions on test data" do
      source = ~S"""
      test "imports the file", %{strict: strict} do
        rows = Importer.run("a.csv")

        if strict do
          assert rows == []
        end

        for {path, expected} <- [{"a.csv", 3}, {"b.csv", nil}] do
          if expected do
            assert length(Importer.run(path)) == expected
          end
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores a branch with no assertion" do
      body = ~S"""
      rows =
        case Importer.run("a.csv") do
          {:ok, rows} -> rows
          {:error, _} -> nil
        end

      assert rows == []
      """

      assert in_test(body) == []
    end

    test "ignores code outside a test block" do
      source = ~S"""
      defp check(status, count) do
        assert status == :ok or count == 0
      end
      """

      assert analyze(source) == []
    end
  end
end
