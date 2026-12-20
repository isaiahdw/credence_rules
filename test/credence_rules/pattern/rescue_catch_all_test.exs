defmodule CredenceRules.Pattern.RescueCatchAllTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.RescueCatchAll

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    RescueCatchAll.check(ast, opts)
  end

  describe "check/2 — flagged" do
    test "flags `rescue _ -> …`" do
      source = ~S"""
      try do
        Jason.decode!(bin)
      rescue
        _ -> %{}
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :rescue_catch_all
      assert issue.message =~ "rescue _"
    end

    test "flags `rescue _e -> …`" do
      source = ~S"""
      try do
        Jason.decode!(bin)
      rescue
        _e -> %{}
      end
      """

      assert [_] = analyze(source)
    end

    test "flags bare-var rescue whose body drops the binding" do
      # Bound, then discarded — the exception is gone just as completely
      # as with `rescue _`.
      source = ~S"""
      try do
        Jason.decode!(bin)
      rescue
        e -> %{}
      end
      """

      assert [issue] = analyze(source)
      assert issue.message =~ "rescue e"
    end

    test "flags a rescue that returns a constant error tuple" do
      # `{:error, :decode_failed}` looks like propagation but discards
      # which exception fired.
      source = ~S"""
      try do
        Jason.decode!(bin)
      rescue
        error -> {:error, :decode_failed}
      end
      """

      assert [_] = analyze(source)
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag `rescue e in DecodeError -> …`" do
      source = ~S"""
      try do
        Jason.decode!(bin)
      rescue
        e in Jason.DecodeError -> {:error, e}
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag `rescue e in [A, B] -> …`" do
      source = ~S"""
      try do
        do_thing()
      rescue
        e in [ArgumentError, ArithmeticError] -> {:error, e}
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag try without rescue" do
      source = ~S"""
      try do
        do_thing()
      after
        :cleanup
      end
      """

      assert analyze(source) == []
    end
  end

  describe "check/2 — converting the exception to a value is not swallowing" do
    test "does NOT flag a body that carries the bound error forward" do
      source = ~S"""
      try do
        establish.(attempt)
      rescue
        error -> {:error, {:establish_raised, error}}
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag `rescue e -> {:error, e}`" do
      source = ~S"""
      try do
        Jason.decode!(bin)
      rescue
        e -> {:error, e}
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a reraising arm" do
      source = ~S"""
      try do
        do_thing()
      rescue
        error -> reraise error, __STACKTRACE__
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag when the error is used deeper in the body" do
      source = ~S"""
      try do
        do_thing()
      rescue
        error ->
          Logger.error("failed", reason: Exception.message(error))
          {:error, error}
      end
      """

      assert analyze(source) == []
    end

    test "DOES still flag an underscored name even if it appears in the body" do
      # `_error` declares the value unused; referencing it anyway is a
      # mistake, not propagation.
      source = ~S"""
      try do
        do_thing()
      rescue
        _error -> {:error, :failed}
      end
      """

      assert [_] = analyze(source)
    end
  end

  describe "check/2 — function-level rescue" do
    test "flags `rescue _` on a def without try" do
      source = ~S"""
      defmodule Dns do
        defp format_ipv6_address(address) do
          address |> :inet.ntoa() |> to_string()
        rescue
          _ -> nil
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.line == 5
    end

    test "flags a bound and dropped exception on a public def" do
      source = ~S"""
      def wait_for_passing(fun) do
        fun.()
      rescue
        error -> :retry
      end
      """

      assert [_] = analyze(source)
    end

    test "does NOT flag a typed function-level rescue" do
      source = ~S"""
      def parse(input) do
        String.to_integer(input)
      rescue
        e in ArgumentError -> {:error, e}
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag a function-level rescue that returns the exception" do
      source = ~S"""
      def run(fun) do
        {:ok, fun.()}
      rescue
        error -> {:error, error}
      end
      """

      assert [] = analyze(source)
    end
  end

  describe "check/2 — test files" do
    @retry_helper ~S"""
    defmodule MyApp.Eventually do
      def passing(attempts, function) when attempts > 0 do
        function.()
      rescue
        _ ->
          Process.sleep(100)
          passing(attempts - 1, function)
      end

      def passing(_attempts, function), do: function.()
    end
    """

    test "does NOT flag a file under test/" do
      assert [] = analyze(@retry_helper, source_path: "test/support/eventually.ex")
      assert [] = analyze(@retry_helper, source_path: "apps/web/test/support/eventually.ex")
    end

    test "flags the same code under lib/" do
      assert [_] = analyze(@retry_helper, source_path: "lib/my_app/eventually.ex")
      assert [_] = analyze(@retry_helper)
    end
  end
end
