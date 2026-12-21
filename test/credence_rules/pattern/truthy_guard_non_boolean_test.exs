defmodule CredenceRules.Pattern.TruthyGuardNonBooleanTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.TruthyGuardNonBoolean

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    TruthyGuardNonBoolean.check(ast, [source: source] ++ opts)
  end

  defp analyze_sourceror(source) do
    {:ok, ast} = Sourceror.parse_string(source)
    TruthyGuardNonBoolean.check(ast, source: source)
  end

  describe "check/2 — flagged" do
    test "flags bare variable in guard" do
      source = ~S"""
      defmodule M do
        def handle(value) when value do
          process(value)
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :truthy_guard_non_boolean
      assert issue.meta.function == :handle
    end

    test "flags dot field access in guard" do
      source = ~S"""
      defmodule M do
        def fetch(state) when state.socket, do: state.socket
      end
      """

      assert [_] = analyze(source)
    end

    test "flags nested dot field access" do
      source = ~S"""
      defmodule M do
        def lookup(conn) when conn.assigns.current_user, do: conn
      end
      """

      assert [_] = analyze(source)
    end

    test "flags Map.get in guard" do
      source = ~S"""
      defmodule M do
        def lookup(opts) when Map.get(opts, :id), do: find()
      end
      """

      assert [_] = analyze(source)
    end

    test "flags Keyword.get in guard" do
      source = ~S"""
      defmodule M do
        def lookup(opts) when Keyword.get(opts, :id), do: find()
      end
      """

      assert [_] = analyze(source)
    end

    test "flags bracket access in guard" do
      source = ~S"""
      defmodule M do
        def lookup(opts) when opts[:flag], do: enable()
      end
      """

      assert [_] = analyze(source)
    end

    test "flags map-destructure binding used as bare guard" do
      source = ~S"""
      defmodule M do
        def handle(%{enabled: enabled}) when enabled, do: start()
      end
      """

      assert [_] = analyze(source)
    end

    test "flags defp / defmacro / defmacrop too" do
      for kw <- ~w(defp defmacro defmacrop) do
        source = """
        defmodule M do
          #{kw} handle(value) when value, do: :ok
        end
        """

        assert [_] = analyze(source), "expected to flag #{kw}"
      end
    end

    test "flags compound guard where one side is non-boolean" do
      source = ~S"""
      defmodule M do
        def handle(state, x) when state.flag and is_pid(x), do: :ok
      end
      """

      assert [_] = analyze(source)
    end

    test "flags multiple bad clauses in one module" do
      source = ~S"""
      defmodule M do
        def a(value) when value, do: :a
        def b(state) when state.flag, do: :b
      end
      """

      assert length(analyze(source)) == 2
    end
  end

  describe "check/2 — not flagged" do
    test "is_* predicates (boolean by convention)" do
      sources = [
        ~S|defmodule M do; def f(x) when is_atom(x), do: :ok; end|,
        ~S|defmodule M do; def f(x) when is_pid(x), do: :ok; end|,
        ~S|defmodule M do; def f(x) when is_binary(x), do: :ok; end|,
        ~S|defmodule M do; def f(x) when is_nil(x), do: :ok; end|,
        ~S|defmodule M do; def f(x) when is_map(x), do: :ok; end|
      ]

      for source <- sources do
        assert [] = analyze(source), "expected not to flag: #{source}"
      end
    end

    test "comparison operators" do
      sources = [
        ~S|defmodule M do; def f(x) when x > 0, do: :ok; end|,
        ~S|defmodule M do; def f(x) when x != nil, do: :ok; end|,
        ~S|defmodule M do; def f(x) when x === :ok, do: :ok; end|,
        ~S|defmodule M do; def f(x) when x <= 10, do: :ok; end|
      ]

      for source <- sources do
        assert [] = analyze(source), "expected not to flag: #{source}"
      end
    end

    test "in operator (membership, boolean)" do
      sources = [
        ~S|defmodule M do; def f(x) when x in [:a, :b, :c], do: :ok; end|,
        ~S|defmodule M do; def f(n) when n in 1..10, do: :ok; end|,
        ~S|defmodule M do; @list [:a, :b]; def f(x) when x in @list, do: :ok; end|,
        ~S|defmodule M do; def f(args) when length(args) in 1..2, do: :ok; end|
      ]

      for source <- sources do
        assert [] = analyze(source), "expected not to flag: #{source}"
      end
    end

    test "match?/2 in guard (returns boolean)" do
      source = ~S"""
      defmodule M do
        def f(x) when match?({:ok, _}, x), do: :ok
      end
      """

      assert [] = analyze(source)
    end

    test "not is_nil pattern" do
      source = ~S"""
      defmodule M do
        def f(x) when not is_nil(x), do: x
      end
      """

      assert [] = analyze(source)
    end

    test "compound guard where both sides are boolean" do
      source = ~S"""
      defmodule M do
        def f(x, y) when is_pid(x) and is_atom(y), do: :ok
        def g(x, y) when is_pid(x) or is_port(x), do: :ok
      end
      """

      assert [] = analyze(source)
    end

    test "compound with comparison + is_*" do
      source = ~S"""
      defmodule M do
        def f(x) when is_integer(x) and x > 0, do: :ok
      end
      """

      assert [] = analyze(source)
    end

    test "explicit `=== true` comparison" do
      source = ~S"""
      defmodule M do
        def f(state) when state.flag === true, do: :ok
      end
      """

      assert [] = analyze(source)
    end

    test "trailing-? function in guard (boolean by convention)" do
      # `Code.ensure_loaded?` is `?`-suffix → boolean
      source = ~S"""
      defmodule M do
        defguard available?(mod) when Code.ensure_loaded?(mod)
      end
      """

      assert [] = analyze(source)
    end

    test "project guards and macro guards" do
      source = ~S"""
      defmodule M do
        def visit(cell) when is_cell(cell), do: :cell
        def visit(record) when Record.is_record(record, :xmlText), do: :text
        def visit(map) when is_non_struct_map(map), do: :map
        def visit(list) when is_many(list) and length(list) > 2, do: :many
      end
      """

      assert [] = analyze(source)
    end

    test "several when clauses that are each boolean" do
      source = ~S"""
      defmodule M do
        def kind(x) when is_atom(x) when is_binary(x), do: :name
      end
      """

      assert [] = analyze(source)
    end

    test "flags a value read in one of several when clauses" do
      source = ~S"""
      defmodule M do
        def kind(x) when is_atom(x) when x, do: :name
      end
      """

      assert [issue] = analyze(source)
      assert issue.message =~ "when x`"
    end

    test "def without a guard" do
      source = ~S"""
      defmodule M do
        def handle(value), do: process(value)
      end
      """

      assert [] = analyze(source)
    end

    test "plain code (no defmodule, no def)" do
      assert [] = analyze("x = 1")
    end
  end

  describe "check/2 — Sourceror-parsed (production path)" do
    test "still flags bare-var guard under Sourceror" do
      source = ~S"""
      defmodule M do
        def handle(value) when value do
          process(value)
        end
      end
      """

      assert [_] = analyze_sourceror(source)
    end

    test "still skips is_* predicate under Sourceror" do
      source = ~S"""
      defmodule M do
        def f(x) when is_atom(x), do: :ok
      end
      """

      assert [] = analyze_sourceror(source)
    end
  end

  describe "check/2 — reads named with a trailing ?" do
    test "does NOT flag a ?-suffixed variable, field or key" do
      assert [] = analyze("def render(assigns) when assigns.authenticated? and assigns.authorized?, do: :ok")
      assert [] = analyze("def progress(entry) when entry.done?, do: :ok")
      assert [] = analyze("def run(force?) when force?, do: :ok")
      assert [] = analyze("def run(opts) when opts[:force?], do: :ok")
      assert [] = analyze("def run(opts) when Map.get(opts, :force?), do: :ok")
    end

    test "flags the same reads without the ?" do
      assert [_] = analyze("def render(assigns) when assigns.user and assigns.authorized?, do: :ok")
      assert [_] = analyze("def progress(entry) when entry.done, do: :ok")
      assert [_] = analyze("def run(force) when force, do: :ok")
      assert [_] = analyze("def run(opts) when opts[:force], do: :ok")
      assert [_] = analyze("def run(opts) when Map.get(opts, :force), do: :ok")
    end
  end

  describe "check/2 — proven boolean via is_boolean/1 in `and` chains" do
    test "does NOT flag expressions proven boolean earlier in an `and` chain" do
      sources = [
        ~S|defmodule M do; def f(x) when is_boolean(x) and x, do: :ok; end|,
        ~S|defmodule M do; def f(x) when Kernel.is_boolean(x) and x, do: :ok; end|,
        ~S|defmodule M do; def f(x, y) when is_boolean(x) and is_atom(y) and x, do: :ok; end|,
        ~S|defmodule M do; def f(state) when is_boolean(state.flag) and state.flag, do: :ok; end|,
        ~S|defmodule M do; def f(opts) when is_boolean(opts[:flag]) and opts[:flag], do: :ok; end|,
        ~S|defmodule M do; def f(opts) when is_boolean(Map.get(opts, :flag)) and Map.get(opts, :flag), do: :ok; end|,
        ~S|defmodule M do; def f(opts) when is_boolean(Keyword.get(opts, :flag)) and Keyword.get(opts, :flag), do: :ok; end|
      ]

      for source <- sources do
        assert [] = analyze(source), "expected not to flag: #{source}"
      end
    end

    test "Sourceror parity for is_boolean/1 proofs" do
      assert [] = analyze_sourceror("defmodule M do\n  def f(x) when is_boolean(x) and x, do: :ok\nend")

      assert [] =
               analyze_sourceror(
                 "defmodule M do\n  def f(state) when is_boolean(state.flag) and state.flag, do: :ok\nend"
               )
    end

    test "still flags when is_boolean/1 proof does not hold" do
      sources = [
        ~S|defmodule M do; def f(x) when is_boolean(x) or x, do: :ok; end|,
        ~S|defmodule M do; def f(x) when is_boolean(x) when x, do: :ok; end|,
        ~S|defmodule M do; def f(x) when x and is_boolean(x), do: :ok; end|,
        ~S|defmodule M do; def f(x, y) when is_boolean(x) and y, do: :ok; end|,
        ~S|defmodule M do; def f(x) when not is_boolean(x) and x, do: :ok; end|
      ]

      for source <- sources do
        assert [_] = analyze(source), "expected to flag: #{source}"
      end
    end
  end

  describe "metadata" do
    test "reports :high severity and :medium confidence" do
      assert TruthyGuardNonBoolean.severity() == :high
      assert TruthyGuardNonBoolean.confidence() == :medium
    end
  end
end
