defmodule Mix.Tasks.Credence.Check.AnalyserTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Credence.Check.Analyser

  describe "analyse_source/1" do
    test "returns an empty list for clean source" do
      source = """
      defmodule Clean do
        @moduledoc "I do nothing of consequence."
        def noop, do: :ok
      end
      """

      assert [] = Analyser.analyse_source(source)
    end

    test "surfaces an CredenceRules.Pattern.* finding with line metadata" do
      # `obvious_comment` is one of our advisory rules; it fires on
      # the `# Fetch the user` comment.
      source = """
      defmodule Smoke do
        def get_user(id) do
          # Fetch the user
          %{id: id}
        end
      end
      """

      issues = Analyser.analyse_source(source)
      obvious = Enum.find(issues, &(&1.rule == :obvious_comment))
      assert obvious, "expected an obvious_comment finding, got: #{inspect(issues)}"
      assert obvious.line == 3
      assert obvious.message =~ "# Fetch the user"
    end

    test "collapses multi-line messages to one line" do
      # Use a rule whose default message wraps. `binary_to_term_without_safe`
      # has a long advisory blurb — we expect single-line output.
      source = """
      defmodule Termy do
        def f(b), do: :erlang.binary_to_term(b)
      end
      """

      assert [%{rule: :binary_to_term_without_safe, message: message}] =
               Analyser.analyse_source(source)
               |> Enum.filter(&(&1.rule == :binary_to_term_without_safe))

      refute String.contains?(message, "\n")
    end

    test "returns syntax issues short-circuit (no pattern pass on broken source)" do
      # Unclosed `do` block — Sourceror reports a parse error and
      # `Credence.Syntax.analyze/2` surfaces it. Pattern phase is
      # skipped: every pattern rule assumes a parseable AST.
      source = "defmodule Broken do\n"

      issues = Analyser.analyse_source(source)
      assert Enum.any?(issues), "expected at least one syntax issue"
      refute Enum.any?(issues, &(&1.rule == :obvious_comment))
    end
  end

  describe "analyse_source/1 — inline # credence:<rule> suppression" do
    @nested "defmodule M do\n  def f(b), do: :erlang.binary_to_term(b)\nend\n"

    test "a reasoned trailing directive drops the finding" do
      source = """
      defmodule M do
        def f(b), do: :erlang.binary_to_term(b) # credence:binary_to_term_without_safe — input is trusted
      end
      """

      refute Enum.any?(Analyser.analyse_source(source), &(&1.rule == :binary_to_term_without_safe))
    end

    test "a reasoned directive on the line above drops the finding" do
      source = """
      defmodule M do
        # credence:binary_to_term_without_safe — input is trusted
        def f(b), do: :erlang.binary_to_term(b)
      end
      """

      refute Enum.any?(Analyser.analyse_source(source), &(&1.rule == :binary_to_term_without_safe))
    end

    test "a reasonless directive still suppresses but is itself reported as a boundary finding" do
      source = """
      defmodule M do
        def f(b), do: :erlang.binary_to_term(b) # credence:binary_to_term_without_safe
      end
      """

      issues = Analyser.analyse_source(source)
      refute Enum.any?(issues, &(&1.rule == :binary_to_term_without_safe))

      assert nag = Enum.find(issues, &(&1.rule == :credence_suppression_without_reason))
      assert nag.line == 2
      # Must clear the default --strict gate (severity:high AND confidence:high).
      assert nag.severity == :high
      assert nag.confidence == :high
    end

    test "a directive for a different rule leaves the finding in place" do
      source = """
      defmodule M do
        def f(b), do: :erlang.binary_to_term(b) # credence:nested_calls_should_pipe — wrong rule
      end
      """

      assert Enum.any?(Analyser.analyse_source(source), &(&1.rule == :binary_to_term_without_safe))
    end

    test "leaves an unannotated finding untouched" do
      assert Enum.any?(Analyser.analyse_source(@nested), &(&1.rule == :binary_to_term_without_safe))
    end
  end

  describe "analyse_source/1 — upstream equivalents" do
    defp rules_for(body) do
      """
      defmodule M do
        #{body}
      end
      """
      |> Analyser.analyse_source()
      |> Enum.map(& &1.rule)
    end

    for {ours, upstream, body} <- [
          {:enum_into_for_map_new, :prefer_map_new, "def f(xs), do: Enum.into(xs, %{})"},
          {:list_append_in_reduce, :no_list_append_in_reduce,
           "def f(xs), do: Enum.reduce(xs, [], fn x, acc -> acc ++ [x] end)"},
          {:string_concat_in_reduce, :no_string_concat_in_loop,
           ~S|def f(xs), do: Enum.reduce(xs, "", fn x, acc -> acc <> x end)|}
        ] do
      test "#{ours} yields to #{upstream} on the same line" do
        rules = rules_for(unquote(body))
        assert unquote(upstream) in rules
        refute unquote(ours) in rules
      end
    end

    test "a rule yields to an upstream finding on a later line of the same call" do
      body = """
      def f(xs) do
          Enum.reduce(xs, [], fn x, acc ->
            acc ++ [x]
          end)
        end
      """

      rules = rules_for(body)
      assert :no_list_append_in_reduce in rules
      refute :list_append_in_reduce in rules
    end

    test "a directive naming our rule covers the upstream finding that replaces it" do
      body = """
      # credence:enum_into_for_map_new — keyword input is converted on purpose
        def f(xs), do: Enum.into(xs, %{})
      """

      assert rules_for(body) == []
    end

    test "a rule still reports a shape its upstream equivalent does not match" do
      assert rules_for(~S|def f(xs), do: Enum.reduce(xs, "", fn x, acc -> x <> acc end)|) ==
               [:string_concat_in_reduce]

      assert rules_for("def f(xs), do: Enum.into(xs, %{}, fn u -> {u.id, u.name} end)") ==
               [:enum_into_for_map_new]
    end
  end

  describe "analyse_source/1 — superseded rules" do
    for {specific, general, body} <- [
          {:stub_function, :raise_without_module, ~S|def f(_x), do: raise("not implemented")|},
          {:dual_key_access, :non_assertive_map_access, ~S/def f(m), do: m[:email] || m["email"]/}
        ] do
      test "#{specific} replaces #{general} on the same line" do
        rules = rules_for(unquote(body))
        assert unquote(specific) in rules
        refute unquote(general) in rules
      end
    end

    test "the general rule still reports a line the specific one does not" do
      assert :raise_without_module in rules_for(~S|def f(x), do: raise("bad input: #{x}")|)
    end

    test "every superseding rule is at least as severe and as confident as the rules it replaces" do
      rank = %{low: 0, medium: 1, high: 2}

      for rule <- CredenceRules.rules(), general <- rule.supersedes() do
        specific = CredenceRules.rule_atom(rule)

        assert rank[CredenceRules.Finding.severity(specific)] >=
                 rank[CredenceRules.Finding.severity(general)]

        assert rank[CredenceRules.Finding.confidence(specific)] >=
                 rank[CredenceRules.Finding.confidence(general)]

        assert CredenceRules.advisory?(specific) == CredenceRules.advisory?(general) or
                 not CredenceRules.advisory?(specific)
      end
    end
  end

  describe "analyse_source/1 — rules that match literals" do
    # Sourceror wraps literals in `__block__`; these rules match bare
    # literals and keyword keys, so they depend on the analyser
    # unwrapping them.
    for {rule, body} <- [
          {:string_length_for_emptiness, "def f(s), do: String.length(s) == 0"},
          {:static_apply, "def f(x), do: apply(String, :upcase, [x])"},
          {:binary_to_term_without_safe, "def f(bin), do: :erlang.binary_to_term(bin)"},
          {:non_assertive_map_access, "def f(user), do: user[:email]"},
          {:dual_key_access, ~S{def f(m), do: m[:email] || m["email"]}},
          {:if_value_else_nil, "def f(user), do: if(user.name, do: user.name, else: nil)"}
        ] do
      test "#{rule} fires through the task's parse" do
        assert unquote(rule) in rules_for(unquote(body))
      end
    end
  end

  describe "analyse/1" do
    @tag :tmp_dir
    test "reads the file from disk and returns {path, issues, line_count}",
         %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "sample.ex")

      File.write!(path, """
      defmodule Smoke do
        def f(b), do: :erlang.binary_to_term(b)
      end
      """)

      assert {^path, issues, line_count} = Analyser.analyse(path)
      assert Enum.any?(issues, &(&1.rule == :binary_to_term_without_safe))
      # 3 non-empty lines in the fixture
      assert line_count == 3
    end
  end
end
