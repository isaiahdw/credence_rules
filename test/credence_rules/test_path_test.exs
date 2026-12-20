defmodule CredenceRules.TestPathTest do
  use ExUnit.Case, async: true

  alias CredenceRules.TestPath

  doctest CredenceRules.TestPath

  describe "test_file?/1" do
    test "is true for a file under a test directory" do
      assert TestPath.test_file?(source_path: "test/support/fake_client.ex")
      assert TestPath.test_file?(source_path: "apps/core/test/core/user_test.exs")
    end

    test "is true for a *_test.exs file anywhere" do
      assert TestPath.test_file?(source_path: "lib/my_app/inline_test.exs")
    end

    test "is false for library code" do
      refute TestPath.test_file?(source_path: "lib/my_app/user.ex")
      refute TestPath.test_file?(source_path: "lib/my_app/test_helpers.ex")
      refute TestPath.test_file?(source_path: "lib/my_app/latest/user.ex")
    end

    test "is false without a path" do
      refute TestPath.test_file?([])
      refute TestPath.test_file?(source_path: nil)
    end
  end
end
