defmodule CredenceRules.LiteralValueTest do
  use ExUnit.Case, async: true

  alias CredenceRules.LiteralValue

  defp quoted(source), do: Code.string_to_quoted!(source)

  describe "scalar_or_empty?/1" do
    test "accepts atoms, numbers, plain strings and empty collections" do
      for source <- [":ok", "nil", "true", "1", "1.5", ~S("text"), "[]", "%{}"] do
        assert LiteralValue.scalar_or_empty?(quoted(source)), source
      end
    end

    test "rejects variables, calls, interpolation and filled collections" do
      for source <- ["x", "f()", ~S("a#{b}"), "[1]", "%{a: 1}", "{:ok, 1}"] do
        refute LiteralValue.scalar_or_empty?(quoted(source)), source
      end
    end
  end

  describe "empty_collection?/1" do
    test "accepts [] and %{} only" do
      assert LiteralValue.empty_collection?(quoted("[]"))
      assert LiteralValue.empty_collection?(quoted("%{}"))
      refute LiteralValue.empty_collection?(quoted("nil"))
      refute LiteralValue.empty_collection?(quoted("[1]"))
      refute LiteralValue.empty_collection?(quoted("%{a: 1}"))
    end
  end

  describe "ok_tuple?/1" do
    test "accepts an :ok tuple of literals" do
      for source <- ["{:ok, nil}", "{:ok, []}", "{:ok, %{}}", ~S({:ok, 0, "none"})] do
        assert LiteralValue.ok_tuple?(quoted(source)), source
      end
    end

    test "rejects other tags, computed payloads and non-tuples" do
      for source <- ["{:error, nil}", "{:ok, value}", "{:ok, f()}", "{:ok, [1]}", ":ok", "{:ok}"] do
        refute LiteralValue.ok_tuple?(quoted(source)), source
      end
    end
  end
end
