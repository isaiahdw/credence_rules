defmodule CredenceRules.Pattern.WeakTypeAssertionTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.WeakTypeAssertion
  alias CredenceRules.TestSupport.AnalyserFindings

  @path "test/my_app/accounts_test.exs"

  defp analyze(source) do
    source |> Code.string_to_quoted!() |> WeakTypeAssertion.check(source_path: @path)
  end

  defp in_test(body), do: analyze("test \"subject\" do\n#{body}\nend")

  describe "check/2 — flagged" do
    test "flags a type guard that is the only check on the value" do
      source = ~S"""
      test "lists users" do
        users = Accounts.list_users()
        assert is_list(users)
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :weak_type_assertion
      assert issue.meta.line == 3
      assert issue.message =~ "`assert is_list(users)` is the only check"
      assert issue.message =~ ~s(test "lists users")
      assert issue.message =~ "passes for any list"
    end

    test "flags each data type guard" do
      for guard <- ~w(is_map is_binary is_bitstring is_tuple is_atom is_boolean is_integer is_float is_number) do
        assert [issue] = in_test("value = Accounts.build()\nassert #{guard}(value)")
        assert issue.message =~ "assert #{guard}(value)"
      end
    end

    test "flags the empty map pattern" do
      assert [issue] = in_test("report = Reports.build(order)\nassert %{} = report")
      assert issue.message =~ "`assert %{} = report`"
      assert issue.message =~ "passes for every map"
    end

    test "flags a bare variable bound from a call" do
      assert [issue] = in_test("user = Accounts.get_user(1)\nassert user")
      assert issue.meta.line == 3
      assert issue.message =~ "passes for anything but `nil` and `false`"
    end

    test "flags a variable taken from the context" do
      source = ~S"""
      test "has a token", %{token: token} do
        assert is_binary(token)
      end
      """

      assert [%{meta: %{line: 2}}] = analyze(source)
    end

    test "reports one finding per variable" do
      body = ~S"""
      users = Accounts.list_users()
      posts = Blog.list_posts()
      assert is_list(users)
      assert is_list(posts)
      assert is_list(posts), "posts is a list"
      """

      assert [%{meta: %{line: 4}}, %{meta: %{line: 5}}] = in_test(body)
    end

    test "flags a guard with a failure message" do
      assert [_issue] = in_test("users = Accounts.list_users()\nassert is_list(users), \"a list\"")
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.AccountsTest do
        use MyApp.DataCase

        test "lists users" do
          users = Accounts.list_users()
          assert is_list(users)
        end
      end
      """

      assert [%{line: 6, severity: :low, confidence: :medium}] =
               AnalyserFindings.for_rule(source, :weak_type_assertion, source_path: @path)
    end
  end

  describe "check/2 — not flagged" do
    test "ignores a guard next to a stronger assertion on the variable" do
      for stronger <- [
            "assert users == []",
            "assert [%{name: \"Ada\"}] = users",
            "assert length(users) == 2",
            "assert :ada in users",
            "refute Enum.empty?(users)",
            "assert_lists_equal(users, [])"
          ] do
        assert in_test("users = Accounts.list_users()\nassert is_list(users)\n#{stronger}") == []
      end
    end

    test "ignores a variable that the test uses again" do
      body = ~S"""
      token = Accounts.sign(user)
      assert is_binary(token)
      assert {:ok, _claims} = Accounts.verify(token)
      """

      assert in_test(body) == []
      assert in_test("users = Accounts.list_users()\nassert is_list(users)\nEnum.each(users, &check/1)") == []

      assert in_test(
               "report = Reports.build()\nassert is_map(report)\ntotal = report.total\nassert total == 3"
             ) == []
    end

    test "ignores a variable bound by an asserted pattern" do
      body = ~S"""
      assert {:ok, token} = Accounts.sign(user)
      assert is_binary(token)
      """

      assert in_test(body) == []
    end

    test "ignores guards on opaque values" do
      for guard <- ~w(is_pid is_reference is_port is_function) do
        assert in_test("value = Worker.start()\nassert #{guard}(value)") == []
      end

      assert in_test("callback = Worker.callback()\nassert is_function(callback, 2)") == []
    end

    test "ignores nil checks and struct guards" do
      assert in_test("user = Accounts.get_user(1)\nassert is_nil(user)") == []
      assert in_test("user = Accounts.get_user(1)\nassert is_struct(user, User)") == []
    end

    test "ignores patterns with a key or an element" do
      assert in_test("report = Reports.build()\nassert %{total: _} = report") == []
      assert in_test("users = Accounts.list_users()\nassert [_ | _] = users") == []
      assert in_test("user = Accounts.get_user(1)\nassert %User{} = user") == []
    end

    test "ignores a bare variable that holds a yes/no answer" do
      assert in_test("valid = Changeset.valid?(changeset)\nassert valid") == []
      assert in_test("valid = changeset |> Changeset.valid?()\nassert valid") == []
      assert in_test("same = Accounts.count() == 2\nassert same") == []
      assert in_test("admin? = Accounts.admin(user)\nassert admin?") == []
      assert in_test("done = true\nassert done") == []
    end

    test "ignores a bare variable with no call binding in the test" do
      source = ~S"""
      test "has a user", %{user: user} do
        assert user
      end

      test "unwraps a user" do
        {:ok, user} = Accounts.fetch_user(1)
        assert user
      end
      """

      assert analyze(source) == []
    end

    test "ignores guards on expressions and combined guards" do
      assert in_test("result = Importer.run()\nassert is_list(result.rows)") == []
      assert in_test("assert is_list(Accounts.list_users())") == []
      assert in_test("users = Accounts.list_users()\nassert is_list(users) and users != []") == []
    end

    test "ignores refute on a guard" do
      assert in_test("users = Accounts.list_users()\nrefute is_list(users)") == []
    end

    test "ignores an assertion outside a test block" do
      source = ~S"""
      defp check_users do
        users = Accounts.list_users()
        assert is_list(users)
      end
      """

      assert analyze(source) == []
    end
  end
end
