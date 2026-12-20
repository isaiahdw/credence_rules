defmodule CredenceRules.Pattern.BinaryToTermWithoutSafeTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.BinaryToTermWithoutSafe

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    BinaryToTermWithoutSafe.check(ast, opts)
  end

  describe "check/2 — flagged" do
    test "flags :erlang.binary_to_term/1" do
      source = ~S"""
      :erlang.binary_to_term(bin)
      """

      assert [issue] = analyze(source)
      assert issue.rule == :binary_to_term_without_safe
      assert issue.message =~ ":safe"
    end

    test "flags :erlang.binary_to_term/2 with opts that lack :safe" do
      source = ~S"""
      :erlang.binary_to_term(bin, [:used])
      """

      assert [_] = analyze(source)
    end

    test "flags :erlang.binary_to_term/2 with empty opts" do
      source = ~S"""
      :erlang.binary_to_term(bin, [])
      """

      assert [_] = analyze(source)
    end

    test "flags non-literal opts conservatively" do
      # We can't statically prove the variable includes :safe, so the rule
      # warns. If this turns out noisy, users can suppress per-line.
      source = ~S"""
      :erlang.binary_to_term(bin, opts)
      """

      assert [_] = analyze(source)
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag with [:safe]" do
      source = ~S"""
      :erlang.binary_to_term(bin, [:safe])
      """

      assert analyze(source) == []
    end

    test "does NOT flag with [:safe, :used]" do
      source = ~S"""
      :erlang.binary_to_term(bin, [:safe, :used])
      """

      assert analyze(source) == []
    end

    test "does NOT flag unrelated :erlang calls" do
      source = ~S"""
      :erlang.term_to_binary(term)
      """

      assert analyze(source) == []
    end

    test "does NOT flag a piped call with [:safe]" do
      assert analyze("payload |> :erlang.binary_to_term([:safe])") == []
    end

    test "does NOT flag test code" do
      source = ":erlang.binary_to_term(conn.resp_body)"

      assert analyze(source, source_path: "test/my_app_web/api_test.exs") == []
      assert analyze(source, source_path: "test/support/api_spec.ex") == []
      assert [_] = analyze(source, source_path: "lib/my_app_web/api.ex")
    end

    test "does NOT flag input read from the environment" do
      assert analyze(~S{System.fetch_env!("PARENT") |> Base.decode64!() |> :erlang.binary_to_term()}) == []
      assert analyze(~S|:erlang.binary_to_term(Base.decode64!(System.get_env("PARENT")))|) == []
      assert [_] = analyze(~S{body |> Base.decode64!() |> :erlang.binary_to_term()})
    end
  end

  describe "check/2 — message arity" do
    test "a piped call counts the piped value" do
      assert [issue] = analyze("payload |> :erlang.binary_to_term()")
      assert issue.message =~ "binary_to_term/1`"

      assert [issue] = analyze("payload |> :erlang.binary_to_term([:used])")
      assert issue.message =~ "binary_to_term/2`"
    end

    test "a capture reports its own arity" do
      assert [issue] = analyze("Enum.map(payloads, &:erlang.binary_to_term/1)")
      assert issue.message =~ "binary_to_term/1`"
    end
  end
end
