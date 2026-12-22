defmodule CredenceRules.TestModule do
  @moduledoc """
  Shared view of ExUnit test code for the test-quality rules.

  `exunit_file?/1` is the file-level gate: `use ExUnit.Case` or
  `use ExUnit.CaseTemplate`, with or without options. Libraries define
  their own `test/2` macros for DSLs, so rules that look for
  `test "..."` calls scan only files that pass a gate.

  `test_file?/2` widens the gate to any file named `*_test.exs`, which
  covers modules that reach ExUnit through a case template
  (`use MyAppWeb.ConnCase`).

  `tests/2` lists the `test "..." do ... end` blocks of a test file and
  `calls/1` lists the calls inside a piece of code, each classified as
  an assertion, a `Kernel` call, a local call or a remote call.
  """

  @typedoc """
  One `test "name" do ... end` block. `:context` is the pattern the test
  takes its context through, or `nil`.
  """
  @type test :: %{
          name: String.t(),
          line: pos_integer() | nil,
          context: Macro.t() | nil,
          body: Macro.t()
        }

  @typedoc """
  One call. `:module` is the alias segments of a remote call's target
  (`[:Enum]`), an atom for an Erlang module, and `nil` for local calls
  and calls on a computed target.
  """
  @type call :: %{
          kind: :assertion | :kernel | :local | :remote,
          name: atom(),
          module: [atom()] | atom() | nil,
          args: [Macro.t()],
          line: pos_integer() | nil
        }

  @kernel_names [Kernel.SpecialForms.__info__(:macros), Kernel.__info__(:functions), Kernel.__info__(:macros)]
                |> Enum.concat()
                |> Keyword.keys()
                |> Enum.concat([:->, :when, :|, :<-, :\\, :"::", :do])
                |> MapSet.new()

  @stdlib_roots [:elixir, :ex_unit, :logger, :mix, :eex, :iex]
                |> Enum.flat_map(fn app ->
                  _ = Application.load(app)
                  Application.spec(app, :modules) || []
                end)
                |> Enum.map(&(&1 |> Atom.to_string() |> String.split(".") |> Enum.at(1)))
                |> Enum.reject(&is_nil/1)
                |> MapSet.new(&String.to_atom/1)

  # Syntax nodes that share the call shape: containers, aliases, clauses.
  @structural [:__block__, :__aliases__, :., :%{}, :%, :{}, :<<>>, :"::", :->, :when, :|, :<-, :\\]

  @assertion_names MapSet.new([:assert, :refute, :flunk, :catch_error, :catch_exit, :catch_throw])

  @doc """
  True if the file's AST declares a `use ExUnit.Case` or
  `use ExUnit.CaseTemplate`. Walks the AST once; stops at the
  first match.

      iex> {:ok, ast} = Code.string_to_quoted("defmodule MyTest do\\n  use ExUnit.Case\\nend")
      iex> CredenceRules.TestModule.exunit_file?(ast)
      true

      iex> {:ok, ast} = Code.string_to_quoted("defmodule MyDsl do\\n  defmacro test(name, opts), do: nil\\nend")
      iex> CredenceRules.TestModule.exunit_file?(ast)
      false
  """
  @spec exunit_file?(Macro.t()) :: boolean()
  def exunit_file?(ast) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        _node, true ->
          {[], true}

        {:use, _, [{:__aliases__, _, [:ExUnit, last]} | _]} = node, _
        when last in [:Case, :CaseTemplate] ->
          {node, true}

        node, acc ->
          {node, acc}
      end)

    found?
  end

  @doc """
  True if the file is test code: its path (`opts[:source_path]`) ends in
  `_test.exs`, or it passes `exunit_file?/1`.

      iex> ast = Code.string_to_quoted!("defmodule MyAppWeb.PageTest do\\n  use MyAppWeb.ConnCase\\nend")
      iex> CredenceRules.TestModule.test_file?(ast, source_path: "test/my_app_web/page_test.exs")
      true
      iex> CredenceRules.TestModule.test_file?(ast, source_path: "lib/my_app_web/page.ex")
      false
  """
  @spec test_file?(Macro.t(), keyword()) :: boolean()
  def test_file?(ast, opts) do
    path = Keyword.get(opts, :source_path)

    (is_binary(path) and String.ends_with?(path, "_test.exs")) or exunit_file?(ast)
  end

  @doc """
  Returns the `test "..." do ... end` blocks of a test file in source
  order, and `[]` for a file that fails `test_file?/2`.

  A test whose name is interpolated, or that has no body, is left out.
  """
  @spec tests(Macro.t(), keyword()) :: [test()]
  def tests(ast, opts) do
    if test_file?(ast, opts) do
      {_ast, tests} =
        Macro.prewalk(ast, [], fn
          {:test, meta, [name | rest]} = node, acc when is_binary(name) ->
            {node, test_block(name, meta, rest) ++ acc}

          node, acc ->
            {node, acc}
        end)

      Enum.reverse(tests)
    else
      []
    end
  end

  defp test_block(name, meta, [blocks]), do: test_block(name, meta, [nil, blocks])

  defp test_block(name, meta, [context, blocks]) when is_list(blocks) do
    case List.keyfind(blocks, :do, 0) do
      {:do, body} -> [%{name: name, line: Keyword.get(meta, :line), context: context, body: body}]
      nil -> []
    end
  end

  defp test_block(_name, _meta, _rest), do: []

  @doc """
  Returns every call in `ast` in source order.

  A call is an `:assertion` when it is `assert`, `refute`, `flunk`, a
  `catch_*` macro, or any local call named `assert_*` or `refute_*`;
  `:kernel` when it is a `Kernel` function, macro or special form;
  `:local` for any other unqualified call; `:remote` for
  `Module.fun(...)`, `:module.fun(...)` and calls on a computed target.
  Field access (`map.key`), anonymous-function calls (`fun.()`) and
  syntax nodes (blocks, aliases, map, tuple and binary literals, `->`
  clauses) are not calls.

      iex> ast = Code.string_to_quoted!("assert Enum.count(build(1)) == 1")
      iex> for call <- CredenceRules.TestModule.calls(ast), do: {call.kind, call.name}
      [assertion: :assert, kernel: :==, remote: :count, local: :build]
  """
  @spec calls(Macro.t()) :: [call()]
  def calls(ast) do
    {_ast, calls} =
      Macro.prewalk(ast, [], fn node, acc ->
        case call(node) do
          nil -> {node, acc}
          call -> {node, [call | acc]}
        end
      end)

    Enum.reverse(calls)
  end

  defp call({{:., _, [target, name]}, meta, args}) when is_atom(name) and is_list(args) do
    if args == [] and Keyword.get(meta, :no_parens, false) and not module?(target) do
      nil
    else
      %{kind: :remote, name: name, module: module(target), args: args, line: meta[:line]}
    end
  end

  defp call({name, meta, args}) when is_atom(name) and is_list(args) and name not in @structural,
    do: %{kind: local_kind(name), name: name, module: nil, args: args, line: meta[:line]}

  defp call(_node), do: nil

  defp module?(target), do: module(target) != nil

  defp module({:__aliases__, _, segments}), do: segments
  defp module(target) when is_atom(target), do: target
  defp module(_target), do: nil

  defp local_kind(name) do
    cond do
      assertion_name?(name) -> :assertion
      kernel_name?(name) -> :kernel
      true -> :local
    end
  end

  @doc """
  True for the name of an assertion: `assert`, `refute`, `flunk`, the
  `catch_*` macros, and any name starting with `assert_` or `refute_`.
  """
  @spec assertion_name?(atom()) :: boolean()
  def assertion_name?(name) when is_atom(name) do
    MapSet.member?(@assertion_names, name) or
      String.starts_with?(Atom.to_string(name), ["assert_", "refute_"])
  end

  @doc """
  True for the name of a `Kernel` function, macro or special form
  (`length`, `if`, `==`, `fn`, `sigil_r`, …).
  """
  @spec kernel_name?(atom()) :: boolean()
  def kernel_name?(name) when is_atom(name), do: MapSet.member?(@kernel_names, name)

  @doc """
  True if `ast` contains an assertion call (see `assertion_name?/1`).
  """
  @spec asserts?(Macro.t()) :: boolean()
  def asserts?(ast), do: ast |> calls() |> Enum.any?(&(&1.kind == :assertion))

  @doc """
  True for a call into code outside the standard library: a local call
  that is neither an assertion nor a `Kernel` call, or a remote call
  whose target alias does not start with a module of Elixir, ExUnit,
  Logger, Mix, EEx or IEx. Calls on Erlang modules and on computed
  targets are not application calls.

      iex> [call] = CredenceRules.TestModule.calls(Code.string_to_quoted!("Accounts.get(1)"))
      iex> CredenceRules.TestModule.application_call?(call)
      true

      iex> [call] = CredenceRules.TestModule.calls(Code.string_to_quoted!("Map.get(m, 1)"))
      iex> CredenceRules.TestModule.application_call?(call)
      false
  """
  @spec application_call?(call()) :: boolean()
  def application_call?(%{kind: :local}), do: true

  def application_call?(%{kind: :remote, module: [root | _]}),
    do: not MapSet.member?(@stdlib_roots, root)

  def application_call?(_call), do: false

  @doc """
  True if `ast` contains an application call (see `application_call?/1`).
  """
  @spec calls_application?(Macro.t()) :: boolean()
  def calls_application?(ast), do: ast |> calls() |> Enum.any?(&application_call?/1)

  @doc """
  Returns the names of the variables in `ast`, one entry per occurrence.

      iex> CredenceRules.TestModule.variables(Code.string_to_quoted!("{:ok, user} = fetch(id, user)"))
      [:user, :id, :user]
  """
  @spec variables(Macro.t()) :: [atom()]
  def variables(ast) do
    {_ast, names} =
      Macro.prewalk(ast, [], fn
        {name, _meta, context} = node, acc when is_atom(name) and is_atom(context) ->
          {node, [name | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(names)
  end
end
