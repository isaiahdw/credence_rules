defmodule CredenceRules.Pattern.PathExpandPrivTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.PathExpandPriv

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    PathExpandPriv.check(ast, [])
  end

  describe "check/2 — flagged" do
    test "flags Path.expand with :code.priv_dir as base" do
      assert [issue] =
               analyze(~S|Path.expand("schema.json", :code.priv_dir(:my_app))|)

      assert issue.rule == :path_expand_priv
      assert issue.message =~ "Path.join"
    end

    test "flags Path.expand with priv_dir embedded in path arg" do
      assert [_] =
               analyze(~S|Path.expand(:code.priv_dir(:my_app) <> "/schema.json")|)
    end

    test "flags pipe form" do
      source = ~S"""
      :code.priv_dir(:my_app) |> Path.expand("schema.json")
      """

      assert [_] = analyze(source)
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag Path.join with priv_dir" do
      assert analyze(~S|Path.join(:code.priv_dir(:my_app), "schema.json")|) == []
    end

    test "does NOT flag Path.expand on a regular path" do
      assert analyze(~S|Path.expand("./schema.json")|) == []
    end

    test "does NOT flag priv_dir on its own" do
      assert analyze(~S|:code.priv_dir(:my_app)|) == []
    end
  end

  describe "check/2 — priv relative to __DIR__" do
    test "flags Path.expand to priv from __DIR__ inside a function" do
      source = ~S"""
      defmodule M do
        def schema_path, do: Path.expand("../../priv/schema.json", __DIR__)
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :path_expand_priv
      assert issue.meta.line == 2
      assert issue.message =~ "__DIR__"
    end

    test "flags the piped form inside a private function" do
      source = ~S"""
      defmodule M do
        defp data_path do
          "../priv/data.csv" |> Path.expand(__DIR__)
        end
      end
      """

      assert [_] = analyze(source)
    end

    test "does NOT flag a compile-time read in a module attribute" do
      source = ~S"""
      defmodule M do
        @schema File.read!(Path.expand("../priv/schema.json", __DIR__))
        def schema, do: @schema
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag a path without a priv segment" do
      source = ~S"""
      defmodule M do
        def a, do: Path.expand("../private/x", __DIR__)
        def b, do: Path.expand("../fixtures/x", __DIR__)
      end
      """

      assert [] = analyze(source)
    end

    test "fires through the task's parse" do
      source = ~S"""
      defmodule M do
        def schema_path, do: Path.expand("../../priv/schema.json", __DIR__)
      end
      """

      rules =
        source |> Mix.Tasks.Credence.Check.Analyser.analyse_source() |> Enum.map(& &1.rule)

      assert :path_expand_priv in rules
    end
  end
end
