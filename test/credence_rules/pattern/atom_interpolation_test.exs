defmodule CredenceRules.Pattern.AtomInterpolationTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.AtomInterpolation

  doctest CredenceRules.Pattern.AtomInterpolation

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    AtomInterpolation.check(ast, opts)
  end

  describe "check/2 — flagged" do
    test "flags an interpolated atom literal" do
      assert [issue] = analyze(~S|:"handler_#{type}"|)
      assert issue.rule == :atom_interpolation
      assert issue.message =~ "bounded set"
    end

    test "flags a leading interpolated segment" do
      assert [_] = analyze(~S|:"#{name}.Registry"|)
    end

    test "flags each site separately" do
      source = ~S"""
      defmodule MyApp.Keys do
        def a(k), do: :"a_#{k}"
        def b(k), do: :"b_#{k}"
      end
      """

      assert length(analyze(source)) == 2
    end

    test "reports the line of the interpolation" do
      source = ~S"""
      defmodule MyApp.Keys do
        def a(k), do: :"a_#{k}"
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.line == 2
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag a quoted atom with no interpolation" do
      assert analyze(~S|:"has space"|) == []
    end

    test "does NOT flag a plain atom" do
      assert analyze(~S|:handler|) == []
    end

    test "does NOT flag a hand-written binary_to_atom" do
      # That shape keeps its existing advice under string_to_atom_unsafe.
      assert analyze(~S|:erlang.binary_to_atom(v, :utf8)|) == []
    end

    test "does NOT flag string interpolation that never becomes an atom" do
      assert analyze(~S|"handler_#{type}"|) == []
    end

    test "does NOT flag String.to_existing_atom on an interpolated string" do
      assert analyze(~S|String.to_existing_atom("handler_#{type}")|) == []
    end
  end

  describe "severity" do
    test "reports at :low — the sugar is usually bounded and fine" do
      assert AtomInterpolation.severity() == :low
    end

    test "is classified advisory so --strict does not fail on it" do
      assert CredenceRules.advisory?(:atom_interpolation)
    end
  end

  describe "interpolated_binary?/1" do
    defp first_arg(source) do
      {{:., _, _}, _, [arg | _]} = Code.string_to_quoted!(source)
      arg
    end

    test "matches the binary Elixir builds for an interpolated atom" do
      assert AtomInterpolation.interpolated_binary?(first_arg(~S|:"a_#{b}"|))
    end

    test "does not match a variable argument" do
      refute AtomInterpolation.interpolated_binary?(first_arg(~S|:erlang.binary_to_atom(v)|))
    end

    test "does not match a plain binary literal" do
      refute AtomInterpolation.interpolated_binary?(Code.string_to_quoted!(~S|"plain"|))
    end

    test "matches on the Sourceror parse path too" do
      # The check task parses via Sourceror, so the discriminator has to
      # survive both paths — they carry different metadata.
      {{:., _, _}, _, [arg | _]} = Sourceror.parse_string!(~S|:"a_#{b}"|)
      assert AtomInterpolation.interpolated_binary?(arg)
    end
  end

  describe "check/2 — compile-time atoms" do
    test "does NOT flag a module body, an attribute or a generated definition" do
      source = ~S"""
      defmodule MyApp.Colors do
        @light for color <- @colors, do: :"light_#{color}"

        for color <- @colors do
          def unquote(:"light_#{color}")(), do: unquote(:"#{color}_bright")
        end
      end
      """

      assert analyze(source) == []
    end

    test "flags a function body in the same module" do
      source = ~S"""
      defmodule MyApp.Colors do
        @light for color <- @colors, do: :"light_#{color}"

        def light(color), do: :"light_#{color}"
      end
      """

      assert [%{meta: %{line: 4}}] = analyze(source)
    end
  end

  describe "check/2 — file path" do
    @in_function ~S"""
    defmodule MyApp.Keys do
      def key(type), do: :"handler_#{type}"
    end
    """

    test "does NOT flag a test file" do
      assert analyze(@in_function, source_path: "test/my_app/keys_test.exs") == []
      assert analyze(@in_function, source_path: "test/support/keys.ex") == []
    end

    test "does NOT flag a script outside lib" do
      assert analyze(~S|name = :"#{base}_#{System.fetch_env!("HOST")}"|,
               source_path: "rel/overlays/bin/start.exs"
             ) == []
    end

    test "flags a file under lib" do
      assert [_] = analyze(@in_function, source_path: "lib/my_app/keys.ex")
      assert [_] = analyze(@in_function, source_path: "lib/my_app/keys.exs")
    end
  end

  describe "check/2 — node names" do
    test "does NOT flag literal text with an `@`" do
      assert analyze(~S|def name(base, host), do: :"#{base}@#{host}"|) == []
      assert analyze(~S|def name(id), do: :"app_#{id}@127.0.0.1"|) == []
    end

    test "flags a name without an `@`" do
      assert [_] = analyze(~S|def name(base, host), do: :"#{base}_#{host}"|)
    end
  end

  describe "check/2 — bounded values" do
    test "does NOT flag a variable guarded with `in`" do
      assert analyze(~S|def key(type) when type in @types, do: :"handler_#{type}"|) == []
    end

    test "does NOT flag a variable iterating a literal list" do
      source = ~S"""
      def errors(changeset) do
        Enum.flat_map([:public, :gravatar], fn kind ->
          if Map.get(changeset.changes, kind), do: [{:"#{kind}_email", "unknown"}], else: []
        end)
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a variable drawn from a module attribute" do
      source = ~S"""
      def color(code) do
        color = Enum.at(@colors, code - 8)
        :"light_#{color}"
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a parameter of a private function" do
      assert analyze(~S|defp seq(%{platform: platform}), do: :"seq_#{platform}"|) == []
    end

    test "flags a variable iterating a runtime list" do
      source = ~S"""
      def inserts(multi, emails) do
        emails
        |> Enum.with_index()
        |> Enum.reduce(multi, fn {params, index}, multi ->
          Multi.insert(multi, :"email.#{index}", params)
        end)
      end
      """

      assert [%{meta: %{line: 5}}] = analyze(source)
    end

    test "flags a bounded variable next to an unbounded one, and an interpolated call" do
      source = ~S"""
      def key(type, id) when type in @types, do: :"#{type}_#{id}"
      defp step(multi, action), do: :"log.#{action}.#{length(multi)}"
      """

      assert [%{meta: %{line: 1}}, %{meta: %{line: 2}}] = analyze(source)
    end
  end
end
