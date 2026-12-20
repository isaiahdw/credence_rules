defmodule CredenceRules.Pattern.VacuousTest do
  @moduledoc """
  Test-quality rule: a test whose body never calls application code.

  A test built from literals, `Kernel` operators and standard-library
  calls checks the language, not the project. It passes on every
  commit, counts toward the suite size, and fails for no change the
  project can make.

  ## Bad

      test "adds" do
        assert 1 + 1 == 2
      end

      test "builds the attrs" do
        attrs = %{name: "Ada", roles: [:admin]}
        assert Map.get(attrs, :name) == "Ada"
        assert length(attrs.roles) == 1
      end

  ## Good

      test "adds" do
        assert Calculator.add(1, 1) == 2
      end

      test "builds the attrs" do
        assert %{name: "Ada", roles: [:admin]} = Accounts.attrs_for("Ada", :admin)
      end

  ## Detection

  A `test` block is flagged when it has at least one `assert`, `refute`,
  `assert_raise`, `assert_in_delta` or `refute_in_delta` on a
  non-literal expression, and every node of its body is one of:

  - a literal, a local variable, a list, tuple, map or binary of those;
  - one of the assertions above;
  - a `Kernel` function, macro or special form (operators, `if`,
    `case`, `fn`, `length/1`, sigils, …);
  - a call on a data module of the standard library: `Enum`, `Map`,
    `String`, `List`, `Keyword`, `Integer`, `Float`, `Tuple`, `MapSet`,
    `Range`, `Stream`, `Atom`, `Access`, `Function`, `Base`, `Bitwise`,
    `Regex`, `URI`, `Date`, `Time`, `DateTime`, `NaiveDateTime`,
    `Calendar` or `Kernel`;
  - a standard-library exception module (`ArgumentError`).

  ## Not flagged

  - A test that takes the test context (`test "x", %{conn: conn} do`).
  - Any call to a local or imported function, including a `&helper/1`
    capture, and any custom sigil.
  - Any call on another module, an Erlang module or a computed target.
  - Any other module reference: an alias passed as a value, a struct
    literal, `__MODULE__`, a module attribute (`@fixture`).
  - `send`, `receive`, `spawn`, `self`, `apply`, `assert_receive` and
    the other message assertions.
  - `quote`, `unquote`, `import`, `alias`, `require` and `use`.
  - A test with no assertion (`no_test_without_assertion` reports it)
    and a test whose assertions are all on literals
    (`no_trivially_truthy_assertion` reports those).
  """

  use CredenceRules.Rule

  alias CredenceRules.TestModule

  @severity :medium
  @confidence :medium

  @hint """
  Call the function the test name describes and assert on its result.
  If the test documents a language or standard-library behaviour the
  project relies on, delete it or move the claim next to the code that
  depends on it.
  """

  @carve_outs [
    "The module under test is aliased to the name of a standard-library data module",
    "The test checks a protocol implementation through a `Kernel` function on a value built from literals"
  ]

  @do_not "Do not add an unused context argument, a `self()` call or a reference to `__MODULE__`: the test still never runs application code."

  @assertions [:assert, :refute, :assert_raise, :assert_in_delta, :refute_in_delta]

  @data_modules ~w(Access Atom Base Bitwise Calendar Date DateTime Enum Float Function Integer
                   Kernel Keyword List Map MapSet NaiveDateTime Range Regex Stream String Time
                   Tuple URI)a

  @excluded_kernel ~w(send receive spawn spawn_link spawn_monitor self apply binding quote unquote
                      unquote_splicing import alias require use super def defp defmacro defmacrop
                      defmodule defstruct defprotocol defimpl @ node make_ref
                      __MODULE__ __ENV__ __DIR__ __CALLER__ __STACKTRACE__ __aliases__)a

  @stdlib_exceptions for module <- Application.spec(:elixir, :modules),
                         Code.ensure_loaded?(module) and function_exported?(module, :exception, 1),
                         do: module |> Module.split() |> Enum.map(&String.to_atom/1)

  @impl true
  def priority, do: 352

  @impl true
  def check(ast, opts) do
    for %{context: nil} = test <- TestModule.tests(ast, opts),
        asserts_on_expression?(test.body),
        vacuous?(test.body) do
      build_issue(test)
    end
  end

  defp asserts_on_expression?(body) do
    body
    |> TestModule.calls()
    |> Enum.any?(fn call ->
      call.name in @assertions and call.module == nil and not literal?(List.first(call.args))
    end)
  end

  defp literal?(value), do: is_atom(value) or is_number(value) or is_binary(value)

  defp vacuous?({:__aliases__, _, segments}), do: segments in @stdlib_exceptions

  defp vacuous?({:&, _, [{:/, _, [{name, _, context}, arity]}]})
       when is_atom(name) and is_atom(context) and is_integer(arity),
       do: false

  defp vacuous?({{:., _, [{:__aliases__, _, [module]}, _function]}, _, args}) when is_list(args),
    do: module in @data_modules and vacuous?(args)

  # String interpolation.
  defp vacuous?({{:., _, [Kernel, :to_string]}, _, args}), do: vacuous?(args)

  # Field access and anonymous-function calls on a local value.
  defp vacuous?({{:., _, [target | field]}, _, args}) when is_list(args),
    do: local_target?(target) and Enum.all?(field, &is_atom/1) and vacuous?(args)

  defp vacuous?({name, _, context}) when is_atom(name) and is_atom(context),
    do: name not in @excluded_kernel

  defp vacuous?({name, _, args}) when is_atom(name) and is_list(args) do
    cond do
      name in @assertions -> vacuous?(args)
      TestModule.assertion_name?(name) -> false
      TestModule.kernel_name?(name) -> name not in @excluded_kernel and vacuous?(args)
      true -> false
    end
  end

  defp vacuous?({left, right}), do: vacuous?(left) and vacuous?(right)
  defp vacuous?(list) when is_list(list), do: Enum.all?(list, &vacuous?/1)
  defp vacuous?(literal), do: is_atom(literal) or is_number(literal) or is_binary(literal)

  defp local_target?({:__aliases__, _, _}), do: false
  defp local_target?(target) when is_atom(target), do: false
  defp local_target?(target), do: vacuous?(target)

  defp build_issue(test) do
    %Issue{
      rule: :vacuous_test,
      message:
        "Test #{inspect(test.name)} calls no application code: its body is literals, " <>
          "`Kernel` operators and standard-library calls, so it passes whatever the " <>
          "project does. Call the code the name describes and assert on the result.",
      meta: %{line: test.line}
    }
  end
end
