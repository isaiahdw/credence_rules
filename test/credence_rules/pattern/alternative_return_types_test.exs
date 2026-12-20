defmodule CredenceRules.Pattern.AlternativeReturnTypesTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.AlternativeReturnTypes

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    AlternativeReturnTypes.check(ast, [])
  end

  describe "check/2 — flagged" do
    test "flags a function returning {:ok, %Struct{}} | %Struct{} via if" do
      # The shape the rule reliably catches: tagged tuple alongside a
      # naked literal (struct here). Bare-variable returns (`x` in
      # `if cond, do: x, else: {:ok, x}`) are intentionally NOT flagged —
      # without types we can't tell what shape the var holds.
      source = ~S"""
      def fetch(id, opts) do
        if opts[:raw], do: %User{id: id}, else: {:ok, %User{id: id}}
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :alternative_return_types
      assert issue.message =~ "fetch/2"
    end

    test "flags case mixing {:ok, _} with naked nil" do
      source = ~S"""
      def lookup(id) do
        case do_lookup(id) do
          {:ok, x} -> {:ok, x}
          :missing -> nil
        end
      end
      """

      assert [_] = analyze(source)
    end

    test "names the shapes found" do
      source = ~S"""
      def lookup(id) do
        case do_lookup(id) do
          {:ok, x} -> {:ok, x}
          :missing -> nil
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.message =~ "returns `{:ok, _}` on some paths and `nil` on others"
    end

    test "flags an :ok tuple next to the nil of an if without else" do
      source = ~S"""
      defp hub_pid(hub) do
        if pid = get_pid(hub.id) do
          {:ok, pid}
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.message =~ "`{:ok, _}`"
      assert issue.message =~ "the `nil` of an `if` without `else`"
    end

    test "flags a three-element :ok tuple next to a naked value" do
      source = ~S"""
      def replace(content, learnings) do
        if changed?(content), do: {:ok, content, learnings}, else: nil
      end
      """

      assert [issue] = analyze(source)
      assert issue.message =~ "`{:ok, _, _}`"
    end

    test "flags a bare :error next to a written nil" do
      source = ~S"""
      def check(x) do
        if valid?(x), do: nil, else: :error
      end
      """

      assert [issue] = analyze(source)
      assert issue.message =~ "`:error`"
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag {:ok, _} | {:error, _}" do
      source = ~S"""
      def fetch(id) do
        case do_fetch(id) do
          {:ok, x} -> {:ok, x}
          {:error, e} -> {:error, e}
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag :ok | :error sentinel pair" do
      source = ~S"""
      def save(id) do
        case do_save(id) do
          :ok -> :ok
          {:error, _} -> :error
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a function returning a consistent struct" do
      source = ~S"""
      def build(id) do
        %MyApp.User{id: id}
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a function that always returns through a call" do
      source = ~S"""
      def lookup(id) do
        Repo.get(MyApp.User, id)
      end
      """

      # Function calls are opaque — no classification → not mixed.
      assert analyze(source) == []
    end

    test "does NOT flag an atom enum with nil" do
      source = ~S"""
      def role(user) do
        cond do
          user.admin -> :manage
          user.member -> :view
          true -> nil
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag tuples tagged with other atoms" do
      source = ~S"""
      def source(repo) do
        if repo, do: {:github, repo}, else: nil
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag an untagged tuple next to an atom" do
      source = ~S"""
      def diff(a, b) do
        if a == b, do: :unchanged, else: {a, b}
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag {reply, state} returns whose reply is :ok" do
      source = ~S"""
      def handle(request, state) do
        case request do
          :flush -> {:ok, state}
          :count -> {state.count, state}
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a bare :ok next to the nil of an if without else" do
      source = ~S"""
      defp configure do
        case current() do
          :set ->
            :ok

          _ ->
            if stale?() do
              reset()
              :ok
            end
        end
      end
      """

      assert analyze(source) == []
    end
  end
end
