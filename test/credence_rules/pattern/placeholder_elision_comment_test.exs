defmodule CredenceRules.Pattern.PlaceholderElisionCommentTest do
  use ExUnit.Case, async: true

  alias CredenceRules.TestSupport.AnalyserFindings
  alias CredenceRules.Pattern.PlaceholderElisionComment

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    PlaceholderElisionComment.check(ast, source: source)
  end

  defp flagged?(comment), do: analyze("# #{comment}\nx = 1") != []

  describe "check/2 — flagged" do
    test "flags `# ... rest of the code`" do
      source = ~S"""
      def handle_event("save", params, socket) do
        # ... rest of the code
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :placeholder_elision_comment
      assert issue.meta.line == 2
      assert issue.message =~ "rest of the code"
    end

    test "flags the rest-of phrases" do
      for comment <- [
            "rest of implementation here",
            "Rest of the code remains the same",
            "... rest of the module unchanged ...",
            "rest of your logic goes here",
            "(rest of the functions)",
            "… rest of the file"
          ] do
        assert flagged?(comment), comment
      end
    end

    test "flags the existing-code phrases" do
      for comment <- [
            "existing code unchanged",
            "... existing code ...",
            "... (remaining functions)",
            "Previous implementation remains unchanged",
            "other clauses as before",
            "[original tests here]"
          ] do
        assert flagged?(comment), comment
      end
    end

    test "flags `(same as before)`" do
      assert flagged?("(same as before)")
      assert flagged?("... same as before ...")
    end

    test "flags `for brevity` phrases anywhere in the comment" do
      assert flagged?("omitted for brevity")
      assert flagged?("remaining clauses omitted for brevity")
      assert flagged?("Error handling elided for brevity.")
    end

    test "flags a trailing comment" do
      assert [%{meta: %{line: 1}}] = analyze("x = compute() # ... rest of the logic")
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.Orders do
        @moduledoc "Order handling."

        def total(order) do
          # ... existing code ...
          order.total
        end
      end
      """

      assert [%{line: 5, severity: :high, confidence: :medium}] =
               AnalyserFindings.for_rule(source, :placeholder_elision_comment)
    end
  end

  describe "check/2 — not flagged" do
    test "ignores sentences that use the same words" do
      for comment <- [
            "The rest of the code path assumes a sorted list",
            "rest of the code assumes the lock is held",
            "Reuse the rest of the list as the tail",
            "existing code paths rely on this ordering",
            "Other clauses handle the binary case",
            "Keep the remaining fields as they are",
            "same as before, but with the cache disabled",
            "Same as above",
            "the previous implementation leaked the socket"
          ] do
        refute flagged?(comment), comment
      end
    end

    test "ignores an ellipsis that is not a placeholder phrase" do
      for comment <- ["...", "=> [1, 2, ...]", "wait for the reply...", "... and so on"] do
        refute flagged?(comment), comment
      end
    end

    test "ignores work markers" do
      refute flagged?("TODO: implement")
      refute flagged?("FIXME rest of this is slow")
    end

    test "ignores the phrases inside strings and docs" do
      source = ~S'''
      defmodule M do
        @doc """
        # ... rest of the code
        """
        def a, do: "# omitted for brevity"
      end
      '''

      assert analyze(source) == []
    end
  end
end
