defmodule CredenceRules.Pattern.JasonDecodeAtomKeysTest do
  use ExUnit.Case, async: true

  alias CredenceRules.TestSupport.AnalyserFindings
  alias CredenceRules.Pattern.JasonDecodeAtomKeys

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    JasonDecodeAtomKeys.check(ast, [])
  end

  describe "check/2 — flagged" do
    test "flags Jason.decode!/2 with keys: :atoms" do
      assert [issue] = analyze("Jason.decode!(body, keys: :atoms)")
      assert issue.rule == :jason_decode_atom_keys
      assert issue.meta.line == 1
      assert issue.message =~ "Jason.decode!/2"
      assert issue.message =~ "keys: :atoms"
    end

    test "flags Jason.decode/2" do
      assert [%{meta: %{line: 1}}] = analyze("Jason.decode(body, keys: :atoms)")
    end

    test "flags the piped spelling" do
      source = ~S"""
      def parse(conn) do
        conn.body
        |> Jason.decode!(keys: :atoms)
        |> Map.fetch!(:data)
      end
      """

      assert [%{meta: %{line: 3}}] = analyze(source)
    end

    test "flags keys: :atoms among other options" do
      assert [_] = analyze("Jason.decode(body, strings: :copy, keys: :atoms)")
    end

    test "flags Poison.decode/2 and Poison.decode!/2" do
      source = ~S"""
      Poison.decode(body, keys: :atoms)
      body |> Poison.decode!(keys: :atoms)
      """

      assert [%{meta: %{line: 1}}, %{meta: %{line: 2}}] = analyze(source)
    end

    test "flags the Erlang decoders' atom options" do
      source = ~S"""
      :jsx.decode(body, labels: :atom)
      :jsone.decode(body, keys: :atom)
      """

      assert [%{meta: %{line: 1}, message: jsx}, %{meta: %{line: 2}}] = analyze(source)
      assert jsx =~ "labels: :atom"
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.Webhook do
        @moduledoc "Webhook payloads."

        def parse(body), do: Jason.decode!(body, keys: :atoms)
      end
      """

      assert [%{line: 4, severity: :high, confidence: :high}] =
               AnalyserFindings.for_rule(source, :jason_decode_atom_keys)
    end
  end

  describe "check/2 — not flagged" do
    test "ignores the existing-atom options" do
      source = ~S"""
      Jason.decode!(body, keys: :atoms!)
      Poison.decode(body, keys: :atoms!)
      :jsx.decode(body, labels: :existing_atom)
      :jsone.decode(body, keys: :existing_atom)
      """

      assert analyze(source) == []
    end

    test "ignores decoding to string keys" do
      source = ~S"""
      Jason.decode!(body)
      Jason.decode(body, keys: :strings)
      body |> Jason.decode!()
      """

      assert analyze(source) == []
    end

    test "ignores options that are not a literal keyword list" do
      source = ~S"""
      Jason.decode!(body, opts)
      Jason.decode!(body, decode_opts())
      """

      assert analyze(source) == []
    end

    test "ignores a key function" do
      assert analyze("Jason.decode!(body, keys: &String.to_existing_atom/1)") == []
    end

    test "ignores other functions and modules taking keys: :atoms" do
      source = ~S"""
      Jason.encode!(body, keys: :atoms)
      MyApp.Json.decode(body, keys: :atoms)
      """

      assert analyze(source) == []
    end
  end
end
