defmodule CredenceRules.CrossFile.BangFunctionThatDoesntRaiseTest do
  use ExUnit.Case, async: true

  alias CredenceRules.CrossFile.BangFunctionThatDoesntRaise

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    BangFunctionThatDoesntRaise.check([{"lib/sample.ex", ast}], [])
  end

  defp analyze_files(files) do
    parsed =
      Enum.map(files, fn {path, source} ->
        {:ok, ast} = Code.string_to_quoted(source)
        {path, ast}
      end)

    BangFunctionThatDoesntRaise.check(parsed, [])
  end

  describe "check/2 — flagged" do
    test "flags `def foo!(...)` that just returns a value" do
      source = ~S"""
      def fetch!(key) do
        Map.get(map, key)
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :bang_function_that_doesnt_raise
      assert issue.message =~ "fetch!/1"
    end

    test "flags `defp foo!(...)` too" do
      source = ~S"""
      defp build!(input) do
        %{a: input}
      end
      """

      assert [_] = analyze(source)
    end

    test "flags a bang function whose `case` returns nil on error" do
      source = ~S"""
      def parse!(input) do
        case Jason.decode(input) do
          {:ok, v} -> v
          {:error, _} -> nil
        end
      end
      """

      assert [_] = analyze(source)
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag a bang fn that calls `raise`" do
      source = ~S"""
      def fetch!(key) do
        case Map.fetch(map, key) do
          {:ok, v} -> v
          :error -> raise KeyError, key: key
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a bang fn that delegates to another bang" do
      source = ~S"""
      def fetch!(key), do: Map.fetch!(map, key)
      """

      assert analyze(source) == []
    end

    test "does NOT flag a bang fn that calls a local bang" do
      source = ~S"""
      def fetch!(key), do: do_fetch!(key)
      """

      assert analyze(source) == []
    end

    test "does NOT flag a bang fn that reraises" do
      source = ~S"""
      def run!(arg) do
        try do
          do_work(arg)
        rescue
          e -> reraise(e, __STACKTRACE__)
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a bang fn that throws" do
      source = ~S"""
      def stop!(arg) do
        throw({:done, arg})
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a bang fn that calls :erlang.error/1" do
      source = ~S"""
      def crash!(reason) do
        :erlang.error({:boom, reason})
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag clauses whose siblings raise" do
      # `validate_destination!/3` style: most clauses raise on
      # constraint violations, two return `:ok` for valid inputs.
      # The contract is satisfied module-wide — don't flag the
      # passing clauses.
      source = ~S"""
      defp validate!(:ok, _x), do: :ok
      defp validate!(:bad, x), do: raise ArgumentError, "bad: " <> inspect(x)
      defp validate!(:other, _x), do: :ok
      """

      assert analyze(source) == []
    end

    test "flags a multi-clause bang when NO clause raises" do
      source = ~S"""
      def fetch!(map, :missing), do: nil
      def fetch!(map, key), do: Map.get(map, key)
      """

      issues = analyze(source)
      assert [issue] = issues
      assert issue.message =~ "fetch!/2"
    end

    test "does NOT flag a non-bang function" do
      source = ~S"""
      def fetch(key) do
        Map.get(map, key)
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a one-char name `!`" do
      # Pathological; just confirms the length guard doesn't crash.
      source = ~S"""
      def !(arg) do
        arg
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a rollback out of a transaction" do
      source = ~S"""
      defp lock!(id) do
        case Repo.get(Row, id) do
          nil -> Repo.rollback(:not_found)
          row -> row
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag System.halt or exit" do
      assert analyze("defp abort!(message) do\n  log(message)\n  System.halt(1)\nend") == []
      assert analyze("defp abort!(message) do\n  exit({:shutdown, message})\nend") == []
    end

    test "does NOT flag an assertive match in the body" do
      source = ~S"""
      def parse!(config) do
        {:ok, node, cookie} = parse(config)
        {node, cookie}
      end
      """

      assert analyze(source) == []
    end

    test "flags a body whose only matches bind variables or sit in clause patterns" do
      source = ~S"""
      def parse!(config) do
        result = parse(config)

        case result do
          {:ok, %Node{} = node} -> node
          _ -> nil
        end
      end
      """

      assert [_] = analyze(source)
    end

    test "does NOT flag a function with no clause that accepts every value" do
      assert analyze("defp unwrap!({:ok, result}), do: result") == []
      assert analyze("def configure!(mode) when mode in [:on, :off], do: put(mode)") == []
      assert analyze("defp same!(%{slug: slug}, %{slug: slug}), do: :ok") == []
      assert analyze("defp same!(slug, slug), do: :ok") == []
    end

    test "flags a head that only names the argument's type" do
      assert [_] = analyze("def consume!(%Authorization{} = authorization), do: mark(authorization)")
      assert [_] = analyze("def consume!(%{} = attrs, opts \\\\ []), do: mark(attrs, opts)")
    end

    test "flags literal clauses followed by a clause that accepts every value" do
      source = ~S"""
      defp task!("server") do
        Server
      end

      defp task!(name) do
        log(name)
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.line == 1
    end

    test "does NOT flag a bang function named as an atom or captured" do
      assert analyze("def get!(node, id), do: :erpc.call(node, Remote, :get!, [id])") == []
      assert analyze("def get!(mod, id), do: apply(mod, :get!, [id])") == []
      assert analyze("def get_all!(ids), do: Enum.map(ids, &get!/1)") == []
      assert [_] = analyze("def get!(node, id), do: :erpc.call(node, Remote, :get, [id])")
    end

    test "does NOT flag encode_to_iodata!/1" do
      assert analyze("def encode_to_iodata!(term), do: inspect(term)") == []
      assert [_] = analyze("def encode!(term), do: inspect(term)")
    end

    test "does NOT flag a function declared with @impl" do
      source = ~S"""
      defmodule Encoder do
        @impl true
        @spec dump!(term()) :: binary()
        def dump!(term), do: inspect(term)

        def load!(binary), do: binary
      end
      """

      assert [issue] = analyze(source)
      assert issue.message =~ "load!/1"
    end
  end

  describe "check/2 — cross-file transitive raises" do
    test "does NOT flag a bang function calling a project function that raises" do
      files = [
        {"lib/app.ex",
         ~S"""
         defmodule MyApp.Application do
           defp set_local_file_system!() do
             fs = MyApp.FileSystem.Local.new(default_path: "/tmp")
             :persistent_term.put(:fs, fs)
           end
         end
         """},
        {"lib/file_system/local.ex",
         ~S"""
         defmodule MyApp.FileSystem.Local do
           def new(opts \\ []) do
             assert_dir_path!(opts[:default_path])
             %{opts: opts}
           end
         end
         """}
      ]

      assert analyze_files(files) == []
    end

    test "flags a bang function calling a project function that does not raise" do
      files = [
        {"lib/app.ex",
         ~S"""
         defmodule MyApp.Application do
           defp set_local_file_system!() do
             MyApp.FileSystem.Local.new(default_path: "/tmp")
           end
         end
         """},
        {"lib/file_system/local.ex",
         ~S"""
         defmodule MyApp.FileSystem.Local do
           def new(opts \\ []) do
             %{opts: opts}
           end
         end
         """}
      ]

      assert [issue] = analyze_files(files)
      assert issue.meta.path == "lib/app.ex"
      assert issue.message =~ "set_local_file_system!/0"
    end
  end
end
