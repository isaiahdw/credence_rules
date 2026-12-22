defmodule CredenceRules.Pattern.ManagerServiceModuleNameTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.ManagerServiceModuleName

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    ManagerServiceModuleName.check(ast, opts)
  end

  describe "check/2 — flagged" do
    test "flags Foo.Manager" do
      assert [issue] =
               analyze(~S"""
               defmodule MyApp.UserManager do
               end
               """)

      assert issue.rule == :manager_service_module_name
      assert issue.message =~ "Manager"
    end

    test "flags Foo.Service, Foo.Helper(s), Foo.Util(s), Foo.Handler, Foo.Common, Foo.Shared" do
      for suffix <- ~w(Service Helper Helpers Util Utils Handler Common Shared) do
        source = "defmodule MyApp.Things#{suffix} do\nend\n"
        assert [issue] = analyze(source), "expected to flag suffix `#{suffix}`"
        assert issue.message =~ suffix
      end
    end

    test "flags deeply nested module name" do
      assert [_] =
               analyze(~S"""
               defmodule MyApp.Auth.PermissionsManager do
               end
               """)
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag an allowed module" do
      source = ~S"""
      defmodule Legacy.UserManager do
      end
      """

      assert analyze(source, allowed_modules: [Legacy.UserManager]) == []
    end

    test "does NOT flag a behaviour module (defines @callback)" do
      source = ~S"""
      defmodule MyApp.Interaction.CommandHandler do
        @callback handle(map()) :: :ok | {:error, term()}
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a behaviour module defining @macrocallback" do
      source = ~S"""
      defmodule MyApp.PluginService do
        @macrocallback init(opts :: term()) :: Macro.t()
      end
      """

      assert analyze(source) == []
    end

    test "still flags a suffixed module with no callback declaration" do
      assert [_] = analyze("defmodule FooHandler do\n  def handle(x), do: x\nend\n")
    end

    test "does NOT flag idiomatic noun names" do
      assert analyze("defmodule MyApp.User do\nend\n") == []
      assert analyze("defmodule MyApp.Auction.Bid do\nend\n") == []
    end

    test "does NOT flag idiomatic verb names" do
      assert analyze("defmodule MyApp.Encode do\nend\n") == []
      assert analyze("defmodule MyApp.Render do\nend\n") == []
    end

    test "respects custom forbidden_suffixes" do
      # Override the default list: only `Helpers` is forbidden here.
      assert analyze("defmodule MyApp.UserManager do\nend\n",
               forbidden_suffixes: ["Helpers"]
             ) == []

      assert [_] =
               analyze("defmodule MyApp.UserHelpers do\nend\n",
                 forbidden_suffixes: ["Helpers"]
               )
    end
  end

  describe "check/2 — Phoenix helpers, test code, logger handlers" do
    test "does NOT flag the generated ErrorHelpers module" do
      assert [] = analyze("defmodule MyAppWeb.ErrorHelpers do\n  def translate(e), do: e\nend\n")
    end

    test "does NOT flag a *Helpers module under a *Web namespace" do
      assert [] = analyze("defmodule MyAppWeb.ViewHelpers do\n  def f, do: 1\nend\n")
      assert [] = analyze("defmodule MyAppWeb.Helpers.AdminHelpers do\n  def f, do: 1\nend\n")
    end

    test "flags a *Helpers module outside a *Web namespace" do
      assert [_] = analyze("defmodule MyApp.RepoHelpers do\n  def f, do: 1\nend\n")
    end

    test "flags another suffix under a *Web namespace" do
      assert [_] = analyze("defmodule MyAppWeb.SessionManager do\n  def f, do: 1\nend\n")
    end

    test "does NOT flag a module in a test file" do
      source = "defmodule MyApp.TestHelpers do\n  def f, do: 1\nend\n"

      assert [] = analyze(source, source_path: "test/support/test_helpers.ex")
      assert [_] = analyze(source, source_path: "lib/my_app/test_helpers.ex")
    end

    test "does NOT flag a :logger handler" do
      source = ~S"""
      defmodule MyApp.LoggerGLHandler do
        def log(%{meta: meta} = event, %{formatter: formatter}) do
          send(meta.gl, {event, formatter})
        end
      end
      """

      assert [] = analyze(source)
    end

    test "flags a Handler module without log/2" do
      assert [_] = analyze("defmodule MyApp.Proxy.Handler do\n  def serve(conn), do: conn\nend\n")
    end
  end

  describe "check/2 — process managers" do
    test "does NOT flag a GenServer Manager that handles :DOWN" do
      source = ~S"""
      defmodule MyApp.Runtime.NodeManager do
        use GenServer

        def init(opts), do: {:ok, opts}

        def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
          {:noreply, Map.delete(state, pid)}
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a GenServer Manager that handles :EXIT under a guard" do
      source = ~S"""
      defmodule MyApp.WorkerManager do
        use GenServer, restart: :temporary

        def handle_info({:EXIT, pid, _reason} = _message, state) when is_pid(pid) do
          {:noreply, state}
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a supervisor named Manager" do
      source = ~S"""
      defmodule MyApp.PoolManager do
        use DynamicSupervisor

        def init(_arg), do: DynamicSupervisor.init(strategy: :one_for_one)
      end
      """

      assert analyze(source) == []
    end

    test "flags a GenServer Manager that only holds state" do
      source = ~S"""
      defmodule MyApp.NotebookManager do
        use GenServer

        def init(_opts), do: {:ok, []}
        def handle_call(:recent, _from, state), do: {:reply, state, state}
        def handle_info({:deleted, id}, state), do: {:noreply, List.delete(state, id)}
      end
      """

      assert [issue] = analyze(source)
      assert issue.message =~ "Manager"
    end

    test "flags a Manager that handles :DOWN outside a process module" do
      source = ~S"""
      defmodule MyApp.JobManager do
        def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}
      end
      """

      assert [_] = analyze(source)
    end

    test "flags a GenServer Service that handles :DOWN" do
      source = ~S"""
      defmodule MyApp.BillingService do
        use GenServer

        def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}
      end
      """

      assert [_] = analyze(source)
    end
  end
end
