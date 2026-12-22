defmodule CredenceRules.Pattern.ProcessSleepInTestTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.ProcessSleepInTest

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    ProcessSleepInTest.check(ast, source: source)
  end

  describe "check/2 — flagged" do
    test "flags Process.sleep in `use ExUnit.Case` modules" do
      source = ~S"""
      defmodule MyApp.WorkerTest do
        use ExUnit.Case

        test "does the thing" do
          Process.sleep(200)
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :process_sleep_in_test
      assert issue.message =~ "real signal"
    end

    test "flags Process.sleep in `use ExUnit.CaseTemplate` modules" do
      source = ~S"""
      defmodule MyApp.WorkerCase do
        use ExUnit.CaseTemplate

        using do
          quote do
            def wait do
              Process.sleep(50)
            end
          end
        end
      end
      """

      assert [_] = analyze(source)
    end

    test "flags multiple sleeps and reports each line" do
      source = ~S"""
      defmodule MyApp.WorkerTest do
        use ExUnit.Case, async: true

        test "step 1" do
          Process.sleep(100)
          Process.sleep(200)
        end
      end
      """

      assert [a, b] = analyze(source)
      assert a.meta.line < b.meta.line
    end
  end

  describe "check/2 — not flagged" do
    test "ignores Process.sleep in plain library modules" do
      source = ~S"""
      defmodule MyApp.Backoff do
        def retry(n) do
          Process.sleep(:timer.seconds(n))
        end
      end
      """

      assert [] = analyze(source)
    end

    test "ignores test files with no sleeps" do
      source = ~S"""
      defmodule MyApp.WorkerTest do
        use ExUnit.Case
        test "does the thing", do: assert :ok == :ok
      end
      """

      assert [] = analyze(source)
    end
  end

  describe "check/2 — simulated slow work" do
    test "ignores a sleep inside an anonymous function handed to the code under test" do
      source = ~S"""
      defmodule MyApp.CacheTest do
        use ExUnit.Case

        test "serves the stale value" do
          fun = fn ->
            Process.sleep(100)
            :fresh
          end

          assert Cache.fetch(:key, fun) == :stale
          assert Highlight.run(fn -> Process.sleep(100) end, timeout: 0) == :fallback
          Task.start(fn -> Process.sleep(@timeout) end)
        end
      end
      """

      assert analyze(source) == []
    end

    test "flags a sleep inside a function that a wrapper runs in place" do
      source = ~S"""
      defmodule MyApp.WorkerTest do
        use ExUnit.Case

        test "logs" do
          capture_log(fn ->
            Worker.enqueue(:work)
            Process.sleep(200)
          end)

          Enum.each(1..3, fn _ -> Process.sleep(10) end)
          :timer.tc(fn -> Process.sleep(10) end)
        end
      end
      """

      assert [%{meta: %{line: 7}}, %{meta: %{line: 10}}, %{meta: %{line: 11}}] = analyze(source)
    end

    test "ignores `Process.sleep(:infinity)`" do
      source = ~S"""
      defmodule MyApp.WorkerTest do
        use ExUnit.Case

        test "parks" do
          Process.sleep(:infinity)
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores a fake module defined in the test file" do
      source = ~S"""
      defmodule MyApp.ResolverTest do
        use ExUnit.Case

        defmodule SlowResolver do
          def getaddrs(_host, _family) do
            Process.sleep(100)
            {:ok, []}
          end
        end

        test "times out" do
          Process.sleep(20)
        end
      end
      """

      assert [%{meta: %{line: 12}}] = analyze(source)
    end
  end

  describe "check/2 — polling helpers" do
    test "ignores the back-off of a function that calls itself" do
      source = ~S"""
      defmodule MyApp.WorkerTest do
        use ExUnit.Case

        defp wait_until(fun, attempts) do
          cond do
            fun.() ->
              :ok

            attempts == 0 ->
              flunk("condition never held")

            true ->
              Process.sleep(5)
              wait_until(fun, attempts - 1)
          end
        end
      end
      """

      assert analyze(source) == []
    end

    test "flags a sleep in a helper that does not call itself" do
      source = ~S"""
      defmodule MyApp.WorkerTest do
        use ExUnit.Case

        defp settle do
          Process.sleep(50)
        end
      end
      """

      assert [%{meta: %{line: 5}}] = analyze(source)
    end
  end
end
