defmodule CredenceRules.AtomSourceTest do
  use ExUnit.Case, async: true

  alias CredenceRules.AtomSource

  doctest CredenceRules.AtomSource

  defp contexts(source) do
    ast = Code.string_to_quoted!(source)
    for {_node, context} <- AtomSource.sites(ast, &match?({:mint, _, _}, &1)), do: context
  end

  defp bounded(source), do: source |> contexts() |> Enum.map(&Enum.sort(&1.bounded))

  describe "sites/2 — bounded variables" do
    test "a guard on the function head" do
      assert bounded("def f(x, y) when x in [1, 2] and is_atom(y), do: mint(x)") == [[:x]]
    end

    test "a guard on a case or fn clause" do
      source = ~S"""
      def f(pair) do
        case pair do
          {"size", size} when size in ["full", "wide"] -> mint(size)
          {"size", size} -> mint(size)
        end
      end
      """

      assert bounded(source) == [[:size], []]
    end

    test "the do block of an if, and not its else block" do
      source = ~S"""
      def f(level, levels) do
        if level in levels do
          mint(level)
        else
          mint(level)
        end
      end
      """

      assert bounded(source) == [[:level], []]
    end

    test "a negated test bounds nothing" do
      assert bounded("def f(x) when x not in [1, 2], do: mint(x)") == [[]]
    end

    test "a comprehension over a fixed collection or with an `in` filter" do
      assert bounded("for kind <- [:a, :b], do: mint(kind)") == [[:kind]]
      assert bounded("for kind <- @kinds, do: mint(kind)") == [[:kind]]
      assert bounded("for kind <- ~w(a b), n <- 1..3, do: mint(kind, n)") == [[:kind, :n]]
      assert bounded("for kind <- kinds, kind in @allowed, do: mint(kind)") == [[:kind]]
      assert bounded("for kind <- kinds, do: mint(kind)") == [[]]
    end

    test "a function passed to Enum over a fixed collection" do
      assert bounded("Enum.map([:a, :b], fn kind -> mint(kind) end)") == [[:kind]]
      assert bounded("@kinds |> Enum.each(fn kind -> mint(kind) end)") == [[:kind]]
      assert bounded("Enum.map(kinds, fn kind -> mint(kind) end)") == [[]]
    end

    test "a variable matched from a fixed collection earlier in the block" do
      source = ~S"""
      def f(n) do
        mint(color)
        color = Enum.at(@colors, n)
        mint(color)
      end
      """

      assert bounded(source) == [[], [:color]]
    end

    test "a match from an atom name or an environment variable" do
      assert bounded("def f(atom) do\n  name = Atom.to_string(atom)\n  mint(name)\nend") == [[:name]]

      assert bounded(
               "def f(key) do\n  raw = System.get_env(key)\n  level = String.downcase(raw)\n  mint(level)\nend"
             ) == [[:level, :raw]]

      assert bounded(
               "def f(key) do\n  level = key |> System.fetch_env!() |> String.trim()\n  mint(level)\nend"
             ) == [[:level]]

      assert bounded(
               "def f(key) do\n  if level = System.get_env(key), do: mint(level), else: mint(level)\nend"
             ) == [[:level], []]

      assert bounded("def f(key) do\n  level = Map.get(key, :level)\n  mint(level)\nend") == [[]]
    end

    test "iterating a list of bounded values" do
      assert bounded(
               "def f(key) do\n  for part <- String.split(System.get_env(key), \",\"), do: mint(part)\nend"
             ) == [[:part]]

      source = ~S"""
      def f(atoms, strings) do
        names = for atom <- atoms, name = Atom.to_string(atom), do: name
        other = for string <- strings, do: string
        for name <- names, do: mint(name)
        for name <- other, do: mint(name)
        Enum.map(names, fn name -> mint(name) end)
      end
      """

      assert bounded(source) == [[:name], [], [:name]]
    end
  end

  describe "sites/2 — position" do
    test "reports the enclosing definition and its parameters" do
      assert [%{function: :defp, params: params}] = contexts("defp f(%{a: a}, b), do: mint(a)")
      assert Enum.sort(params) == [:a, :b]
    end

    test "a module body and an unquote run at compile time" do
      source = ~S"""
      defmodule M do
        @key mint(:a)

        def f(x), do: mint(x)

        for name <- @names do
          def unquote(mint(name))(), do: {mint(1), unquote(mint(name))}
        end
      end
      """

      assert Enum.map(contexts(source), & &1.compile_time?) == [true, false, false, true]
    end

    test "reports the variable a site is matched into" do
      assert [%{assigned_to: :node}, %{assigned_to: nil}] =
               contexts("node = mint(name)\nother = wrap(mint(name))")
    end
  end

  describe "sites/2 — rebinding and shadowing" do
    test "marks rebound and clears bounded on reassignment and destructuring" do
      source = ~S"""
      defp f(name, raw) when name in @allowed do
        mint(name)
        name = raw
        mint(name)
        {other, _} = raw
        mint(other)
      end
      """

      assert [first, second, third] = contexts(source)
      assert :name in first.bounded
      assert MapSet.size(first.rebound) == 0

      refute :name in second.bounded
      assert :name in second.rebound

      assert :other in third.rebound
    end

    test "marks rebound when shadowed in case, fn, for, and with <- clauses" do
      source = ~S"""
      defp f(name, raw) when name in @allowed do
        case raw do
          name -> mint(name)
        end

        Enum.map(raw, fn name -> mint(name) end)

        for name <- raw, do: mint(name)

        with {:ok, name} <- parse(raw) do
          mint(name)
        else
          _ -> mint(name)
        end
      end
      """

      assert [in_case, in_fn, in_for, in_with_do, in_with_else] = contexts(source)

      for ctx <- [in_case, in_fn, in_for, in_with_do] do
        refute :name in ctx.bounded
        assert :name in ctx.rebound
      end

      assert :name in in_with_else.bounded
      refute :name in in_with_else.rebound
    end

    test "leaves rebound empty for pinned matches, cond conditions, and Enum over fixed collections" do
      source = ~S"""
      defp f(name, other) when name in @allowed do
        ^name = other
        mint(name)

        cond do
          is_binary(name) -> mint(name)
        end

        Enum.map(@allowed, fn name -> mint(name) end)
      end
      """

      assert [after_pin, in_cond, in_enum] = contexts(source)

      for ctx <- [after_pin, in_cond, in_enum] do
        assert :name in ctx.bounded
        refute :name in ctx.rebound
      end
    end

    test "clears rebound and restores bounded when reassigned to Atom.to_string/1" do
      source = ~S"""
      defp f(name, raw, atom) do
        name = raw
        mint(name)
        name = Atom.to_string(atom)
        mint(name)
      end
      """

      assert [after_raw, after_atom] = contexts(source)
      assert :name in after_raw.rebound
      refute :name in after_raw.bounded

      refute :name in after_atom.rebound
      assert :name in after_atom.bounded
    end

    test "marks rebound and drops bounded when a cond condition reassigns a variable" do
      source = ~S"""
      defp f(name, params) when name in @allowed do
        cond do
          name = params["type"] -> mint(name)
          is_binary(name) -> mint(name)
          name = Atom.to_string(params.atom) -> mint(name)
        end
      end
      """

      assert [after_rebind, after_guard, after_atom] = contexts(source)
      assert :name in after_rebind.rebound
      refute :name in after_rebind.bounded

      refute :name in after_guard.rebound
      assert :name in after_guard.bounded

      refute :name in after_atom.rebound
      assert :name in after_atom.bounded
    end
  end
end
