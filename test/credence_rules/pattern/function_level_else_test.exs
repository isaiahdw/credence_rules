defmodule CredenceRules.Pattern.FunctionLevelElseTest do
  use ExUnit.Case, async: true

  alias CredenceRules.TestSupport.AnalyserFindings
  alias CredenceRules.Pattern.FunctionLevelElse

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    FunctionLevelElse.check(ast, [])
  end

  describe "check/2 — flagged" do
    test "flags a def with an else block and no rescue or catch" do
      source = ~S"""
      def fetch_user(id) do
        Accounts.get(id)
      else
        {:error, reason} -> {:error, reason}
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :function_level_else
      assert issue.meta.line == 1
      assert issue.message =~ "def fetch_user"
    end

    test "flags a defp" do
      source = ~S"""
      defp load(path) do
        File.read(path)
      else
        _ -> :error
      end
      """

      assert [%{meta: %{line: 1}, message: message}] = analyze(source)
      assert message =~ "defp load"
    end

    test "flags an else block next to an after block" do
      source = ~S"""
      def run(job) do
        perform(job)
      else
        {:error, _} = error -> error
      after
        release(job)
      end
      """

      assert [%{meta: %{line: 1}}] = analyze(source)
    end

    test "flags each clause of a guarded function" do
      source = ~S"""
      defmodule M do
        def run(x) when is_integer(x) do
          step(x)
        else
          :error -> nil
        end

        def run(x) do
          other(x)
        else
          :error -> nil
        end
      end
      """

      assert [%{meta: %{line: 2}}, %{meta: %{line: 8}}] = analyze(source)
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.Accounts do
        @moduledoc "Account lookups."

        def fetch_user(id) do
          Repo.fetch(User, id)
        else
          {:error, reason} -> {:error, reason}
        end
      end
      """

      assert [%{line: 4, severity: :high, confidence: :high}] =
               AnalyserFindings.for_rule(source, :function_level_else)
    end
  end

  describe "check/2 — not flagged" do
    test "ignores else next to rescue" do
      source = ~S"""
      def run(job) do
        perform(job)
      rescue
        e in RuntimeError -> {:error, e}
      else
        value -> {:ok, value}
      end
      """

      assert analyze(source) == []
    end

    test "ignores else next to catch" do
      source = ~S"""
      def run(job) do
        perform(job)
      catch
        :exit, reason -> {:error, reason}
      else
        value -> {:ok, value}
      end
      """

      assert analyze(source) == []
    end

    test "ignores the else of a with, an if and a try in the body" do
      source = ~S"""
      def run(job) do
        with {:ok, a} <- step(job) do
          if a, do: 1, else: 2
        else
          _ -> try do
            other()
          rescue
            _ -> 1
          else
            v -> v
          end
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores a plain function" do
      assert analyze("def run(job), do: perform(job)") == []
    end

    test "ignores a macro" do
      source = ~S"""
      defmacro run(job) do
        job
      else
        _ -> nil
      end
      """

      assert analyze(source) == []
    end
  end
end
