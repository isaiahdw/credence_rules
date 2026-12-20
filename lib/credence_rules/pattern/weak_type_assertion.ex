defmodule CredenceRules.Pattern.WeakTypeAssertion do
  @moduledoc """
  Test-quality rule: the only assertion a test makes about a value is
  its type.

  `assert is_list(users)` passes for `[]`, for the wrong users and for a
  list of error tuples. When nothing else in the test looks at the
  value, the test checks that the call returned and little more.

  ## Bad

      test "lists users" do
        users = Accounts.list_users()
        assert is_list(users)
      end

      test "builds the report" do
        report = Reports.build(order)
        assert %{} = report
      end

      test "finds the user" do
        user = Accounts.get_user(id)
        assert user
      end

  ## Good

      test "lists users" do
        users = Accounts.list_users()
        assert [%User{email: "ada@example.com"}] = users
      end

      test "builds the report" do
        report = Reports.build(order)
        assert %{total: 30, lines: [_, _]} = report
      end

      test "finds the user" do
        assert %User{id: ^id} = Accounts.get_user(id)
      end

  ## Detection

  Inside a `test` block, an `assert` on a variable is weak when it is
  one of:

  - a type guard: `is_list`, `is_map`, `is_binary`, `is_bitstring`,
    `is_tuple`, `is_atom`, `is_boolean`, `is_integer`, `is_float` or
    `is_number`;
  - the empty map pattern, `assert %{} = value`;
  - the bare variable, `assert value`, when the test binds it with
    `value = some_call(...)`.

  It is flagged when the variable appears nowhere else in the test
  besides the place that binds it, and that place is not itself an
  assertion. One finding is reported per variable.

  ## Not flagged

  - A test with any other mention of the variable: an equality, a
    pattern with keys or elements, `=~`, `in`, a `length/1` or
    `map_size/1` comparison, a field read, or passing it to another
    call.
  - A variable bound by an asserted pattern
    (`assert {:ok, token} = sign(user)` then `assert is_binary(token)`).
  - Guards on opaque values, where the type is all a test can state:
    `is_pid`, `is_reference`, `is_port`, `is_function`.
  - A bare `assert value` whose binding is a predicate call
    (`valid = Changeset.valid?(cs)`), an operator expression or a
    literal, or whose name ends in `?`.
  - A guard on an expression (`assert is_list(result.items)`).
  """

  use CredenceRules.Rule

  alias CredenceRules.TestModule

  @severity :low
  @confidence :medium

  @hint """
  Assert on the value: match the expected shape with keys and elements
  (`assert [%User{email: "a@b.c"}] = users`), compare it with `==`, or
  check a size (`assert length(users) == 2`). Keep the type guard only
  next to a stronger assertion.
  """

  @carve_outs [
    "The value is random or time-dependent (a generated token, a timestamp) and its type is the contract",
    "The variable is bound from the test context and checked by the `setup` block"
  ]

  @do_not "Do not swap in another type-only check (`refute is_nil(value)`, `assert match?(%{}, value)`) or mention the variable once more: the test still says nothing about the value's content."

  @guards ~w(is_list is_map is_binary is_bitstring is_tuple is_atom is_boolean is_integer
             is_float is_number)a

  @impl true
  def priority, do: 353

  @impl true
  def check(ast, opts) do
    for test <- TestModule.tests(ast, opts), issue <- weak_assertions(test), do: issue
  end

  defp weak_assertions(test) do
    assertions = test.body |> TestModule.calls() |> Enum.filter(&(&1.kind == :assertion))
    mentions = test.body |> TestModule.variables() |> Enum.frequencies()

    weak =
      for %{name: :assert, args: [argument | _]} = call <- assertions,
          {variable, form} <- List.wrap(weak_form(argument)),
          do: %{variable: variable, form: form, call: call}

    weak_counts = Enum.frequencies_by(weak, & &1.variable)
    strong = assertions -- Enum.map(weak, & &1.call)

    weak
    |> Enum.uniq_by(& &1.variable)
    |> Enum.filter(fn %{variable: variable, form: form} ->
      Map.fetch!(mentions, variable) - Map.fetch!(weak_counts, variable) <= 1 and
        not Enum.any?(strong, &(variable in TestModule.variables(&1.args))) and
        (form != :bare or call_bound?(test.body, variable))
    end)
    |> Enum.map(&build_issue(&1, test.name))
  end

  defp weak_form({guard, _, [{variable, _, context}]})
       when guard in @guards and is_atom(variable) and is_atom(context),
       do: {variable, guard}

  defp weak_form({:=, _, [{:%{}, _, []}, {variable, _, context}]})
       when is_atom(variable) and is_atom(context),
       do: {variable, :empty_map}

  defp weak_form({variable, _, context}) when is_atom(variable) and is_atom(context),
    do: if(not named_like?(variable, "_"), do: {variable, :bare})

  defp weak_form(_argument), do: nil

  # True when the test binds the variable with `variable = call(...)`
  # and the call does not answer a yes/no question.
  defp call_bound?(body, variable) do
    {_ast, found?} =
      Macro.prewalk(body, false, fn
        {:=, _, [{^variable, _, context}, value]} = node, found? when is_atom(context) ->
          {node, found? or value_call?(value)}

        node, found? ->
          {node, found?}
      end)

    found?
  end

  defp value_call?({:|>, _, [_piped, stage]}), do: value_call?(stage)

  defp value_call?(value) do
    case TestModule.calls(value) do
      [%{kind: kind, name: name} | _] when kind in [:local, :remote] ->
        not named_like?(name, "is_")

      _ ->
        false
    end
  end

  # True for a name that ends in `?` or starts with `prefix`.
  defp named_like?(name, prefix) do
    text = Atom.to_string(name)

    String.ends_with?(text, "?") or String.starts_with?(text, prefix)
  end

  defp build_issue(%{variable: variable, form: form, call: %{line: line}}, test_name) do
    %Issue{
      rule: :weak_type_assertion,
      message:
        "`#{spelling(variable, form)}` is the only check test #{inspect(test_name)} makes on " <>
          "`#{variable}`, and it #{claim(form)}. Assert on the value: an equality, a " <>
          "pattern with keys or elements, or a size.",
      meta: %{line: line}
    }
  end

  defp spelling(variable, :bare), do: "assert #{variable}"
  defp spelling(variable, :empty_map), do: "assert %{} = #{variable}"
  defp spelling(variable, guard), do: "assert #{guard}(#{variable})"

  defp claim(:bare), do: "passes for anything but `nil` and `false`"
  defp claim(:empty_map), do: "passes for every map"
  defp claim(guard), do: "passes for any #{String.replace_prefix(Atom.to_string(guard), "is_", "")}"
end
