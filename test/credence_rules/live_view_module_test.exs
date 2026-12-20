defmodule CredenceRules.LiveViewModuleTest do
  use ExUnit.Case, async: true

  alias CredenceRules.{LiveViewModule, SourcerorAst}

  # One entry per LiveView module: the `{kind, name, arity}` of each of
  # its clauses.
  defp signatures(clauses, _loaders) do
    [Enum.map(clauses, &{&1.kind, &1.name, &1.arity})]
  end

  defp modules(source) do
    source |> Code.string_to_quoted!() |> LiveViewModule.scan([], &signatures/2)
  end

  defp live_view?(use_statement) do
    modules("defmodule M do\n  #{use_statement}\n  def render(assigns), do: assigns\nend") != []
  end

  describe "scan/3 module detection" do
    test "detects `use Phoenix.LiveView` and `use Phoenix.LiveComponent`" do
      assert live_view?("use Phoenix.LiveView")
      assert live_view?("use Phoenix.LiveComponent")
      assert live_view?("use Phoenix.LiveView, layout: false")
    end

    test "detects the web-module form" do
      assert live_view?("use MyAppWeb, :live_view")
      assert live_view?("use MyAppWeb, :live_component")
    end

    test "skips other `use` statements" do
      refute live_view?("use MyAppWeb, :controller")
      refute live_view?("use GenServer")
    end

    test "skips a module with an empty body" do
      assert modules("defmodule M do\nend") == []
    end

    test "skips a `use` nested below the top level" do
      refute live_view?("if true, do: use(Phoenix.LiveView)")
    end

    test "scans a module whose body is the `use` statement alone" do
      assert modules("defmodule M do\n  use Phoenix.LiveView\nend") == [[]]
    end

    test "scans LiveView modules in source order and skips the rest" do
      source = """
      defmodule A do
        use Phoenix.LiveView
        def a, do: 1
      end

      defmodule B do
        def b, do: 2
      end

      defmodule C do
        use MyAppWeb, :live_view
        def c, do: 3
      end
      """

      assert modules(source) == [[{:def, :a, 0}], [{:def, :c, 0}]]
    end
  end

  describe "scan/3 clauses" do
    @source """
    defmodule M do
      use Phoenix.LiveView
      @impl true
      def mount(_params, _session, socket), do: {:ok, socket}
      def handle_event(name, _params, socket) when is_binary(name) do
        {:noreply, socket}
      end
      defp helper, do: :ok
      def render(assigns)

      defmodule Nested do
        def inner, do: :ok
      end
    end
    """

    test "lists the module's top-level def and defp clauses with their arity" do
      assert modules(@source) == [[{:def, :mount, 3}, {:def, :handle_event, 3}, {:defp, :helper, 0}]]
    end

    test "skips a bodiless function head and the clauses of a nested module" do
      names = for {_kind, name, _arity} <- @source |> modules() |> List.flatten(), do: name

      refute :render in names
      refute :inner in names
    end

    test "gives each clause its `do` body and the metadata of its def" do
      scan = fn clauses, _loaders -> Enum.map(clauses, &{Keyword.get(&1.meta, :line), &1.body}) end

      assert [{4, {:ok, _}}, {5, {:noreply, _}}, {8, :ok}] =
               @source |> Code.string_to_quoted!() |> LiveViewModule.scan([], scan)
    end

    test "reads a Sourceror AST, with and without literal wrappers" do
      wrapped = Sourceror.parse_string!(@source)
      expected = modules(@source)

      assert LiveViewModule.scan(wrapped, [], &signatures/2) == expected

      assert wrapped |> SourcerorAst.unwrap_literals() |> LiveViewModule.scan([], &signatures/2) ==
               expected
    end
  end

  describe "scan/3 loader names" do
    @live "defmodule M do\n  use Phoenix.LiveView\nend"

    test "passes the default loader names" do
      ast = Code.string_to_quoted!(@live)

      assert "Repo" in LiveViewModule.scan(ast, [], fn _clauses, loaders -> loaders end)
    end

    test "passes the loader names from `:loader_modules`" do
      ast = Code.string_to_quoted!(@live)
      scan = fn _clauses, loaders -> loaders end

      assert LiveViewModule.scan(ast, [loader_modules: ["Api"]], scan) == ["Api"]
    end
  end

  describe "loader_alias?/2" do
    test "true when any segment is a loader name" do
      assert LiveViewModule.loader_alias?([:Repo], ["Repo", "Req"])
      assert LiveViewModule.loader_alias?([:MyApp, :Repo], ["Repo"])
      assert LiveViewModule.loader_alias?([:Repo, :Query], ["Repo"])
    end

    test "false when no segment is a loader name" do
      refute LiveViewModule.loader_alias?([:MyApp, :Accounts], ["Repo"])
      refute LiveViewModule.loader_alias?([:Repository], ["Repo"])
    end
  end
end
