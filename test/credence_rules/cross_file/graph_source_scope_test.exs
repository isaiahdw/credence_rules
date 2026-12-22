defmodule CredenceRules.CrossFile.GraphSourceScopeTest do
  use ExUnit.Case, async: true

  alias CredenceRules.CrossFile.{GraphSource, ModuleGraph}

  defp file(path, source), do: {path, Code.string_to_quoted!(source)}

  describe "scope/2" do
    test "returns the kept files, their graph, and the excluded module names" do
      files = [
        file("lib/a.ex", "defmodule A do\n  def go, do: B.go()\nend\n"),
        file("lib/b.ex", "defmodule B do\n  def go, do: :ok\nend\n"),
        file("gen/c.ex", "defmodule C do\n  def go, do: A.go()\nend\n")
      ]

      opts = [graph_source: :ast, exclude_paths: ["gen/"], exclude_modules: [A.B, "Legacy.Thing"]]

      assert {kept, %ModuleGraph{} = graph, excluded} = GraphSource.scope(files, opts)
      assert Enum.map(kept, &elem(&1, 0)) == ["lib/a.ex", "lib/b.ex"]
      assert graph.modules == MapSet.new(["A", "B"])
      assert excluded == MapSet.new(["A.B", "Legacy.Thing"])
    end
  end

  describe "source/1" do
    test "the :graph_source option selects the source" do
      assert GraphSource.source(graph_source: :union) == :union
    end
  end

  describe "references/3" do
    @compiled "CredenceRules.CrossFile.GraphSource"
    @ast_refs [{"Only.In.Source", 3}, {"CredenceRules.CrossFile.BeamGraph", 7}]

    test ":ast returns the AST references" do
      assert GraphSource.references(@compiled, :ast, fn -> @ast_refs end) == @ast_refs
    end

    test ":beam returns the compiled imports without lines and skips the AST" do
      refs = GraphSource.references(@compiled, :beam, fn -> flunk("AST references requested") end)

      assert {"CredenceRules.CrossFile.BeamGraph", nil} in refs
      refute Enum.any?(refs, fn {module, _line} -> module == "Only.In.Source" end)
    end

    test ":union keeps AST references and adds modules only the BEAM knows" do
      refs = GraphSource.references(@compiled, :union, fn -> @ast_refs end)

      assert Enum.take(refs, 2) == @ast_refs
      assert {"CredenceRules.CrossFile.ModuleGraph", nil} in refs
      refute {"CredenceRules.CrossFile.BeamGraph", nil} in refs
    end

    test "an uncompiled module falls back to the AST references" do
      assert GraphSource.references("No.Such.Module", :beam, fn -> @ast_refs end) == @ast_refs
      assert GraphSource.references("No.Such.Module", :union, fn -> @ast_refs end) == @ast_refs
    end
  end
end
