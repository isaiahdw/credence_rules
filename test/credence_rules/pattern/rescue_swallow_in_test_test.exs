defmodule CredenceRules.Pattern.RescueSwallowInTestTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.RescueSwallowInTest
  alias CredenceRules.TestSupport.AnalyserFindings

  @path "test/my_app/importer_test.exs"

  defp analyze(source) do
    source |> Code.string_to_quoted!() |> RescueSwallowInTest.check(source_path: @path)
  end

  describe "check/2 — flagged" do
    test "flags `rescue _ -> :ok` around an assertion" do
      source = ~S"""
      test "imports the file" do
        try do
          assert {:ok, _} = Importer.run("a.csv")
        rescue
          _ -> :ok
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :rescue_swallow_in_test
      assert issue.meta.line == 5
      assert issue.message =~ ~s(Test "imports the file" catches `_` and returns `:ok`)
    end

    test "flags a bare variable clause around a call to the code under test" do
      source = ~S"""
      test "does not crash on nil" do
        try do
          Parser.parse(nil)
        rescue
          error -> nil
        end
      end
      """

      assert [%{meta: %{line: 5}}] = analyze(source)
    end

    test "flags a clause that only logs the exception" do
      source = ~S"""
      test "imports the file" do
        try do
          assert Importer.run("a.csv") == :ok
        rescue
          e -> IO.inspect(e, label: "import failed")
        end
      end
      """

      assert [%{meta: %{line: 5}}] = analyze(source)
    end

    test "flags `catch kind, reason` and `catch :error, reason`" do
      source = ~S"""
      test "survives a bad row" do
        try do
          Importer.import_row(:bad)
        catch
          _kind, _reason -> :ok
        end

        try do
          Importer.import_row(:worse)
        catch
          :error, _ -> :ok
        end

        assert Importer.count() == 0
      end
      """

      assert [%{meta: %{line: 5}}, %{meta: %{line: 11}}] = analyze(source)
    end

    test "flags a discarded try inside a nested block" do
      source = ~S"""
      test "imports every file" do
        for path <- ["a.csv", "b.csv"] do
          try do
            assert {:ok, _} = Importer.run(path)
          rescue
            _ -> :skipped
          end

          :ok
        end
      end
      """

      assert [%{meta: %{line: 6}}] = analyze(source)
    end

    test "reports the catch-all clause and leaves the specific one" do
      source = ~S"""
      test "imports the file" do
        try do
          assert {:ok, _} = Importer.run("a.csv")
        rescue
          e in [File.Error] -> assert e.reason == :enoent
          _ -> :ok
        end
      end
      """

      assert [%{meta: %{line: 6}}] = analyze(source)
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.ImporterTest do
        use MyApp.DataCase

        test "imports the file" do
          try do
            assert {:ok, _} = Importer.run("a.csv")
          rescue
            _ -> :ok
          end
        end
      end
      """

      assert [%{line: 8, severity: :high, confidence: :high}] =
               AnalyserFindings.for_rule(source, :rescue_swallow_in_test, source_path: @path)
    end
  end

  describe "check/2 — not flagged" do
    test "ignores a clause that names the exception" do
      source = ~S"""
      test "rejects nil" do
        try do
          Parser.parse(nil)
        rescue
          ArgumentError -> :ok
        end

        try do
          Parser.parse(:atom)
        rescue
          _e in [ArgumentError, FunctionClauseError] -> :ok
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores a clause that asserts, flunks or re-raises" do
      source = ~S"""
      test "rejects nil" do
        try do
          Parser.parse(nil)
        rescue
          e -> assert Exception.message(e) =~ "nil"
        end

        try do
          Parser.parse(:atom)
        rescue
          e -> flunk("unexpected: #{inspect(e)}")
        end

        try do
          Parser.parse("")
        rescue
          e -> reraise e, __STACKTRACE__
        end

        try do
          Parser.parse([])
        catch
          kind, reason -> :erlang.raise(kind, reason, __STACKTRACE__)
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores a clause that sends the exception to the test process" do
      source = ~S"""
      test "rejects nil" do
        try do
          Parser.parse(nil)
        rescue
          e -> send(self(), {:raised, e})
        end

        assert_received {:raised, %ArgumentError{}}
      end
      """

      assert analyze(source) == []
    end

    test "ignores a try whose value is read" do
      source = ~S"""
      test "rejects nil" do
        result =
          try do
            Parser.parse(nil)
          rescue
            _ -> :raised
          end

        assert result == :raised

        assert :raised ==
                 (try do
                    Parser.parse(:atom)
                  rescue
                    _ -> :raised
                  end)
      end
      """

      assert analyze(source) == []
    end

    test "ignores a try that is the value of a nested block" do
      source = ~S"""
      test "collects the failures" do
        results =
          for input <- [nil, :atom] do
            log(input)

            try do
              Parser.parse(input)
            rescue
              _ -> :raised
            end
          end

        assert results == [:raised, :raised]
      end
      """

      assert analyze(source) == []
    end

    test "ignores exit and throw clauses and the one-argument catch" do
      source = ~S"""
      test "stops the worker" do
        try do
          Worker.stop(:name)
        catch
          :exit, _ -> :ok
        end

        try do
          Worker.walk(:tree)
        catch
          :throw, _ -> :ok
        end

        try do
          Worker.walk(:other)
        catch
          _thrown -> :ok
        end

        refute Worker.alive?(:name)
      end
      """

      assert analyze(source) == []
    end

    test "ignores teardown around standard-library calls and inside on_exit" do
      source = ~S"""
      test "writes the report" do
        on_exit(fn ->
          try do
            Reports.delete_all()
          rescue
            _ -> :ok
          end

          :ok
        end)

        assert Reports.write("out.txt") == :ok

        try do
          File.rm!("out.txt")
        rescue
          _ -> :ok
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores assert_raise and try/after" do
      source = ~S"""
      test "rejects nil" do
        assert_raise ArgumentError, fn -> Parser.parse(nil) end

        try do
          assert Parser.parse("1") == 1
        after
          Parser.reset()
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores a try outside a test block" do
      source = ~S"""
      defp safe_parse(input) do
        try do
          Parser.parse(input)
        rescue
          _ -> :ok
        end

        :done
      end
      """

      assert analyze(source) == []
    end

    test "ignores files that are not test code" do
      source = ~S"""
      test "imports the file" do
        try do
          assert {:ok, _} = Importer.run("a.csv")
        rescue
          _ -> :ok
        end
      end
      """

      ast = Code.string_to_quoted!(source)

      assert RescueSwallowInTest.check(ast, source_path: "lib/my_dsl/examples.ex") == []
    end
  end
end
