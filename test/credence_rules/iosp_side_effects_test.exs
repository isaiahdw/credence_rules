defmodule CredenceRules.IospSideEffectsTest do
  use ExUnit.Case, async: true

  alias CredenceRules.{IospSideEffects, SourcerorAst}

  @targets IospSideEffects.targets(["Repo", "Phoenix.PubSub"], [:ets])

  defp any_def(_head), do: true

  defp impure(source, select \\ &any_def/1) do
    source
    |> Code.string_to_quoted!()
    |> IospSideEffects.impure_defs(@targets, select)
  end

  describe "impure_defs/3" do
    test "reports a def whose body calls a configured module" do
      assert impure("def load(id), do: Repo.get(User, id)") == [{:load, 1}]
    end

    test "matches a configured name against the end of a longer alias" do
      assert impure("def load(id), do: MyApp.Repo.get(User, id)") == [{:load, 1}]
    end

    test "matches a dotted name against the last segments of the alias" do
      assert impure("def tell(m), do: Phoenix.PubSub.broadcast(P, \"t\", m)") == [{:tell, 1}]
      assert impure("def tell(m), do: PubSub.broadcast(P, \"t\", m)") == []
    end

    test "reports a call on a configured Erlang module" do
      assert impure("defp cached(k), do: :ets.lookup(:t, k)") == [{:cached, 1}]
    end

    test "ignores calls on other modules" do
      assert impure("def tidy(s), do: String.trim(:binary.copy(s))") == []
    end

    test "ignores a def without a `do` body" do
      assert impure("def load(id)") == []
    end

    test "reports defs in source order with the line of the head" do
      source = """
      defmodule M do
        def a(x), do: Repo.get(X, x)
        def b(x), do: x

        def c(x) when is_integer(x) do
          :ets.lookup(:t, x)
        end
      end
      """

      assert impure(source) == [{:a, 2}, {:c, 5}]
    end

    test "skips an introspection call and keeps scanning the body" do
      assert impure("def up(pid), do: Process.alive?(pid)") == []
      assert impure("def up(pid), do: :erlang.is_process_alive(pid)") == []
      assert impure("def up(pid), do: Process.alive?(pid) and Repo.exists?(Q)") == [{:up, 1}]
    end

    test "judges only the defs `select` accepts" do
      source = """
      def a(x), do: Repo.get(X, x)
      def b(x), do: Repo.get(X, x)
      """

      assert impure(source, fn {name, _meta, _params} -> name == :b end) == [{:b, 2}]
    end

    test "passes `select` the head without its guard, with `nil` params for a paren-less def" do
      source = """
      def a(x) when is_integer(x), do: Repo.get(X, x)
      def b, do: Repo.all(X)
      """

      test_pid = self()

      select = fn {name, _meta, params} ->
        send(test_pid, {name, params && length(params)})
        true
      end

      assert impure(source, select) == [{:a, 1}, {:b, 2}]
      assert_received {:a, 1}
      assert_received {:b, nil}
    end

    test "works on a Sourceror AST with literal wrappers removed" do
      ast =
        "def a(k), do: :ets.lookup(:t, k)\ndef b(k), do: Repo.get(X, k)"
        |> Sourceror.parse_string!()
        |> SourcerorAst.unwrap_literals()

      assert IospSideEffects.impure_defs(ast, @targets, &any_def/1) == [{:a, 1}, {:b, 2}]
    end
  end

  describe "impure_defs/4" do
    test "does not count an aliased call the exemption accepts" do
      ast = Code.string_to_quoted!("def a(x), do: Repo.get(X, x)\ndef b(x), do: Repo.insert(x)")
      exempt? = fn segments, fun -> segments == [:Repo] and fun == :get end

      assert IospSideEffects.impure_defs(ast, @targets, &any_def/1, exempt?) == [{:b, 2}]
    end
  end
end
