defmodule CredenceRules.Pattern.StructModifiedBeforeChangeset do
  @moduledoc """
  Ecto rule: a field must not be written onto the struct on its way
  into a changeset function.

  A changeset records the difference between the data it is given and
  the params cast onto it. A field set on the struct beforehand is part
  of the data, so it is not a change: `Repo.update/2` leaves it out of
  the `UPDATE`, validations that look at changes skip it, and
  `changeset.changes` does not list it.

  ## Bad

      %{user | account_id: account.id}
      |> User.changeset(params)
      |> Repo.update()

      User.changeset(Map.put(user, :role, :admin), params)

  ## Good

      user
      |> User.changeset(params)
      |> Ecto.Changeset.put_change(:account_id, account.id)
      |> Repo.update()

  ## Detection

  A call to a function named `changeset`, local or remote, nested or
  piped, whose first argument is one of:

  - a map or struct update, `%{user | ...}` or `%User{user | ...}`;
  - `Map.put/3`, `Map.merge/2`, `struct/2` or `struct!/2`, nested or
    piped.

  ## Not flagged

  - A struct literal, `%User{account_id: id} |> User.changeset(params)`:
    the idiom for values that are set once on insert.
  - `Map.put/3`, `Map.merge/2`, `struct/2` and `struct!/2` whose own
    first argument is a struct literal, a module alias or `__MODULE__`,
    which build a struct in the same way.
  - `Map.put/3` with a string key and `Map.merge/2` with a map literal
    that has a string key: a struct has atom keys only, so the data is
    a params map.
  - A variable, even one bound to an updated struct on an earlier line.
  - Changeset functions with another name (`registration_changeset/2`,
    `Ecto.Changeset.change/2`).
  """

  use CredenceRules.Rule

  alias CredenceRules.AstMatch

  @severity :high
  @confidence :medium

  @hint """
  Pass the struct as loaded and set the field on the changeset with
  `Ecto.Changeset.put_change/3` (or `change/2`), or include it in the
  params the changeset casts.
  """

  @carve_outs [
    "The struct is new and goes to `Repo.insert/2`, which writes every struct field",
    "The field is virtual and only read by the changeset function"
  ]

  @do_not "Do not bind the updated struct to a variable first or swap to `Map.replace!/3`: the field is still written outside the changeset's tracked changes."

  @changeset_calls ["_.changeset(data, ...)", "changeset(data, ...)"]

  @builders [put: 3, merge: 2]
  @struct_builders [struct: 2, struct!: 2]

  @impl true
  def priority, do: 455

  @impl true
  def check(ast, _opts) do
    @changeset_calls
    |> Enum.flat_map(&AstMatch.find(ast, &1))
    |> Enum.flat_map(fn %{line: line, captures: %{data: data}} ->
      case modification(data) do
        nil -> []
        label -> [build_issue(line, label)]
      end
    end)
    |> Enum.uniq_by(& &1.meta.line)
    |> Enum.sort_by(& &1.meta.line)
  end

  # A label for the expression when it writes fields onto existing
  # data, `nil` otherwise. ExAST hands over a piped argument in its
  # nested form.
  defp modification({:%{}, _, [{:|, _, [_base, _fields]}]}), do: "a struct update"
  defp modification({:%, _, [_module, {:%{}, _, _} = map]}), do: modification(map)

  defp modification({{:., _, [{:__aliases__, _, [:Map]}, fun]}, _, [base | _] = args}) do
    if {fun, length(args)} in @builders and not new_data?(base) and not string_keyed?(args),
      do: "`Map.#{fun}/#{length(args)}`"
  end

  defp modification({fun, _, [base | _] = args}) when is_atom(fun) do
    if {fun, length(args)} in @struct_builders and not new_data?(base),
      do: "`#{fun}/#{length(args)}`"
  end

  defp modification(_data), do: nil

  # `Map.put(data, "key", value)` or `Map.merge(data, %{"key" => value})`.
  defp string_keyed?([_base, key, _value]), do: is_binary(key)

  defp string_keyed?([_base, {:%{}, _, pairs}]),
    do: Enum.any?(pairs, &match?({key, _} when is_binary(key), &1))

  defp string_keyed?(_args), do: false

  defp new_data?({:%, _, [_module, {:%{}, _, fields}]}), do: not match?([{:|, _, _}], fields)
  defp new_data?({:__aliases__, _, _}), do: true
  defp new_data?({:__MODULE__, _, context}) when is_atom(context), do: true
  defp new_data?(_base), do: false

  defp build_issue(line, label) do
    %Issue{
      rule: :struct_modified_before_changeset,
      message:
        "The first argument of `changeset` is #{label}: fields written onto the " <>
          "struct are data, not changes, so an update does not persist them and " <>
          "change-based validations skip them. Set them with " <>
          "`Ecto.Changeset.put_change/3` or pass them in the params.",
      meta: %{line: line}
    }
  end
end
