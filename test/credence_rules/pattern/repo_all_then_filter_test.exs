defmodule CredenceRules.Pattern.RepoAllThenFilterTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.RepoAllThenFilter

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    RepoAllThenFilter.check(ast, [])
  end

  describe "check/2 — flagged" do
    test "flags Repo.all |> Enum.filter" do
      source = ~S"""
      Repo.all(User) |> Enum.filter(& &1.active)
      """

      assert [issue] = analyze(source)
      assert issue.rule == :repo_all_then_filter
      assert issue.message =~ "predicate"
    end

    test "flags Repo.all |> Enum.reject" do
      source = ~S"""
      Repo.all(User) |> Enum.reject(& &1.archived)
      """

      assert [_] = analyze(source)
    end

    test "flags Repo.all |> Enum.find" do
      source = ~S"""
      Repo.all(User) |> Enum.find(& &1.email == email)
      """

      assert [_] = analyze(source)
    end

    test "flags MyApp.Repo.all |> Enum.filter" do
      source = ~S"""
      MyApp.Repo.all(User) |> Enum.filter(& &1.active)
      """

      assert [_] = analyze(source)
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag Repo.all alone" do
      assert analyze(~S"Repo.all(User)") == []
    end

    test "does NOT flag Repo.all |> Enum.map" do
      # Enum.map is a projection, not a predicate filter — pushdown
      # doesn't apply.
      source = ~S"""
      Repo.all(User) |> Enum.map(&serialize/1)
      """

      assert analyze(source) == []
    end

    test "does NOT flag Repo.one |> Enum.filter" do
      # Repo.one returns a single struct, not a list — Enum.filter
      # wouldn't make sense.
      source = ~S"""
      Repo.one(User) |> Enum.filter(& &1)
      """

      assert analyze(source) == []
    end

    test "does NOT flag pre-filtered query" do
      source = ~S"""
      from(u in User, where: u.active) |> Repo.all() |> Enum.map(&serialize/1)
      """

      assert analyze(source) == []
    end
  end

  describe "check/2 — piped and nested forms" do
    test "flags a fully piped query" do
      source = ~S"""
      Comment
      |> where([c], c.item_id == ^item.id)
      |> Repo.all()
      |> Enum.reject(&(&1.person == comment.author))
      """

      assert [issue] = analyze(source)
      assert issue.rule == :repo_all_then_filter
    end

    test "flags a lambda predicate over row fields" do
      source = ~S"""
      query |> MyApp.Repo.all() |> Enum.reject(fn %{downloads: d} -> d < minimum end)
      """

      assert [_] = analyze(source)
    end

    test "flags the nested call form" do
      assert [_] = analyze("Enum.filter(Repo.all(User), & &1.active)")
    end
  end

  describe "check/2 — predicates in application code, test files" do
    test "does NOT flag a named function capture" do
      assert [] = analyze("query |> Repo.all() |> Enum.reject(&valid?/1)")
      assert [] = analyze("query |> Repo.all() |> Enum.filter(&Policy.allowed?/1)")
    end

    test "does NOT flag a lambda that calls a project module" do
      source = ~S"""
      Podcast
      |> Repo.all()
      |> Enum.filter(fn podcast -> Policy.index(user, podcast) end)
      """

      assert [] = analyze(source)
    end

    test "does NOT flag a test file" do
      {:ok, ast} = Code.string_to_quoted("Repo.all(Policy) |> Enum.find(&(&1.name == name))")

      assert [_] = RepoAllThenFilter.check(ast, source_path: "lib/my_app/policies.ex")
      assert [] = RepoAllThenFilter.check(ast, source_path: "test/my_app/policies_test.exs")
    end
  end
end
