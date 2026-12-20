defmodule CredenceRules.Pattern.MissingExternalResourceTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.MissingExternalResource
  alias Mix.Tasks.Credence.Check.Analyser

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    MissingExternalResource.check(ast, opts)
  end

  describe "check/2 — flagged" do
    test "flags a module attribute read with no @external_resource" do
      source = ~S"""
      defmodule MyApp.Schema do
        @schema File.read!("priv/schema.json")

        def schema, do: @schema
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :missing_external_resource
      assert issue.meta.line == 2
      assert issue.message =~ "File.read!/1"
      assert issue.message =~ ~s("priv/schema.json")
      assert issue.message =~ "MyApp.Schema"
    end

    test "flags a read with a computed path when nothing is declared" do
      source = ~S"""
      defmodule MyApp.Schema do
        @path Path.join(__DIR__, "schema.json")
        @schema @path |> File.read!() |> Jason.decode!()
      end
      """

      assert [%{meta: %{line: 3}}] = analyze(source)
    end

    test "flags a File.stream! comprehension in the module body" do
      source = ~S"""
      defmodule MyApp.Mime do
        for line <- File.stream!("priv/mime.types", [], :line) do
          [type, ext] = String.split(line)
          def type(unquote(ext)), do: unquote(type)
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.line == 2
      assert issue.message =~ "File.stream!"
    end

    test "flags :file.consult and File.read in attributes" do
      source = ~S"""
      defmodule MyApp.Terms do
        @terms :file.consult("priv/terms.eterm")
        @raw File.read("priv/raw.txt")
      end
      """

      assert [%{meta: %{line: 2}}, %{meta: %{line: 3}}] = analyze(source)
    end

    test "flags a literal path that no literal declaration names" do
      source = ~S"""
      defmodule MyApp.Schema do
        @external_resource "priv/other.json"
        @schema File.read!("priv/schema.json")
      end
      """

      assert [%{meta: %{line: 3}}] = analyze(source)
    end

    test "flags the read in a nested module that declares nothing" do
      source = ~S"""
      defmodule MyApp.Outer do
        @external_resource "priv/outer.txt"
        @outer File.read!("priv/outer.txt")

        defmodule Inner do
          @inner File.read!("priv/inner.txt")
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.line == 6
      assert issue.message =~ "Inner"
    end

    test "flags a read through Elixir.File" do
      source = ~S"""
      defmodule MyApp.Schema do
        @schema Elixir.File.read!("priv/schema.json")
      end
      """

      assert [%{meta: %{line: 2}}] = analyze(source)
    end

    test "compares a read with the value its attribute holds at that line" do
      source = ~S"""
      defmodule MyApp.Schema do
        @path "priv/a.json"
        @external_resource @path
        @a File.read!(@path)
        @path "priv/b.json"
        @b File.read!(@path)
      end
      """

      assert [%{meta: %{line: 6}}] = analyze(source)
    end

    test "flags a read in a function an Enum call runs at compile time" do
      source = ~S"""
      defmodule MyApp.Templates do
        Enum.each(["a", "b"], fn name ->
          @templates File.read!("priv/" <> name)
        end)
      end
      """

      assert [%{meta: %{line: 3}}] = analyze(source)
    end

    test "flags a read in a module-level comprehension" do
      source = ~S"""
      defmodule MyApp.Templates do
        for name <- ["a", "b"] do
          @templates File.read!("priv/" <> name)
        end
      end
      """

      assert [%{meta: %{line: 3}}] = analyze(source)
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.Schema do
        @moduledoc "Schema loaded at compile time."
        @schema File.read!("priv/schema.json")

        def schema, do: @schema
      end
      """

      assert [%{line: 3, severity: :medium, confidence: :high}] =
               source
               |> Analyser.analyse_source()
               |> Enum.filter(&(&1.rule == :missing_external_resource))
    end
  end

  describe "check/2 — not flagged" do
    test "ignores a read with a matching literal declaration" do
      source = ~S"""
      defmodule MyApp.Schema do
        @external_resource "priv/schema.json"
        @schema File.read!("priv/schema.json")
      end
      """

      assert analyze(source) == []
    end

    test "ignores a read whose declaration goes through the same attribute" do
      source = ~S"""
      defmodule MyApp.Schema do
        @path "priv/schema.json"
        @external_resource @path
        @schema File.read!(@path)
      end
      """

      assert analyze(source) == []
    end

    test "resolves an attribute on one side of the comparison" do
      source = ~S"""
      defmodule MyApp.Schema do
        @path "priv/schema.json"
        @external_resource "priv/schema.json"
        @schema File.read!(@path)
      end
      """

      assert analyze(source) == []
    end

    test "ignores computed paths when the module declares a resource" do
      source = ~S"""
      defmodule MyApp.Templates do
        for file <- Path.wildcard(Path.join(__DIR__, "templates/*.eex")) do
          @external_resource file
          @template File.read!(Path.expand(file))
          def render(unquote(Path.basename(file))), do: @template
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores reads at run time" do
      source = ~S"""
      defmodule MyApp.Schema do
        def schema, do: File.read!("priv/schema.json")

        defp raw do
          "priv/raw.txt" |> File.read!()
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores reads inside macros and quoted code" do
      source = ~S"""
      defmodule MyApp.Macros do
        defmacro embed(path) do
          quote do
            File.read!(unquote(path))
          end
        end

        @generated (quote do
                      File.read!("priv/x.txt")
                    end)
      end
      """

      assert analyze(source) == []
    end

    test "ignores a read in a stored anonymous function" do
      source = ~S"""
      defmodule MyApp.Router do
        plug :load, with: fn -> File.read!("priv/data.json") end
      end
      """

      assert [] = analyze(source)
    end

    test "ignores a read in the do block of a macro that defines code" do
      source = ~S"""
      defmodule MyApp.Support.Cases do
        test "reads the fixture" do
          File.read!("priv/data.json")
        end
      end
      """

      assert [] = analyze(source)
    end

    test "ignores a module that defines __mix_recompile__?/0" do
      source = ~S"""
      defmodule MyApp.Pages do
        @pages File.read!("priv/pages.txt")

        def __mix_recompile__?, do: :erlang.md5(File.read!("priv/pages.txt")) != @hash
      end
      """

      assert analyze(source) == []
    end

    test "ignores script files" do
      source = ~S"""
      defmodule MyApp.MixProject do
        @version File.read!("VERSION")
      end
      """

      assert analyze(source, source_path: "mix.exs") == []
      assert [_] = analyze(source, source_path: "lib/my_app.ex")
    end

    test "ignores a captured File function" do
      source = ~S"""
      defmodule MyApp.Schema do
        @reader &File.read!/1
      end
      """

      assert analyze(source) == []
    end
  end
end
