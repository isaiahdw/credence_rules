defmodule CredenceRules.Pattern.StructModifiedBeforeChangesetTest do
  use ExUnit.Case, async: true

  alias CredenceRules.TestSupport.AnalyserFindings
  alias CredenceRules.Pattern.StructModifiedBeforeChangeset

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    StructModifiedBeforeChangeset.check(ast, [])
  end

  describe "check/2 — flagged" do
    test "flags a struct update piped into a changeset" do
      source = ~S"""
      def assign_account(user, account, params) do
        %{user | account_id: account.id}
        |> User.changeset(params)
        |> Repo.update()
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :struct_modified_before_changeset
      assert issue.meta.line == 3
      assert issue.message =~ "a struct update"
    end

    test "flags a nested struct update" do
      assert [%{meta: %{line: 1}}] = analyze("User.changeset(%{user | role: :admin}, params)")
    end

    test "flags a typed struct update" do
      assert [_] = analyze("User.changeset(%User{user | role: :admin}, params)")
    end

    test "flags Map.put/3, nested and piped" do
      source = ~S"""
      User.changeset(Map.put(user, :role, :admin), params)
      user |> Map.put(:role, :admin) |> User.changeset(params)
      """

      assert [%{meta: %{line: 1}, message: message}, %{meta: %{line: 2}}] = analyze(source)
      assert message =~ "Map.put/3"
    end

    test "flags Map.merge/2" do
      assert [%{message: message}] =
               analyze("user |> Map.merge(%{role: :admin}) |> User.changeset(params)")

      assert message =~ "Map.merge/2"
    end

    test "flags struct/2 and struct!/2 on existing data" do
      source = ~S"""
      User.changeset(struct(user, role: :admin), params)
      user |> struct!(role: :admin) |> User.changeset(params)
      """

      assert [%{meta: %{line: 1}}, %{meta: %{line: 2}}] = analyze(source)
    end

    test "flags a local changeset call and a one-argument call" do
      source = ~S"""
      def update(user, params), do: changeset(%{user | touched: true}, params)
      def touch(user), do: %{user | touched: true} |> changeset()
      """

      assert [%{meta: %{line: 1}}, %{meta: %{line: 2}}] = analyze(source)
    end

    test "flags a changeset on a fully qualified module" do
      assert [_] = analyze("MyApp.Accounts.User.changeset(%{user | role: :admin}, params)")
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.Accounts do
        @moduledoc "Account updates."

        def promote(user, params) do
          User.changeset(%{user | role: :admin}, params)
        end
      end
      """

      assert [%{line: 5, severity: :high, confidence: :medium}] =
               AnalyserFindings.for_rule(source, :struct_modified_before_changeset)
    end
  end

  describe "check/2 — not flagged" do
    test "ignores a struct literal" do
      source = ~S"""
      %User{account_id: id} |> User.changeset(params)
      User.changeset(%User{}, params)
      """

      assert analyze(source) == []
    end

    test "ignores a plain variable, a field access and a call" do
      source = ~S"""
      User.changeset(user, params)
      user |> User.changeset(params)
      User.changeset(socket.assigns.user, params)
      User.changeset(Repo.get!(User, id), params)
      """

      assert analyze(source) == []
    end

    test "ignores builders that start from a struct literal or a module" do
      source = ~S"""
      User.changeset(Map.put(%User{}, :role, :admin), params)
      User.changeset(Map.merge(%User{}, defaults), params)
      User.changeset(struct(User, defaults), params)
      __MODULE__ |> struct!(defaults) |> changeset(params)
      """

      assert analyze(source) == []
    end

    test "ignores an update in the params position" do
      source = ~S"""
      User.changeset(user, %{params | "role" => "admin"})
      User.changeset(user, Map.put(params, "role", "admin"))
      """

      assert analyze(source) == []
    end

    test "ignores a string key written onto a params map" do
      source = ~S"""
      changeset(Map.put(socket.assigns.changeset.params, "name", name))
      changeset(Map.merge(params, %{"name" => name}))
      """

      assert [] = analyze(source)
      assert [_] = analyze("changeset(Map.merge(user, %{name: name}))")
    end

    test "ignores changeset functions with another name" do
      source = ~S"""
      User.registration_changeset(%{user | role: :admin}, params)
      Ecto.Changeset.change(%{user | role: :admin})
      """

      assert analyze(source) == []
    end

    test "ignores other Map functions" do
      assert analyze("User.changeset(Map.take(user, [:id]), params)") == []
    end
  end
end
