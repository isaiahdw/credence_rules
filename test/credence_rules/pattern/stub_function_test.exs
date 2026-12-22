defmodule CredenceRules.Pattern.StubFunctionTest do
  use ExUnit.Case, async: true

  alias CredenceRules.TestSupport.AnalyserFindings
  alias CredenceRules.Pattern.StubFunction

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    StubFunction.check(ast, Keyword.put(opts, :source, source))
  end

  describe "check/2 — flagged raise" do
    test "flags a body that raises not implemented" do
      source = ~S"""
      def export(report) do
        raise "not implemented"
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :stub_function
      assert issue.meta.line == 1
      assert issue.message =~ "def export"
      assert issue.message =~ "only raises"
    end

    test "flags the message variants" do
      for message <- [
            "Not implemented yet",
            "TODO",
            "TODO: write this",
            "unimplemented",
            "not yet implemented"
          ] do
        assert [_] = analyze(~s|defp run(_job), do: raise "#{message}"|), message
      end
    end

    test "flags raise RuntimeError with such a message" do
      source = ~S"""
      def a(_), do: raise(RuntimeError, "not implemented")
      def b(_), do: raise(RuntimeError, message: "TODO")
      """

      assert [%{meta: %{line: 1}}, %{meta: %{line: 2}}] = analyze(source)
    end
  end

  describe "check/2 — flagged placeholder" do
    test "flags a literal body under a TODO comment" do
      source = ~S"""
      # TODO: implement
      def sync(_account), do: :ok
      """

      assert [issue] = analyze(source)
      assert issue.meta.line == 2
      assert issue.message =~ "only returns `:ok`"
    end

    test "flags a marker comment inside the body" do
      source = ~S"""
      def permissions(_user) do
        # placeholder
        {:ok, []}
      end
      """

      assert [%{meta: %{line: 1}, message: message}] = analyze(source)
      assert message =~ "{:ok, []}"
    end

    test "flags a marker comment after the value and on the def line" do
      source = ~S"""
      def a(_) do
        nil
        # FIXME
      end

      def b(_), do: [] # stub

      def c(_) do # not implemented yet
        %{}
      end
      """

      assert [%{meta: %{line: 1}}, %{meta: %{line: 6}}, %{meta: %{line: 8}}] = analyze(source)
    end

    test "flags a marker anywhere in the comment block above" do
      source = ~S"""
      # TODO: implement this once the API exists.
      # Returns the synced records.
      defp sync(_account) do
        {:ok, nil}
      end
      """

      assert [%{meta: %{line: 3}}] = analyze(source)
    end

    test "flags each placeholder value" do
      for value <- [":ok", "nil", "[]", "%{}", "{:ok, %{}}", ~S({:ok, "none"})] do
        assert [_] = analyze("# stub\ndef run(_job), do: #{value}"), value
      end
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.Sync do
        @moduledoc "Account sync."

        # TODO: implement
        def sync(_account), do: :ok

        def export(_report) do
          raise "not implemented"
        end
      end
      """

      assert [
               %{line: 5, severity: :medium, confidence: :medium},
               %{line: 7, severity: :medium, confidence: :medium}
             ] = AnalyserFindings.for_rule(source, :stub_function)
    end
  end

  describe "check/2 — not flagged" do
    test "ignores a literal body without a marker comment" do
      source = ~S"""
      @impl true
      def terminate(_reason, _state), do: :ok

      # Nothing to release.
      def handle_info(_message, state) do
        {:ok, nil}
      end
      """

      assert analyze(source) == []
    end

    test "ignores comments that mention implementations" do
      source = ~S"""
      # Default implementation: adapters override it.
      def init(_opts), do: :ok

      # Implements the Access behaviour.
      def pop(_data, _key), do: nil
      """

      assert analyze(source) == []
    end

    test "ignores a marker separated from the def" do
      source = ~S"""
      # TODO: implement

      def a(_), do: :ok

      # stub
      @impl true
      def b(_), do: :ok
      """

      assert analyze(source) == []
    end

    test "ignores a marker that belongs to the next function" do
      source = ~S"""
      def a(_), do: :ok
      # TODO: make b faster
      def b(x) do
        work(x)
      end
      """

      assert analyze(source) == []
    end

    test "ignores a marked body that computes something" do
      source = ~S"""
      # TODO: cache this
      def a(x), do: {:ok, load(x)}

      # placeholder
      def b(x) do
        log(x)
        :ok
      end

      # stub
      def c(_), do: :error
      """

      assert analyze(source) == []
    end

    test "ignores raises that are not stubs" do
      source = ~S"""
      def a(_), do: raise "unsupported adapter"
      def b(x), do: raise "#{x} is not implemented"
      def c(_), do: raise(ArgumentError, "not implemented")
      def d(_), do: raise NotImplementedError
      """

      assert analyze(source) == []
    end

    test "ignores a raise next to other work" do
      source = ~S"""
      def a(x) do
        log(x)
        raise "not implemented"
      end
      """

      assert analyze(source) == []
    end

    test "ignores a function with a rescue block" do
      source = ~S"""
      # TODO
      def a(_) do
        :ok
      rescue
        _ -> :error
      end
      """

      assert analyze(source) == []
    end

    test "ignores files under test" do
      source = ~S"""
      # stub
      def get(_url), do: {:ok, %{}}

      def post(_url), do: raise "not implemented"
      """

      assert analyze(source, source_path: "test/support/fake_http.ex") == []
      assert [_, _] = analyze(source, source_path: "lib/my_app/http.ex")
    end
  end

  describe "check/2 — protocol fallbacks" do
    test "ignores a raise in a `for: Any` implementation" do
      source = ~S"""
      defimpl MyApp.Stale, for: Any do
        defmacro __deriving__(module, _options), do: derive(module)

        def etag(_), do: raise("not implemented")
        def last_modified(_), do: raise("not implemented")
      end
      """

      assert analyze(source) == []
    end

    test "flags a raise in an implementation for a named type" do
      source = ~S"""
      defimpl MyApp.Stale, for: MyApp.Post do
        def etag(_), do: raise("not implemented")
      end
      """

      assert [%{meta: %{line: 2}}] = analyze(source)
    end

    test "flags a marked placeholder in a `for: Any` implementation" do
      source = ~S"""
      defimpl MyApp.Stale, for: Any do
        # TODO: implement
        def etag(_), do: nil
      end
      """

      assert [%{meta: %{line: 3}}] = analyze(source)
    end
  end

  describe "check/2 — removal notes" do
    test "ignores a TODO that schedules the function's removal" do
      source = ~S"""
      # TODO: Remove when all customers are migrated
      def checkout(_organization, _data) do
        {:ok, %{}}
      end

      # FIXME delete after the rollout
      def legacy(_id), do: :ok
      """

      assert analyze(source) == []
    end

    test "flags a TODO that asks for the implementation" do
      source = ~S"""
      # TODO: write the checkout
      def checkout(_organization, _data) do
        {:ok, %{}}
      end
      """

      assert [%{meta: %{line: 2}}] = analyze(source)
    end
  end
end
