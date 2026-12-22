defmodule CredenceRules.Pattern.IoInspectInLibTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.IoInspectInLib

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    IoInspectInLib.check(ast, opts)
  end

  describe "check/2 — flagged" do
    test "flags IO.inspect/1" do
      assert [issue] = analyze(~S"IO.inspect(value)")
      assert issue.rule == :io_inspect_in_lib
      assert issue.message =~ "Logger.debug"
    end

    test "flags IO.inspect/2 with label" do
      assert [_] = analyze(~S|IO.inspect(value, label: "tag")|)
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag IO.puts" do
      assert analyze(~S|IO.puts("done")|) == []
    end

    test "does NOT flag IO.write" do
      assert analyze(~S"IO.write(:stderr, msg)") == []
    end
  end

  describe "check/2 — test files" do
    test "does NOT flag a file under test" do
      assert analyze(~S"IO.inspect(device, value, [])",
               source_path: "test/my_app/io_proxy_test.exs"
             ) == []

      assert analyze(~S"IO.inspect(value)", source_path: "test/support/factory.ex") == []
    end

    test "does NOT flag a module that uses ExUnit.Case" do
      source = ~S"""
      defmodule MyApp.ProxyTest do
        use ExUnit.Case

        test "inspects", do: IO.inspect(:value)
      end
      """

      assert analyze(source) == []
    end

    test "flags the same call under lib" do
      assert [_] = analyze(~S"IO.inspect(value)", source_path: "lib/my_app/io_proxy.ex")
    end
  end
end
