defmodule CredenceRules.IdentityClauseTest do
  use ExUnit.Case, async: true

  alias CredenceRules.IdentityClause

  defp clause(source) do
    {:case, _, [_, [do: [clause]]]} = Code.string_to_quoted!("case x do\n#{source}\nend")
    clause
  end

  describe "identity?/1" do
    test "is true when the body rebuilds the pattern" do
      assert IdentityClause.identity?(clause("{:ok, value} -> {:ok, value}"))
      assert IdentityClause.identity?(clause(":error -> :error"))
    end

    test "is false when the body differs from the pattern" do
      refute IdentityClause.identity?(clause("{:ok, value} -> value"))
    end

    test "is false for map and struct patterns" do
      refute IdentityClause.identity?(clause("%{id: id} -> %{id: id}"))
      refute IdentityClause.identity?(clause("{:ok, %User{id: id}} -> {:ok, %User{id: id}}"))
    end

    test "is false for a node that is not a clause" do
      refute IdentityClause.identity?(:ok)
    end
  end

  describe "catch_all?/1" do
    test "is true for a bare variable or underscore" do
      assert IdentityClause.catch_all?(clause("other -> other"))
      assert IdentityClause.catch_all?(clause("_ -> nil"))
    end

    test "is false for a structured pattern" do
      refute IdentityClause.catch_all?(clause("{:ok, value} -> value"))
    end
  end
end
