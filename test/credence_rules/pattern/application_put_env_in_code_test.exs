defmodule CredenceRules.Pattern.ApplicationPutEnvInCodeTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.ApplicationPutEnvInCode

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    ApplicationPutEnvInCode.check(ast, opts)
  end

  defp analyze_sourceror(source) do
    {:ok, ast} = Sourceror.parse_string(source)
    ApplicationPutEnvInCode.check(ast, [])
  end

  describe "check/2 — flagged" do
    test "flags Application.put_env/3" do
      assert [issue] = analyze(~S"Application.put_env(:my_app, :k, :v)")
      assert issue.rule == :application_put_env_in_code
      assert issue.message =~ "Application.put_env"
    end

    test "flags Application.put_env/2 (2-arity form for keyword updates)" do
      assert [_] = analyze(~S"Application.put_env(:my_app, k: :v)")
    end

    test "flags Application.put_all_env" do
      assert [_] = analyze(~S"Application.put_all_env([{:my_app, [k: :v]}])")
    end

    test "flags Application.delete_env" do
      assert [_] = analyze(~S"Application.delete_env(:my_app, :k)")
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag Application.get_env / fetch_env" do
      assert analyze(~S"Application.get_env(:my_app, :k)") == []
      assert analyze(~S"Application.fetch_env!(:my_app, :k)") == []
    end

    test "does NOT flag put_env on another module" do
      assert analyze(~S"OtherModule.put_env(:k, :v)") == []
    end

    test "does NOT flag put_env inside a Mix.Task" do
      # Mix tasks are CLI entry points whose explicit purpose can
      # legitimately include mutating Application config.
      source = ~S"""
      defmodule Mix.Tasks.Interop.Commission do
        use Mix.Task

        def run(_args) do
          Application.put_env(:my_app, :handler, MyApp.Handler)
          :ok
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag put_env inside an ExUnit.Case (test setup pattern)" do
      # `setup do Application.put_env(...) end` paired with `on_exit/1`
      # is the standard test-override pattern. Scoped to the case;
      # not the hidden-mutation smell this rule targets.
      source = ~S"""
      defmodule MyApp.WorkerTest do
        use ExUnit.Case, async: false

        setup do
          original = Application.get_env(:my_app, :handler)
          Application.put_env(:my_app, :handler, MyApp.TestHandler)
          on_exit(fn -> Application.put_env(:my_app, :handler, original) end)
          :ok
        end
      end
      """

      assert analyze(source) == []
    end

    test "DOES flag put_env in a non-Mix-task module" do
      source = ~S"""
      defmodule MyApp.Worker do
        def configure(mod) do
          Application.put_env(:my_app, :adapter, mod)
        end
      end
      """

      assert [_] = analyze(source)
    end
  end

  # Production parses via Sourceror, which wraps the `:do` key.
  # The Mix.Task exemption used to silently misfire because the
  # destructure `[{:do, body}]` never matched Sourceror's AST.
  describe "check/2 — Sourceror-parsed (production path)" do
    test "exemption fires for Mix.Task under Sourceror parse" do
      source = ~S"""
      defmodule Mix.Tasks.Interop.Commission do
        use Mix.Task

        def run(_args) do
          Application.put_env(:my_app, :thread_enabled, false)
          :ok
        end
      end
      """

      assert analyze_sourceror(source) == []
    end

    test "exemption fires for ExUnit.Case under Sourceror parse" do
      source = ~S"""
      defmodule MyApp.WorkerTest do
        use ExUnit.Case, async: false

        setup do
          Application.put_env(:my_app, :handler, MyApp.TestHandler)
          :ok
        end
      end
      """

      assert analyze_sourceror(source) == []
    end

    test "still flags put_env in a non-exempt module under Sourceror parse" do
      source = ~S"""
      defmodule MyApp.Worker do
        def configure(mod) do
          Application.put_env(:my_app, :adapter, mod)
        end
      end
      """

      assert [_] = analyze_sourceror(source)
    end
  end

  describe "check/2 — file path" do
    @case_template_test ~S"""
    defmodule MyAppWeb.PageControllerTest do
      use MyAppWeb.ConnCase

      setup do
        Application.put_env(:my_app, :adapter, FakeAdapter)
        :ok
      end
    end
    """

    test "does NOT flag a test module that uses a project case template" do
      assert analyze(@case_template_test, source_path: "test/my_app_web/page_controller_test.exs") ==
               []
    end

    test "does NOT flag a helper under test/support" do
      source = ~S"""
      defmodule MyApp.TestHelpers do
        def put_adapter(mod), do: Application.put_env(:my_app, :adapter, mod)
      end
      """

      assert analyze(source, source_path: "test/support/test_helpers.ex") == []
    end

    test "does NOT flag test/test_helper.exs" do
      assert analyze(~S"Application.put_env(:my_app, :adapter, Fake)",
               source_path: "test/test_helper.exs"
             ) == []
    end

    test "does NOT flag a script outside test" do
      assert analyze(~S"Application.put_env(:kernel, :inet_dist_listen_min, 9000)",
               source_path: "rel/overlays/bin/start.exs"
             ) == []
    end

    test "DOES flag the same module body under lib" do
      assert [_] = analyze(@case_template_test, source_path: "lib/my_app_web/page_controller.ex")
    end
  end

  describe "check/2 — boot and entry points" do
    test "does NOT flag a module that uses Application" do
      source = ~S"""
      defmodule MyApp.Application do
        use Application

        def start(_type, _args) do
          expand_tmp_dir()
          Supervisor.start_link([], strategy: :one_for_one)
        end

        defp expand_tmp_dir do
          Application.put_env(:my_app, :tmp_dir, Path.expand("tmp"))
        end
      end
      """

      assert analyze(source) == []
      assert analyze_sourceror(source) == []
    end

    test "does NOT flag a function that also starts the application" do
      for start <- [
            "{:ok, _} = Application.ensure_all_started(:my_app)",
            ":ok = Application.ensure_started(:my_app)",
            ":ok = Application.start(:my_app)",
            ~S|Mix.Task.run("app.start")|
          ] do
        source = """
        defmodule MyApp.Release do
          defp start_app do
            Application.put_env(:my_app, :serve, false)
            #{start}
          end
        end
        """

        assert analyze(source) == [], "expected no finding with #{start}"
        assert analyze_sourceror(source) == [], "expected no finding with #{start}"
      end
    end

    test "flags a function beside the one that starts the application" do
      source = ~S"""
      defmodule MyApp.Release do
        def migrate do
          {:ok, _} = Application.ensure_all_started(:my_app)
        end

        def pause(flag) do
          Application.put_env(:my_app, :paused, flag)
        end
      end
      """

      assert [%{meta: %{line: 7}}] = analyze(source)
    end

    test "flags a function that starts a task, not the application" do
      source = ~S"""
      defmodule MyApp.Worker do
        def run(mod) do
          Application.put_env(:my_app, :adapter, mod)
          Mix.Task.run("compile")
          Task.start(fn -> :ok end)
        end
      end
      """

      assert [_] = analyze(source)
    end

    test "does NOT flag the body of an escript main/1" do
      source = ~S"""
      defmodule MyApp.CLI do
        def main(args) when is_list(args) do
          Application.put_env(:elixir, :ansi_enabled, true)
          run(args)
        end
      end
      """

      assert analyze(source) == []
      assert analyze_sourceror(source) == []
    end

    test "flags main with another arity" do
      source = ~S"""
      defmodule MyApp.Page do
        def main(conn, flag) do
          Application.put_env(:my_app, :flag, flag)
          conn
        end
      end
      """

      assert [_] = analyze(source)
    end

    test "does NOT flag a call with persistent: true" do
      assert analyze(~S"Application.put_env(:my_app, :port, 0, persistent: true)") == []
      assert analyze(~S"Application.put_all_env(entries, persistent: true)") == []
      assert analyze_sourceror(~S"Application.put_env(:my_app, :port, 0, persistent: true)") == []
      assert analyze(~S"entries |> Application.put_all_env(persistent: true)") == []
    end

    test "flags a piped call and reports its full arity" do
      assert [issue] = analyze(~S"entries |> Application.put_all_env()")
      assert issue.message =~ "put_all_env/1"

      assert [issue] = analyze(~S":my_app |> Application.put_env(:port, 0)")
      assert issue.message =~ "put_env/3"
    end

    test "flags a call with another option or persistent: false" do
      assert [_] = analyze(~S"Application.put_env(:my_app, :port, 0, timeout: 100)")
      assert [_] = analyze(~S"Application.put_env(:my_app, :port, 0, persistent: false)")
      assert [_] = analyze(~S"Application.put_env(:my_app, persistent: true)")
    end
  end
end
