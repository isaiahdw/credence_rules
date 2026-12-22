defmodule CredenceRules.Pattern.DefIsPrefixTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.DefIsPrefix

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    DefIsPrefix.check(ast, [])
  end

  describe "check/2 — flagged" do
    test "flags `def is_valid?`" do
      assert [issue] = analyze(~S"def is_valid?(x), do: x > 0")
      assert issue.rule == :def_is_prefix
      assert issue.message =~ "valid?"
      assert issue.message =~ "defguard"
    end

    test "flags `def is_valid` (no question mark)" do
      assert [issue] = analyze(~S"def is_valid(x), do: x > 0")
      # The suggestion adds a trailing question mark.
      assert issue.message =~ "valid?"
    end

    test "flags `defp` and prints it as `defp`" do
      assert [issue] = analyze(~S"defp is_internal?(x), do: x > 0")
      assert issue.message =~ "`defp is_internal?`"
    end

    test "reports a multi-clause function once, at its first clause" do
      source = ~S"""
      def is_admin(%{role: :admin}), do: true
      def is_admin(%{role: :owner}), do: true
      def is_admin(_), do: false
      def is_admin(user, org), do: member?(user, org)
      """

      assert [first, second] = analyze(source)
      assert first.meta.line == 1
      assert second.meta.line == 4
    end

    test "offers a defguard without the ? and with the function's parameters" do
      assert [issue] =
               analyze(~S"def is_adult?(user, limit), do: user.age >= limit and not is_nil(user.name)")

      assert issue.message =~ "`defguard is_adult(user, limit) when …`"
    end

    test "offers only the ? name when the body is not guard-safe" do
      assert [issue] = analyze(~S"def is_path?(path), do: File.exists?(path)")
      assert issue.message =~ "`path?`"
      refute issue.message =~ "convert to"

      assert [issue] = analyze(~S"def is_fresh(cert), do: cert.not_after > now()")
      refute issue.message =~ "convert to"
    end

    test "offers only the ? name for several clauses or a pattern argument" do
      assert [issue] = analyze(~S"def is_admin(%{role: role}), do: role == :admin")
      refute issue.message =~ "convert to"
    end

    test "flags inside a defmodule" do
      source = ~S"""
      defmodule Foo do
        def is_thing?(x), do: x
      end
      """

      assert [_] = analyze(source)
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag defguard" do
      assert analyze(~S"defguard is_valid(x) when x > 0") == []
    end

    test "does NOT flag a function not starting with `is_`" do
      assert analyze(~S"def valid?(x), do: x > 0") == []
    end

    test "does NOT flag the stdlib-style allowlist (defensive)" do
      # If someone defines `def is_list` etc., that's overshadowing
      # builtins and probably an error in its own right — but this
      # rule's allowlist exempts the names so it doesn't double-fire
      # with whatever other rule catches that.
      assert analyze(~S"def is_list(x), do: x") == []
    end
  end
end
