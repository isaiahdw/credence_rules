defmodule CredenceRules.Pattern.WildcardImportTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.WildcardImport

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    WildcardImport.check(ast, [source: source] ++ opts)
  end

  defp analyze_sourceror(source) do
    {:ok, ast} = Sourceror.parse_string(source)
    WildcardImport.check(ast, source: source)
  end

  describe "check/2 — flagged" do
    test "flags `import Foo` with no options" do
      assert [issue] = analyze("import Logger")
      assert issue.rule == :wildcard_import
      assert issue.message =~ "no options"
    end

    test "flags `import Foo, []` (empty options)" do
      assert [issue] = analyze("import Logger, []")
      assert issue.message =~ "no `:only`"
    end

    test "flags `import Foo, warn: false` (no scope option)" do
      assert [_] = analyze("import Logger, warn: false")
    end

    test "flags multi-segment module aliases" do
      assert [_] = analyze("import MyAppWeb.SessionHelpers")
      assert [_] = analyze("import MyApp.Accounts.Query")
    end

    test "fires inside a module body" do
      source = ~S"""
      defmodule M do
        import Logger
        def go, do: debug("hi")
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.line == 2
    end
  end

  describe "check/2 — not flagged" do
    test "ignores `import Foo, only: [...]`" do
      assert [] = analyze("import Logger, only: [debug: 1, info: 1]")
    end

    test "ignores `import Foo, only: :functions`" do
      assert [] = analyze("import Foo, only: :functions")
    end

    test "ignores `import Foo, only: :macros`" do
      assert [] = analyze("import Foo, only: :macros")
    end

    test "ignores `import Foo, except: [...]`" do
      assert [] = analyze("import Logger, except: [warn: 1]")
    end

    test "ignores imports inside a quote block (macro internals)" do
      source = ~S"""
      defmacro using_logger do
        quote do
          import Logger
        end
      end
      """

      assert [] = analyze(source)
    end

    test "ignores an import inside a function body" do
      source = ~S"""
      defmodule M do
        import Logger

        def go do
          import Integer
          is_odd(1)
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.line == 2
    end

    test "ignores modules that are a DSL" do
      for module <- ~w(Config Bitwise Record Ecto.Query Ecto.Changeset Plug.Conn Plug.Test Mox Mock) do
        assert [] = analyze("import #{module}")
      end

      assert [] = analyze("import Phoenix.Component")
      assert [] = analyze("import Phoenix.LiveViewTest")
      assert [] = analyze("import Swoosh.TestAssertions")
      assert [_] = analyze("import Ecto.Queryable")
      assert [_] = analyze("import MyApp.Plug.Conn")
      assert [_] = analyze("import Phoenix.Router")
    end

    test "ignores framework modules documented to be imported whole" do
      for module <- ~w(Phoenix.Controller Phoenix.HTML Phoenix.LiveView Phoenix.LiveView.Router
            Phoenix.LiveDashboard.Router Oban.Web.Router Swoosh.Email Telemetry.Metrics Nx.Defn
            Pgvector.Ecto.Query) do
        assert [] = analyze("import #{module}"), "expected no finding for #{module}"
      end

      assert [_] = analyze("import Swoosh.Mailer")
      assert [_] = analyze("import MyApp.Telemetry.Metrics")
    end

    test "ignores modules under ExUnit" do
      assert [] = analyze("import ExUnit.CaptureLog")
      assert [] = analyze("import ExUnit.Assertions")
      assert [_] = analyze("import ExUnitHelpers")
    end

    test "ignores a multi-alias import when every module is a DSL" do
      assert [] = analyze("import Plug.{Conn, Test}")
      assert [] = analyze("import ExUnit.{Assertions, Callbacks}")
      assert [_] = analyze("import MyApp.{Factory, TestHelpers}")
      assert [_] = analyze("import Plug.{Conn, Router}")
    end

    test "ignores plain function calls and aliases" do
      assert [] = analyze("alias Foo.Bar")
      assert [] = analyze("Logger.debug(\"hi\")")
    end
  end

  describe "check/2 — Sourceror-parsed (production path)" do
    test "still flags `import Foo` under Sourceror parse" do
      assert [_] = analyze_sourceror("import Logger")
    end

    test "still allows `import Foo, only: [...]` under Sourceror parse" do
      assert [] = analyze_sourceror("import Logger, only: [debug: 1]")
    end
  end

  describe "check/2 — function components" do
    test "ignores a component module imported into a LiveView" do
      source = ~S"""
      defmodule MyAppWeb.DashboardLive do
        use MyAppWeb, :live_view

        import MyAppWeb.AppComponents
        import MyAppWeb.Components.Buttons
        import MyAppWeb.Dashboard.Components.KeyModal
        import MyAppWeb.SearchComponent
      end
      """

      assert [] = analyze(source)
      assert [] = analyze_sourceror(source)
    end

    test "ignores a component module imported into a Phoenix.Component module" do
      for use <- ["use Phoenix.Component", "use Phoenix.LiveComponent", "use Phoenix.LiveView, layout: nil"] do
        source = """
        defmodule MyAppWeb.Card do
          #{use}
          import MyAppWeb.CoreComponents
        end
        """

        assert [] = analyze(source), "expected no finding under #{use}"
      end
    end

    test "flags a helper module imported into a LiveView" do
      source = ~S"""
      defmodule MyAppWeb.DashboardLive do
        use MyAppWeb, :live_view

        import MyAppWeb.SessionHelpers
      end
      """

      assert [%{meta: %{line: 4}}] = analyze(source)
    end

    test "flags a component module imported into a module that renders no HEEx" do
      source = ~S"""
      defmodule MyApp.Reports do
        use GenServer

        import MyAppWeb.CoreComponents
      end
      """

      assert [_] = analyze(source)
      assert [_] = analyze("import MyAppWeb.CoreComponents")
    end

    test "judges a nested module by its own use" do
      source = ~S"""
      defmodule MyAppWeb.DashboardLive do
        use MyAppWeb, :live_view

        defmodule Export do
          import MyAppWeb.CoreComponents
        end
      end
      """

      assert [%{meta: %{line: 5}}] = analyze(source)
    end
  end

  describe "check/2 — test files" do
    @test_path [source_path: "test/my_app/accounts_test.exs"]

    test "ignores test-support modules named by convention" do
      for module <- ~w(MyApp.TestHelpers MyApp.SessionHelpers MyApp.AccountsFixtures MyApp.Factory) do
        assert [] = analyze("import #{module}", @test_path), "expected no finding for #{module}"
      end

      assert [] = analyze("import MyApp.{Factory, TestHelpers}", @test_path)
      assert [] = analyze("import MyApp.Factory", source_path: "test/support/hub_helpers.ex")
    end

    test "flags the same imports outside a test file" do
      assert [_] = analyze("import MyApp.TestHelpers", source_path: "lib/my_app/accounts.ex")
      assert [_] = analyze("import MyApp.Factory")
    end

    test "ignores the module under test" do
      source = ~S"""
      defmodule MyAppWeb.ViewHelpersTest do
        use ExUnit.Case, async: true
        import MyAppWeb.ViewHelpers
      end
      """

      assert [] = analyze(source, source_path: "test/my_app_web/view_helpers_test.exs")
    end

    test "flags another project module imported into a test" do
      source = ~S"""
      defmodule MyApp.AccountsTest do
        use MyApp.DataCase
        import MyApp.ConcurrencyCase
        import MyApp.Billing
        import MyApp.Accounts.Query
      end
      """

      assert [%{meta: %{line: 3}}, %{meta: %{line: 4}}, %{meta: %{line: 5}}] =
               analyze(source, @test_path)
    end
  end
end
