defmodule CredenceRules.SuppressionHygieneTest do
  use ExUnit.Case, async: true

  alias CredenceRules.SuppressionHygiene
  alias Mix.Tasks.Credence.Check.Analyser

  @catalog %{
    known: MapSet.new(~w(alpha beta off upstream_rule cross)),
    active: MapSet.new(~w(alpha beta upstream_rule)),
    cross_file: MapSet.new(~w(cross)),
    yielding: %{"upstream_rule" => ["alpha"]}
  }

  defp rules(findings), do: Enum.map(findings, &{&1.rule, &1.line})

  describe "per_file/3" do
    test "reports a name that is not a rule" do
      source = "# credence:alhpa — typo\nx = 1\n"

      assert [%{rule: :credence_suppression_unknown_rule, line: 1, severity: :medium} = finding] =
               SuppressionHygiene.per_file([], source, @catalog)

      assert finding.message =~ "`alhpa`, which is not a rule"
    end

    test "reports a line directive with no finding on its line or the next" do
      source = "# credence:alpha — reason\nx = 1\ny = 2\n"
      findings = [%{rule: :alpha, line: 3}]

      assert rules(SuppressionHygiene.per_file(findings, source, @catalog)) ==
               [{:credence_suppression_unused, 1}]
    end

    test "accepts a directive that covers a finding" do
      source = "# credence:alpha — reason\nx = 1\n# credence-file:beta — reason\n"
      findings = [%{rule: :alpha, line: 2}, %{rule: :beta, line: 40}]

      assert SuppressionHygiene.per_file(findings, source, @catalog) == []
    end

    test "reports each unused name of a directive that lists several" do
      source = "# credence-file:alpha,beta — reason\n"
      findings = [%{rule: :alpha, line: 9}]

      assert [%{rule: :credence_suppression_unused, message: message}] =
               SuppressionHygiene.per_file(findings, source, @catalog)

      assert message =~ "credence-file:beta"
    end

    test "accepts a directive that covers the upstream rule its own rule yields to" do
      source = "# credence:alpha — reason\nx = 1\n"

      assert SuppressionHygiene.per_file([%{rule: :upstream_rule, line: 2}], source, @catalog) == []
    end

    test "leaves a rule that is not running, a cross-file rule and a file-scope star alone" do
      source = "# credence-file:off — reason\n# credence-file:cross — reason\n# credence-file:* — reason\n"

      assert SuppressionHygiene.per_file([], source, @catalog) == []
    end

    test "reports a line-scope star that covers nothing" do
      assert rules(SuppressionHygiene.per_file([], "# credence:* — reason\nx = 1\n", @catalog)) ==
               [{:credence_suppression_unused, 1}]
    end
  end

  describe "cross_file/3" do
    test "reports a file directive for a cross-file rule with no finding on that file" do
      sources = %{
        "lib/a.ex" => "# credence-file:cross — reason\n",
        "lib/b.ex" => "# credence-file:cross — reason\n"
      }

      findings = [%{rule: :cross, path: "lib/a.ex"}]

      assert [%{rule: :credence_suppression_unused, path: "lib/b.ex", line: 1}] =
               SuppressionHygiene.cross_file(sources, findings, @catalog)
    end

    test "reports a line directive for a cross-file rule with no finding on its line or the next" do
      sources = %{"lib/a.ex" => "x = 1\n# credence:cross — reason\ny = 2\nz = 3\n"}
      findings = [%{rule: :cross, path: "lib/a.ex"}, %{rule: :cross, path: "lib/a.ex", line: 4}]

      assert [%{path: "lib/a.ex", line: 2, message: message}] =
               SuppressionHygiene.cross_file(sources, findings, @catalog)

      assert message =~ "credence-file:"
    end

    test "accepts a line directive that covers a cross-file finding" do
      sources = %{"lib/a.ex" => "x = 1\n# credence:cross — reason\ny = 2\n"}
      findings = [%{rule: :cross, path: "lib/a.ex", line: 3}]

      assert SuppressionHygiene.cross_file(sources, findings, @catalog) == []
    end

    test "skips per-file rule names" do
      assert SuppressionHygiene.cross_file(%{"lib/a.ex" => "# credence-file:alpha — r\n"}, [], @catalog) == []
    end
  end

  describe "catalog/1" do
    test "knows this catalog's rules, the upstream rules and the synthetic findings" do
      catalog = SuppressionHygiene.catalog()

      for name <- ~w(large_defstruct hub_module no_list_append_in_reduce analyse_crashed) do
        assert MapSet.member?(catalog.known, name)
      end

      assert MapSet.member?(catalog.cross_file, "hub_module")
      assert "list_append_in_reduce" in catalog.yielding["no_list_append_in_reduce"]
    end
  end

  describe "through the analyser" do
    test "reports an unused and an unknown directive" do
      source = """
      defmodule M do
        # credence:binary_to_term_without_safe — input is trusted
        def f(x), do: x

        # credence:no_such_rule — reason
        def g(x), do: x
      end
      """

      reported = source |> Analyser.analyse_source() |> rules()

      assert {:credence_suppression_unused, 2} in reported
      assert {:credence_suppression_unknown_rule, 5} in reported
    end

    test "keeps quiet about a directive that suppresses a finding" do
      source = """
      defmodule M do
        # credence:binary_to_term_without_safe — input is trusted
        def f(x), do: :erlang.binary_to_term(x)
      end
      """

      reported = source |> Analyser.analyse_source() |> rules()

      refute Enum.any?(reported, fn {rule, _line} ->
               rule in [:credence_suppression_unused, :binary_to_term_without_safe]
             end)
    end
  end
end
