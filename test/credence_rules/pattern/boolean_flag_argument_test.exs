defmodule CredenceRules.Pattern.BooleanFlagArgumentTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.BooleanFlagArgument

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    BooleanFlagArgument.check(ast, [source: source] ++ opts)
  end

  defp analyze_sourceror(source) do
    {:ok, ast} = Sourceror.parse_string(source)
    BooleanFlagArgument.check(ast, source: source)
  end

  describe "check/2 — flagged" do
    test "def with a `false` default" do
      assert [issue] = analyze("def render(doc, compact \\\\ false), do: doc")
      assert issue.rule == :boolean_flag_argument
      assert issue.meta.function == :render
      assert issue.meta.flag == :compact
    end

    test "def with a `true` default" do
      assert [_] = analyze("def valid?(x, strict \\\\ true), do: x")
    end

    test "defp with a boolean default" do
      assert [_] = analyze("defp fetch(id, preload \\\\ false), do: id")
    end

    test "guarded head with a boolean default" do
      assert [_] = analyze("def f(x, force \\\\ false) when is_integer(x), do: x")
    end

    test "flags under Sourceror parse (production path)" do
      source = ~S"""
      defmodule M do
        def render(doc, compact \\ false), do: doc
      end
      """

      assert [_] = analyze_sourceror(source)
    end
  end

  describe "check/2 — not flagged" do
    test "non-boolean defaults" do
      assert [] = analyze("def f(x, opts \\\\ []), do: x")
      assert [] = analyze("def f(x, v \\\\ nil), do: x")
      assert [] = analyze("def f(x, timeout \\\\ 5_000), do: x")
    end

    test "boolean parameter with no default" do
      assert [] = analyze("def f(x, flag), do: flag")
    end

    test "function that returns the parameter" do
      fallback = ~S"""
      def boolean!(env, default \\ false) do
        case System.get_env(env) do
          nil -> default
          var -> var in ~w(true 1)
        end
      end
      """

      switch = ~S"""
      def boolean!(env, strict \\ false) do
        case System.get_env(env) do
          nil -> not strict
          var -> var in ~w(true 1)
        end
      end
      """

      assert [] = analyze(fallback)
      assert [_] = analyze(switch)
    end

    test "setter named after the parameter" do
      assert [] = analyze(~S"defp set_dirty(data, dirty \\ true), do: set!(data, dirty: dirty)")

      assert [] =
               analyze(
                 ~S"def put_enabled(config, enabled? \\ true), do: Map.put(config, :enabled?, enabled?)"
               )

      assert [_] = analyze(~S"defp set_state(data, dirty \\ true), do: set!(data, dirty: dirty)")
    end

    test "test files" do
      source =
        ~S"defp claims(email, email_verified \\ true), do: %{email: email, email_verified: email_verified}"

      assert [_] = analyze(source, source_path: "lib/my_app/claims.ex")
      assert [] = analyze(source, source_path: "test/my_app/claims_test.exs")
      assert [] = analyze(source, source_path: "test/support/fixtures.ex")
    end

    test "no parameters" do
      assert [] = analyze("def f, do: :ok")
    end

    test "ordinary multi-arg function" do
      assert [] = analyze("def combine(a, b, c), do: {a, b, c}")
    end
  end
end
