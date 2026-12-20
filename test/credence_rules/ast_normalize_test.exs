defmodule CredenceRules.AstNormalizeTest do
  use ExUnit.Case, async: true

  alias CredenceRules.AstNormalize

  defp ast(src), do: Code.string_to_quoted!(src)

  describe "canonicalize/1" do
    test "different variable names hash the same" do
      a = ast("x + 1")
      b = ast("result + 1")
      assert AstNormalize.hash(a) == AstNormalize.hash(b)
    end

    test "different literal values hash the same" do
      a = ast(~s("hello"))
      b = ast(~s("world"))
      c = ast("42")
      assert AstNormalize.hash(a) == AstNormalize.hash(b)
      assert AstNormalize.hash(a) == AstNormalize.hash(c)
    end

    test "different function names DO NOT hash the same" do
      a = ast("foo(x)")
      b = ast("bar(x)")
      refute AstNormalize.hash(a) == AstNormalize.hash(b)
    end

    test "different module aliases DO NOT hash the same" do
      a = ast("Foo.bar(x)")
      b = ast("Baz.bar(x)")
      refute AstNormalize.hash(a) == AstNormalize.hash(b)
    end

    test "control-flow keywords are preserved" do
      a = ast("if x, do: y, else: z")
      b = ast("if a, do: b, else: c")
      assert AstNormalize.hash(a) == AstNormalize.hash(b)

      c = ast("unless x, do: y, else: z")
      refute AstNormalize.hash(a) == AstNormalize.hash(c)
    end

    test "preserves operator distinctions" do
      a = ast("x + y")
      b = ast("x - y")
      refute AstNormalize.hash(a) == AstNormalize.hash(b)
    end

    test "ignores line metadata" do
      # Same fragment, parsed with different start lines via offset
      a = ast("x = 1\ny = x")
      b = ast("\n\n\nx = 1\ny = x")
      assert AstNormalize.hash(a) == AstNormalize.hash(b)
    end

    test "structurally identical with different argument counts hashes differently" do
      a = ast("foo(x, y)")
      b = ast("foo(x)")
      refute AstNormalize.hash(a) == AstNormalize.hash(b)
    end
  end

  describe "variable numbering" do
    test "a reused variable matches a reused variable under other names" do
      assert AstNormalize.hash(ast("f(a, b, a)")) == AstNormalize.hash(ast("f(x, y, x)"))
    end

    test "a reused variable differs from three distinct variables" do
      refute AstNormalize.hash(ast("f(a, b, a)")) == AstNormalize.hash(ast("f(a, b, c)"))
    end

    test "numbering follows first occurrence across statements" do
      a = ast("total = price * qty\nlog(total, price)")
      b = ast("sum = cost * n\nlog(sum, cost)")
      c = ast("sum = cost * n\nlog(sum, n)")

      assert AstNormalize.hash(a) == AstNormalize.hash(b)
      refute AstNormalize.hash(a) == AstNormalize.hash(c)
    end

    test "`_` stays distinct from a named variable" do
      refute AstNormalize.hash(ast("{:ok, _} = f(x)")) == AstNormalize.hash(ast("{:ok, v} = f(x)"))
    end

    test "capture indices are kept" do
      refute AstNormalize.hash(ast("&(&1 + &2)")) == AstNormalize.hash(ast("&(&2 + &1)"))
    end

    test "a captured local function keeps its name and arity" do
      assert AstNormalize.hash(ast("Enum.map(a, &double/1)")) ==
               AstNormalize.hash(ast("Enum.map(b, &double/1)"))

      refute AstNormalize.hash(ast("Enum.map(a, &double/1)")) ==
               AstNormalize.hash(ast("Enum.map(a, &triple/1)"))

      refute AstNormalize.hash(ast("Enum.map(a, &double/1)")) ==
               AstNormalize.hash(ast("Enum.map(a, &double/2)"))
    end

    test "variables: :collapsed ignores which variable is reused" do
      opts = [variables: :collapsed]

      assert AstNormalize.hash(ast("f(a, b, a)"), opts) == AstNormalize.hash(ast("f(a, b, c)"), opts)
      refute AstNormalize.hash(ast("f(a, b, a)"), opts) == AstNormalize.hash(ast("f(a, b)"), opts)
    end
  end

  describe "spelling variants" do
    test "`&&` / `||` / `!` read as `and` / `or` / `not`" do
      assert AstNormalize.hash(ast("a && b")) == AstNormalize.hash(ast("a and b"))
      assert AstNormalize.hash(ast("a || b")) == AstNormalize.hash(ast("a or b"))
      assert AstNormalize.hash(ast("!a")) == AstNormalize.hash(ast("not a"))
    end

    test "`&&` and `||` stay distinct" do
      refute AstNormalize.hash(ast("a && b")) == AstNormalize.hash(ast("a || b"))
    end

    test "`~w` reads as its list" do
      opts = [preserve_literals: true]

      assert AstNormalize.hash(ast("~w(get put)"), opts) ==
               AstNormalize.hash(ast(~s(["get", "put"])), opts)

      assert AstNormalize.hash(ast("~w(get put)a"), opts) ==
               AstNormalize.hash(ast("[:get, :put]"), opts)
    end

    test "`~w` lists of different words or lengths differ" do
      refute AstNormalize.hash(ast("~w(get put)a")) == AstNormalize.hash(ast("~w(get post)a"))
      refute AstNormalize.hash(ast("~w(get put)")) == AstNormalize.hash(ast("~w(get put head)"))
    end

    test "a definition's name is not part of the form" do
      a = ast("def total(items), do: Enum.sum(items)")
      b = ast("def sum_all(list), do: Enum.sum(list)")
      c = ast("def sum_all(list), do: Enum.count(list)")
      d = ast("defp sum_all(list), do: Enum.sum(list)")

      assert AstNormalize.hash(a) == AstNormalize.hash(b)
      refute AstNormalize.hash(a) == AstNormalize.hash(c)
      refute AstNormalize.hash(a) == AstNormalize.hash(d)
    end

    test "a guarded or zero-arity definition's name is not part of the form" do
      assert AstNormalize.hash(ast("def a(x) when is_atom(x), do: x")) ==
               AstNormalize.hash(ast("def b(y) when is_atom(y), do: y"))

      assert AstNormalize.hash(ast("def a, do: :ok")) == AstNormalize.hash(ast("def b(), do: :ok"))
    end
  end

  describe "map and struct fields" do
    test "field order does not affect the hash" do
      assert AstNormalize.hash(ast("%{b: 1, a: 2}")) == AstNormalize.hash(ast("%{a: 2, b: 1}"))

      assert AstNormalize.hash(ast("%User{name: n, age: a}")) ==
               AstNormalize.hash(ast("%User{age: a, name: n}"))
    end

    test "field order does not affect variable numbering" do
      a = ast("%{b: x, a: y, c: x}")
      b = ast("%{a: y, c: x, b: x}")
      c = ast("%{a: y, c: y, b: x}")

      assert AstNormalize.hash(a) == AstNormalize.hash(b)
      refute AstNormalize.hash(a) == AstNormalize.hash(c)
    end

    test "string keys sort by value while hashing as literals" do
      a = ast(~s(%{"b" => x, "a" => y, "c" => x}))
      b = ast(~s(%{"a" => y, "c" => x, "b" => x}))

      assert AstNormalize.hash(a) == AstNormalize.hash(b)
    end

    test "update fields sort too" do
      assert AstNormalize.hash(ast("%{m | b: 1, a: x}")) == AstNormalize.hash(ast("%{m | a: x, b: 1}"))
    end

    test "different keys differ" do
      refute AstNormalize.hash(ast("%{a: 1, b: 2}")) == AstNormalize.hash(ast("%{a: 1, c: 2}"))
    end
  end

  describe "Sourceror input" do
    test "a Sourceror parse and a plain parse have the same canonical form" do
      source = """
      def run(items, opts) do
        limit = Keyword.get(opts, :limit, 10)
        tags = ~w(a b)a
        %{count: length(items), limit: limit, tags: tags, name: "x"}
      end
      """

      assert AstNormalize.canonicalize(Sourceror.parse_string!(source)) ==
               AstNormalize.canonicalize(ast(source))
    end
  end

  describe "count_nodes/1 + meaningful?/2" do
    test "single variable is below default threshold" do
      refute AstNormalize.meaningful?(ast("x"))
    end

    test "trivial 1-arg call is below default threshold" do
      refute AstNormalize.meaningful?(ast("foo(x)"))
    end

    test "a remote 2-arg call is meaningful at default threshold" do
      assert AstNormalize.meaningful?(ast("Foo.bar(x, y)"))
    end

    test "a multi-statement block is meaningful at default threshold" do
      assert AstNormalize.meaningful?(ast("x = 1; foo(x); :ok"))
    end

    test "configurable threshold" do
      assert AstNormalize.meaningful?(ast("x"), 1)
      refute AstNormalize.meaningful?(ast("foo(x)"), 100)
    end
  end

  describe "hash/2 — variable scopes" do
    defp same_hash?(left, right), do: AstNormalize.hash(ast(left)) == AstNormalize.hash(ast(right))

    test "each definition numbers its variables independently" do
      assert same_hash?(
               "def f(x), do: g(x)\ndef h(y), do: k(y)",
               "def f(a), do: g(a)\ndef h(a), do: k(a)"
             )
    end

    test "a clause's pattern variables are fresh in every clause" do
      assert same_hash?(
               "case a do\n  {:ok, x} -> x\n  {:error, y} -> y\nend",
               "case a do\n  {:ok, x} -> x\n  {:error, x} -> x\nend"
             )

      assert same_hash?("fn x -> x end.(fn y -> y end)", "fn x -> x end.(fn x -> x end)")
    end

    test "a closure's reference to an outer variable is kept apart from its own" do
      refute same_hash?(
               "x = f()\nEnum.map(l, fn y -> y + x end)",
               "x = f()\nEnum.map(l, fn y -> y + y end)"
             )
    end

    test "a pinned variable is a reference, not a binding" do
      refute same_hash?(
               "case a do\n  ^x -> b\n  y -> x\nend",
               "case a do\n  ^x -> b\n  y -> y\nend"
             )
    end

    test "the left side of a cond clause refers to outer variables" do
      refute same_hash?(
               "cond do\n  x > 1 -> x\n  true -> y\nend",
               "cond do\n  y > 1 -> x\n  true -> y\nend"
             )
    end

    test "a remote capture keeps its arity" do
      refute same_hash?("&Foo.bar/1", "&Foo.bar/2")
    end
  end
end
