defmodule CredenceRules.Pattern.FailureAsSuccessTest do
  use ExUnit.Case, async: true

  alias CredenceRules.TestSupport.AnalyserFindings
  alias CredenceRules.Pattern.{FailureAsSuccess, FalseSuccessError}

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    FailureAsSuccess.check(ast, opts)
  end

  defp in_try(handlers) do
    """
    def run(job) do
      try do
        perform(job)
    #{handlers}
      end
    end
    """
  end

  describe "check/2 — flagged" do
    test "flags a catch clause of one or two variables" do
      one = in_try("  catch\n    _ -> []")
      two = in_try("  catch\n    _kind, reason -> %{}")

      assert [%{meta: %{line: 5}}] = analyze(one)
      assert [%{meta: %{line: 5}, message: message}] = analyze(two)
      assert message =~ "catch _kind, reason -> %{}"
    end

    test "flags a function-level catch" do
      source = ~S"""
      defp close(port) do
        Port.close(port)
      catch
        _, _ -> :ok
      end
      """

      assert [%{meta: %{line: 4}}] = analyze(source)
    end

    test "flags each success value" do
      for value <- [":ok", "true", "[]", "%{}", "{:ok, nil}", "{:ok, :skipped}"] do
        assert [_] = analyze(in_try("  catch\n    _ -> #{value}")), value
      end
    end

    test "flags only the catch-all clause of several" do
      source = in_try("  catch\n    :exit, reason -> {:error, reason}\n    _, _ -> :ok")

      assert [%{meta: %{line: 6}}] = analyze(source)
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.Notifier do
        @moduledoc "Sends notifications."

        def notify(user) do
          Mailer.deliver(user)
        catch
          _kind, _reason -> :ok
        end
      end
      """

      assert [%{line: 7, severity: :medium, confidence: :medium}] =
               AnalyserFindings.for_rule(source, :failure_as_success)
    end
  end

  describe "check/2 — not flagged" do
    test "leaves rescue clauses to rescue_catch_all" do
      assert [] = analyze(in_try("  rescue\n    _ -> :ok"))
    end

    test "ignores a rescue that names the exception" do
      source = in_try("  rescue\n    ArgumentError -> :ok\n    e in [KeyError, RuntimeError] -> :ok")

      assert analyze(source) == []
    end

    test "ignores a catch that names the kind or the value" do
      source = in_try("  catch\n    :exit, _ -> :ok\n    :throw, :halt -> :ok\n    :done -> :ok")

      assert analyze(source) == []
    end

    test "ignores a guarded clause" do
      source = in_try("  catch\n    kind, _ when kind in [:exit, :throw] -> :ok")

      assert analyze(source) == []
    end

    test "ignores bodies that do not claim success" do
      for value <- ["nil", "false", ":error", "{:error, :failed}", "0"] do
        assert analyze(in_try("  catch\n    _ -> #{value}")) == [], value
      end
    end

    test "ignores bodies that do more than return the literal" do
      logged = in_try("  catch\n    _, e ->\n      Logger.error(inspect(e))\n      :ok")
      built = in_try("  catch\n    _, e -> {:ok, inspect(e)}")
      reraised = in_try("  catch\n    kind, e -> :erlang.raise(kind, e, __STACKTRACE__)")

      assert analyze(logged) == []
      assert analyze(built) == []
      assert analyze(reraised) == []
    end

    test "ignores the else and after blocks of a try" do
      source =
        in_try("  catch\n    :exit, reason -> {:error, reason}\n  else\n    _ -> :ok\n  after\n    :ok")

      assert analyze(source) == []
    end

    test "ignores files under test" do
      source = in_try("  catch\n    _, _ -> :ok")

      assert analyze(source, source_path: "test/my_app/job_test.exs") == []
      assert [_] = analyze(source, source_path: "lib/my_app/job.ex")
    end

    test "leaves case and with clauses to false_success_error" do
      source = ~S"""
      def check_lint(source) do
        case Lint.run(source) do
          {:ok, diagnostics} -> diagnostics
          {:error, _errors} -> []
        end
      end
      """

      {:ok, ast} = Code.string_to_quoted(source)

      assert analyze(source) == []
      assert [%{meta: %{line: 4}}] = FalseSuccessError.check(ast, [])
    end
  end
end
