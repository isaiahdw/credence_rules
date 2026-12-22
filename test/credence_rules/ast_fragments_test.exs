defmodule CredenceRules.AstFragmentsTest do
  use ExUnit.Case, async: true

  alias CredenceRules.{AstFragments, AstNormalize}

  defp ast(source), do: Code.string_to_quoted!(source)

  defp kinds(fragments, kind), do: Enum.filter(fragments, &(&1.kind == kind))

  defp sources(fragments) do
    fragments |> Enum.map(&Macro.to_string(&1.node)) |> Enum.sort()
  end

  describe "collect/2 — subtrees" do
    test "sizes match AstNormalize.count_nodes/1" do
      tree = ast("def go(x), do: Foo.bar(x, [1, 2], key: {:a, x})")

      for fragment <- AstFragments.collect(tree) do
        assert fragment.size == AstNormalize.count_nodes(fragment.node)
      end
    end

    test "ranges span the first and last line of the fragment" do
      tree = ast("foo(\n  a,\n  bar(\n    b\n  )\n)")
      [outer | _] = Enum.sort_by(AstFragments.collect(tree), &(-&1.size))

      assert outer.range == {1, 4}
    end

    test ":min_nodes drops smaller fragments" do
      tree = ast("foo(a, bar(b, c))")

      assert [%{size: 5}] = AstFragments.collect(tree, min_nodes: 5)
    end
  end

  describe "collect/2 — windows" do
    test "returns runs of adjacent statements shorter than the block" do
      tree = ast("a()\nb()\nc()\nd()")
      windows = tree |> AstFragments.collect() |> kinds(:window)

      assert sources(windows) ==
               Enum.sort(["a()\nb()", "b()\nc()", "c()\nd()", "a()\nb()\nc()", "b()\nc()\nd()"])
    end

    test "attributes and alias lines do not count toward :min_nodes" do
      declarations = ast("@moduledoc \"text\"\nuse Foo\nalias Foo.{Bar, Baz}\n@limit 10")
      code = ast("@limit 10\nfoo(a, b, c)\nbar(d, e, f)\nbaz()")

      assert [] = declarations |> AstFragments.collect(min_nodes: 6) |> kinds(:window)
      assert [_ | _] = code |> AstFragments.collect(min_nodes: 6) |> kinds(:window)
    end

    test "a window's size counts the synthetic block and its range spans its forms" do
      tree = ast("a()\nb(x)\nc()")
      window = tree |> AstFragments.collect() |> Enum.find(&(Macro.to_string(&1.node) == "b(x)\nc()"))

      assert window.size == AstNormalize.count_nodes(window.node)
      assert window.range == {2, 3}
    end

    test ":max_window bounds the run length" do
      tree = ast("a()\nb()\nc()\nd()\ne()\nf()")

      lengths = fn opts ->
        tree
        |> AstFragments.collect(opts)
        |> kinds(:window)
        |> Enum.map(fn %{node: {:__block__, [], forms}} -> length(forms) end)
        |> Enum.uniq()
        |> Enum.sort()
      end

      assert lengths.([]) == [2, 3, 4]
      assert lengths.(max_window: 2) == [2]
      assert lengths.(max_window: 1) == []
    end

    test "a two-form block has no window" do
      assert [] = "a()\nb()" |> ast() |> AstFragments.collect() |> kinds(:window)
    end
  end

  describe "collect/2 — clause groups" do
    @module """
    defmodule M do
      @doc "x"
      def f(:a), do: 1
      def f(:b), do: 2
      def g(x), do: x
    end
    """

    test "returns all clauses of one function as a unit" do
      assert [group] = @module |> ast() |> AstFragments.collect() |> kinds(:clauses)
      assert {:__block__, [], [{:def, _, _}, {:def, _, _}]} = group.node
      assert group.range == {3, 4}
    end

    test "a window never splits the clauses of one function" do
      windows = @module |> ast() |> AstFragments.collect() |> kinds(:window)

      assert windows |> Enum.map(& &1.range) |> Enum.sort() == [{3, 5}]
    end

    test "a window does not start or end with a declaration" do
      tree =
        ast("""
        defmodule M do
          @doc "x"
          def f(a), do: a
          @impl true
          def g(a), do: a
          @doc "y"
        end
        """)

      windows = tree |> AstFragments.collect() |> kinds(:window)

      assert Enum.map(windows, & &1.range) == [{3, 5}]
    end

    test "a window may start with a typespec" do
      tree = ast("defmodule M do\n  @spec f(a) :: a\n  def f(a), do: a\n  def g(a), do: a\nend")

      windows = tree |> AstFragments.collect() |> kinds(:window)

      assert windows |> Enum.map(& &1.range) |> Enum.sort() == [{2, 3}, {3, 4}]
    end

    test "same name with another arity is another function" do
      tree = ast("defmodule M do\n  @x 1\n  def f(a), do: a\n  def f(a, b), do: a + b\nend")

      assert [] = tree |> AstFragments.collect() |> kinds(:clauses)
    end

    test "a function that is the whole block is not returned again as a group" do
      tree = ast("defmodule M do\n  def f(:a), do: 1\n  def f(:b), do: 2\nend")

      assert [] = tree |> AstFragments.collect() |> kinds(:clauses)
    end
  end

  describe "clause_groups/2" do
    test "returns the multi-clause functions among sibling forms" do
      {:__block__, _, forms} = ast("def f(:a), do: 1\ndef f(:b), do: 2\ndef g(x), do: x")

      assert [%{kind: :clauses, range: {1, 2}}] = AstFragments.clause_groups(forms)
      assert [] = AstFragments.clause_groups(forms, min_nodes: 100)
    end
  end

  describe "functions/1" do
    test "returns one unit per name and arity" do
      tree =
        ast("""
        defmodule M do
          def f(:a), do: 1
          def f(:b) when true, do: 2
          defp g(x), do: x
          def h, do: :ok
          @attr 1
        end
        """)

      assert [
               %{name: :f, arity: 1, range: {2, 3}, node: {:__block__, [], [_, _]}},
               %{name: :g, arity: 1, range: {4, 4}, node: {:defp, _, _}},
               %{name: :h, arity: 0, range: {5, 5}}
             ] = AstFragments.functions(tree)
    end

    test "reads a Sourceror parse" do
      tree = Sourceror.parse_string!("defmodule M do\n  def f(x), do: x\nend")

      assert [%{name: :f, arity: 1}] = AstFragments.functions(tree)
    end
  end

  describe "cluster/1 and drop_subsumed/1" do
    defp occurrence(range, kind, path), do: %{range: range, kind: kind, path: path}

    test "cluster/1 groups fragments with one canonical form" do
      fragments =
        Enum.flat_map(["foo(a, b)", "foo(x, y)", "bar(x, y)"], &AstFragments.collect(ast(&1), min_nodes: 3))

      assert [%{occurrences: [_, _], size: 3}] = AstFragments.cluster(fragments)
    end

    test "drops a cluster lying inside a larger one" do
      outer = %{
        hash: 1,
        size: 30,
        occurrences: [occurrence({1, 9}, :subtree, "a"), occurrence({1, 9}, :subtree, "b")]
      }

      inner = %{
        hash: 2,
        size: 20,
        occurrences: [occurrence({2, 4}, :subtree, "a"), occurrence({3, 5}, :subtree, "b")]
      }

      assert [^outer] = AstFragments.drop_subsumed([inner, outer])
    end

    test "keeps a cluster with an occurrence outside the larger one" do
      outer = %{
        hash: 1,
        size: 30,
        occurrences: [occurrence({1, 9}, :subtree, "a"), occurrence({1, 9}, :subtree, "b")]
      }

      inner = %{
        hash: 2,
        size: 20,
        occurrences: [occurrence({2, 4}, :subtree, "a"), occurrence({2, 4}, :subtree, "c")]
      }

      assert [^outer, ^inner] = AstFragments.drop_subsumed([inner, outer])
    end

    test "drops a window overlapping a larger kept window" do
      first = %{
        hash: 1,
        size: 30,
        occurrences: [occurrence({1, 4}, :window, "a"), occurrence({1, 4}, :window, "b")]
      }

      second = %{
        hash: 2,
        size: 28,
        occurrences: [occurrence({2, 5}, :window, "a"), occurrence({2, 5}, :window, "b")]
      }

      assert [^first] = AstFragments.drop_subsumed([second, first])
    end

    test "keeps a subtree that only overlaps a kept window" do
      window = %{
        hash: 1,
        size: 30,
        occurrences: [occurrence({1, 4}, :window, "a"), occurrence({1, 4}, :window, "b")]
      }

      subtree = %{
        hash: 2,
        size: 28,
        occurrences: [occurrence({3, 6}, :subtree, "a"), occurrence({3, 6}, :subtree, "b")]
      }

      assert [^window, ^subtree] = AstFragments.drop_subsumed([subtree, window])
    end
  end

  describe "reportable_size?/2" do
    defp cluster(size, ranges), do: %{hash: 1, size: size, occurrences: Enum.map(ranges, &%{range: &1})}

    test "true when one copy spans three lines" do
      assert AstFragments.reportable_size?(cluster(16, [{1, 1}, {7, 9}]))
    end

    test "false for one- and two-line copies under 30 nodes" do
      refute AstFragments.reportable_size?(cluster(29, [{1, 2}, {7, 7}, nil]))
    end

    test "true at 30 nodes whatever the span" do
      assert AstFragments.reportable_size?(cluster(30, [{1, 1}, {7, 7}]))
    end

    test ":min_lines and :large_nodes set the floor" do
      assert AstFragments.reportable_size?(cluster(16, [{1, 2}, {7, 7}]), min_lines: 2)
      assert AstFragments.reportable_size?(cluster(16, [{1, 1}, {7, 7}]), large_nodes: 16)
    end
  end
end
