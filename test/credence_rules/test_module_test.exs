defmodule CredenceRules.TestModuleTest do
  use ExUnit.Case, async: true

  alias CredenceRules.TestModule

  doctest TestModule

  defp parse(source), do: Code.string_to_quoted!(source)

  describe "exunit_file?/1" do
    test "true for `use ExUnit.Case`" do
      source = ~S"""
      defmodule MyTest do
        use ExUnit.Case
        test "x", do: :ok
      end
      """

      assert TestModule.exunit_file?(parse(source))
    end

    test "true for `use ExUnit.Case, async: true`" do
      source = ~S"""
      defmodule MyTest do
        use ExUnit.Case, async: true
      end
      """

      assert TestModule.exunit_file?(parse(source))
    end

    test "true for `use ExUnit.CaseTemplate`" do
      source = ~S"""
      defmodule MyAppCase do
        use ExUnit.CaseTemplate
      end
      """

      assert TestModule.exunit_file?(parse(source))
    end

    test "false for a module with a custom `test/2` DSL macro" do
      source = ~S"""
      defmodule MyDsl do
        defmacro test(name, opts), do: nil
        test "in DSL", do: :ok
      end
      """

      refute TestModule.exunit_file?(parse(source))
    end

    test "false for a module that uses Phoenix.ConnTest but not ExUnit.Case directly" do
      # This is the DSL-overlap case the gate guards against: a
      # test-adjacent module with `test/2`-shaped macros but without
      # the canonical ExUnit declaration.
      source = ~S"""
      defmodule MyAppWeb.SomeCase do
        use Phoenix.ConnTest
      end
      """

      refute TestModule.exunit_file?(parse(source))
    end

    test "false for plain lib code" do
      refute TestModule.exunit_file?(parse("defmodule MyApp.Foo do\nend"))
    end
  end

  describe "test_file?/2" do
    test "true for a `_test.exs` path without `use ExUnit.Case`" do
      ast = parse("defmodule MyAppWeb.PageLiveTest do\n  use MyAppWeb.ConnCase\nend")

      assert TestModule.test_file?(ast, source_path: "test/my_app_web/live/page_live_test.exs")
    end

    test "true for an ExUnit module at any path" do
      ast = parse("defmodule MyTest do\n  use ExUnit.Case\nend")

      assert TestModule.test_file?(ast, source_path: "lib/my_app/embedded.ex")
      assert TestModule.test_file?(ast, [])
    end

    test "false for library code and test support files" do
      ast = parse("defmodule MyApp.Factory do\nend")

      refute TestModule.test_file?(ast, source_path: "lib/my_app/factory.ex")
      refute TestModule.test_file?(ast, source_path: "test/support/factory.ex")
      refute TestModule.test_file?(ast, source_path: "test/test_helper.exs")
      refute TestModule.test_file?(ast, [])
    end
  end

  describe "tests/2" do
    @source ~S"""
    defmodule MyTest do
      use ExUnit.Case

      test "plain" do
        assert run() == 1
      end

      describe "nested" do
        test "with context", %{conn: conn} do
          assert get(conn, "/")
        end
      end

      test "one-liner", do: assert(run())
      test "not implemented"
      test "generated #{1 + 1}" do
        assert true
      end
    end
    """

    test "lists each test with its name, line, context and body" do
      assert [plain, with_context, one_liner] = TestModule.tests(parse(@source), [])

      assert %{name: "plain", line: 4, context: nil} = plain
      assert {:assert, _, [{:==, _, _}]} = plain.body

      assert %{name: "with context", line: 9} = with_context
      assert {:%{}, _, [conn: {:conn, _, _}]} = with_context.context

      assert %{name: "one-liner", line: 14, context: nil, body: {:assert, _, _}} = one_liner
    end

    test "reads a Sourceror AST with literal wrappers removed" do
      ast = @source |> Sourceror.parse_string!() |> CredenceRules.SourcerorAst.unwrap_literals()

      assert ["plain", "with context", "one-liner"] =
               ast |> TestModule.tests([]) |> Enum.map(& &1.name)
    end

    test "returns no tests for a file that is not test code" do
      source = ~S"""
      defmodule MyDsl do
        test "in DSL" do
          :ok
        end
      end
      """

      assert TestModule.tests(parse(source), source_path: "lib/my_dsl.ex") == []
      assert [%{name: "in DSL"}] = TestModule.tests(parse(source), source_path: "test/my_dsl_test.exs")
    end
  end

  describe "calls/1" do
    defp kinds(source), do: for(call <- TestModule.calls(parse(source)), do: {call.kind, call.name})

    test "classifies assertions, Kernel calls, local calls and remote calls" do
      assert kinds("assert_receive {:done, id}") == [assertion: :assert_receive]
      assert kinds("refute_valid(changeset)") == [assertion: :refute_valid]
      assert kinds("flunk(\"no\")") == [assertion: :flunk]
      assert kinds("length(build_list(3))") == [kernel: :length, local: :build_list]
      assert kinds("Accounts.get!(id)") == [remote: :get!]
      assert kinds(":ets.lookup(tab, key)") == [remote: :lookup]
    end

    test "records the target module, arguments and line of a call" do
      assert [%{module: [:MyApp, :Accounts], args: [1], line: 1}] =
               TestModule.calls(parse("MyApp.Accounts.get(1)"))

      assert [%{module: :ets, name: :new}] = TestModule.calls(parse(":ets.new(:t, [])"))
      assert [%{module: nil, name: :run}] = TestModule.calls(parse("mod.run(1)"))
      assert [%{module: nil, name: :helper, args: [1, 2]}] = TestModule.calls(parse("helper(1, 2)"))
    end

    test "leaves out field access, anonymous-function calls and variables" do
      assert kinds("user.name") == []
      assert kinds("callback.(1)") == []
      assert kinds("user") == []
    end

    test "counts a zero-argument remote call written without parentheses" do
      assert kinds("Accounts.count") == [remote: :count]
    end
  end

  describe "assertion_name?/1 and kernel_name?/1" do
    test "assertion names cover ExUnit macros and the assert_/refute_ prefixes" do
      for name <- [:assert, :refute, :flunk, :catch_exit, :assert_raise, :assert_redirected_to, :refute_push] do
        assert TestModule.assertion_name?(name), "expected #{name} to be an assertion"
      end

      refute TestModule.assertion_name?(:assertion)
      refute TestModule.assertion_name?(:render)
    end

    test "Kernel names cover functions, macros, operators and special forms" do
      for name <- [:length, :if, :==, :|>, :fn, :case, :sigil_r, :%{}, :->] do
        assert TestModule.kernel_name?(name), "expected #{name} to be a Kernel name"
      end

      refute TestModule.kernel_name?(:render)
      refute TestModule.kernel_name?(:assert)
    end
  end

  describe "asserts?/1" do
    test "true when the code contains an assertion at any depth" do
      assert TestModule.asserts?(parse("Enum.each(xs, fn x -> assert x > 0 end)"))
      assert TestModule.asserts?(parse("flunk(\"unreachable\")"))
      refute TestModule.asserts?(parse("Enum.each(xs, &IO.inspect/1)"))
    end
  end

  describe "application_call?/1 and calls_application?/1" do
    test "local helpers and non-stdlib modules are application calls" do
      assert TestModule.calls_application?(parse("build_user()"))
      assert TestModule.calls_application?(parse("MyApp.Accounts.list()"))
      assert TestModule.calls_application?(parse("assert Enum.map(xs, &Accounts.name/1) == []"))
    end

    test "assertions, Kernel, the standard library, Erlang and computed targets are not" do
      refute TestModule.calls_application?(parse("assert length(Enum.map(xs, & &1)) == 1"))
      refute TestModule.calls_application?(parse("ExUnit.CaptureLog.capture_log(fn -> :ok end)"))
      refute TestModule.calls_application?(parse("Logger.info(System.get_env(\"HOME\"))"))
      refute TestModule.calls_application?(parse(":ets.new(:t, [])"))
      refute TestModule.calls_application?(parse("mod.run()"))
    end
  end

  describe "variables/1" do
    test "lists every occurrence in source order and skips calls" do
      assert TestModule.variables(parse("user = build(attrs); check(user, attrs)")) ==
               [:user, :attrs, :user, :attrs]
    end

    test "is empty for code without variables" do
      assert TestModule.variables(parse("assert 1 + 1 == 2")) == []
      assert TestModule.variables(nil) == []
    end
  end
end
