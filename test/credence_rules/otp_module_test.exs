defmodule CredenceRules.OtpModuleTest do
  use ExUnit.Case, async: true

  alias Credence.Issue
  alias CredenceRules.{OtpModule, SourcerorAst}

  defp body(source) do
    {:defmodule, _, [_alias, [do: body]]} = Code.string_to_quoted!(source)
    body
  end

  describe "uses_genserver?/1" do
    test "true for `use GenServer`" do
      assert OtpModule.uses_genserver?(body("defmodule M do\n  use GenServer\n  def go, do: :ok\nend"))
    end

    test "true for `use GenServer` with options" do
      assert OtpModule.uses_genserver?(body("defmodule M do\n  use GenServer, restart: :transient\nend"))
    end

    test "true for `use GenStage`" do
      assert OtpModule.uses_genserver?(body("defmodule M do\n  use GenStage\nend"))
    end

    test "false for a plain module" do
      refute OtpModule.uses_genserver?(body("defmodule M do\n  def handle_info(_, s), do: s\nend"))
    end

    test "false for an unrelated `use`" do
      refute OtpModule.uses_genserver?(body("defmodule M do\n  use Agent\nend"))
    end

    test "handles a single-statement body (no __block__)" do
      assert OtpModule.uses_genserver?(body("defmodule M do\n  use GenServer\nend"))
    end
  end

  describe "init_head?/1" do
    test "true for an `init/1` head" do
      assert OtpModule.init_head?(quote(do: init(arg)))
    end

    test "true for a guarded `init/1` head" do
      assert OtpModule.init_head?(quote(do: init(arg) when is_list(arg)))
    end

    test "false for `init` with another arity" do
      refute OtpModule.init_head?(quote(do: init(a, b)))
    end

    test "false for another function" do
      refute OtpModule.init_head?(quote(do: handle_call(msg, from, state)))
    end
  end

  # Reports every `flag()` call in the scanned body.
  defp flag_calls(body) do
    {_ast, issues} =
      Macro.prewalk(body, [], fn
        {:flag, meta, args} = node, acc when is_list(args) ->
          {node, [%Issue{rule: :flag, message: "flag/#{length(args)}", meta: %{line: meta[:line]}} | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  defp lines(issues), do: Enum.map(issues, & &1.meta.line)

  @modules """
  defmodule Server do
    use GenServer
    def a, do: flag()
  end

  defmodule Stage do
    use GenStage, restart: :transient
    def b, do: flag()
  end

  defmodule Plain do
    def c, do: flag()
  end
  """

  describe "scan_process_modules/2" do
    test "scans GenServer and GenStage modules and skips the rest" do
      ast = Code.string_to_quoted!(@modules)

      assert ast |> OtpModule.scan_process_modules(&flag_calls/1) |> lines() == [3, 8]
    end

    test "scans a Sourceror AST with literal wrappers removed" do
      ast = @modules |> Sourceror.parse_string!() |> SourcerorAst.unwrap_literals()

      assert ast |> OtpModule.scan_process_modules(&flag_calls/1) |> lines() == [3, 8]
    end

    test "returns issues ordered by line" do
      ast = Code.string_to_quoted!(@modules)
      last_first = &(&1 |> flag_calls() |> Enum.reverse())

      assert ast |> OtpModule.scan_process_modules(last_first) |> lines() == [3, 8]
    end

    test "keeps the nested module's issue for a line both modules report" do
      ast =
        Code.string_to_quoted!("""
        defmodule Outer do
          use GenServer

          defmodule Inner do
            use GenServer
            def a, do: flag(:inner)
          end
        end
        """)

      scan = fn body ->
        nested? = match?({:__block__, _, [_use, {:defmodule, _, _}]}, body)
        message = if nested?, do: "outer", else: "inner"
        body |> flag_calls() |> Enum.map(&%{&1 | message: message})
      end

      assert [%Issue{message: "inner", meta: %{line: 6}}] = OtpModule.scan_process_modules(ast, scan)
    end
  end

  describe "scan_genserver_modules/2" do
    test "scans GenServer modules and skips GenStage modules" do
      ast = Code.string_to_quoted!(@modules)

      assert ast |> OtpModule.scan_genserver_modules(&flag_calls/1) |> lines() == [3]
    end
  end

  describe "scan_init_defs/2" do
    @inits """
    defmodule Server do
      def init(arg) when is_list(arg), do: flag()
      defp init(:other) do
        flag()
      end
      def init(a, b), do: flag()
      def start, do: flag()
    end
    """

    test "scans public and private `init/1` bodies only" do
      ast = Code.string_to_quoted!(@inits)

      assert ast |> OtpModule.scan_init_defs(&flag_calls/1) |> lines() == [2, 4]
    end

    test "scans a Sourceror AST with literal wrappers removed" do
      ast = @inits |> Sourceror.parse_string!() |> SourcerorAst.unwrap_literals()

      assert ast |> OtpModule.scan_init_defs(&flag_calls/1) |> lines() == [2, 4]
    end

    test "returns one issue per line" do
      ast = Code.string_to_quoted!("def init(_), do: {flag(), flag()}")

      assert ast |> OtpModule.scan_init_defs(&flag_calls/1) |> lines() == [1]
    end
  end

  describe "scan_callbacks/3" do
    @callbacks """
    defmodule Server do
      use GenServer

      def init(arg), do: flag(arg)
      def handle_call(:a, _from, state) when is_map(state), do: flag()
      defp handle_call(:b, _from, state) do
        flag(state)
      end
      def helper(x), do: flag(x)
    end

    defmodule Plain do
      def handle_call(_, _, s), do: flag(s)
    end
    """

    test "scans the bodies of the named defs in process modules" do
      ast = Code.string_to_quoted!(@callbacks)

      assert ast |> OtpModule.scan_callbacks([:handle_call], &flag_calls/1) |> lines() == [5, 7]
      assert ast |> OtpModule.scan_callbacks([:init, :helper], &flag_calls/1) |> lines() == [4, 9]
    end

    test "returns nothing when no def has a listed name" do
      ast = Code.string_to_quoted!(@callbacks)

      assert OtpModule.scan_callbacks(ast, [:terminate], &flag_calls/1) == []
    end

    test "scans a Sourceror AST with literal wrappers removed" do
      ast = @callbacks |> Sourceror.parse_string!() |> SourcerorAst.unwrap_literals()

      assert ast |> OtpModule.scan_callbacks([:handle_call], &flag_calls/1) |> lines() == [5, 7]
    end

    test "keeps the first issue the scan returned for a line" do
      ast = Code.string_to_quoted!("defmodule S do
  use GenServer
  def init(_), do: {flag(), flag(1)}
end")

      assert [%Issue{message: "flag/0"}] = OtpModule.scan_callbacks(ast, [:init], &flag_calls/1)
    end
  end
end
