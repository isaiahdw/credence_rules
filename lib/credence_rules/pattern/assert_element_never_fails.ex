defmodule CredenceRules.Pattern.AssertElementNeverFails do
  @moduledoc """
  Test-quality rule: `assert element(view, selector)` passes whether or
  not the selector matches anything.

  `Phoenix.LiveViewTest.element/3`, `form/3` and `file_input/4` build a
  struct that describes a query; nothing looks at the rendered page
  until the struct is passed to `render/1`, `has_element?/1` or an
  event function. `live_children/1` returns a list, and `[]` is truthy.
  Asserting on any of them asserts on a value that is always truthy, and
  `refute` on any of them always fails.

  ## Bad

      assert element(view, "#save-button")
      assert view |> element("#save-button")
      assert form(view, "#user-form", user: attrs)
      refute element(view, ".error")
      assert live_children(view)

  ## Good

      assert has_element?(view, "#save-button")
      assert view |> element("#save-button") |> render() =~ "Save"
      refute has_element?(view, ".error")
      assert [_child] = live_children(view)

  ## Detection

  The whole argument of `assert` or `refute` is a call to `element/2,3`,
  `form/2,3`, `file_input/3,4` or `live_children/1`, written directly,
  as the last stage of a pipe, or qualified with `Phoenix.LiveViewTest`.
  A failure message as the second argument does not change the match.

  ## Not flagged

  - `assert has_element?(view, selector)`.
  - `assert render(element(view, selector)) =~ text` and
    `assert element(view, selector) |> render() =~ text`: the struct is
    consumed before the assertion sees it.
  - A pattern match on the result (`assert [_] = live_children(view)`).
  - Files that define a function or macro with one of those names: the
    call is the file's own helper.
  """

  use CredenceRules.Rule

  alias CredenceRules.AstMatch

  @severity :high
  @confidence :high

  @hint """
  Assert on the rendered page instead of the query struct:
  `assert has_element?(view, selector)` (or `has_element?(view, selector, text)`),
  or `assert view |> element(selector) |> render() =~ text`. For
  `live_children/1`, match the list: `assert [_child] = live_children(view)`.
  """

  @carve_outs [
    "The test module imports a different `element`/`form` helper that returns a boolean or nil"
  ]

  @do_not "Do not bind the query to a variable first, compare it with `!= nil`, or match it against its struct: the assertion still passes when nothing matches."

  @queries [
    {:element, ["(_, _)", "(_, _, _)"]},
    {:form, ["(_, _)", "(_, _, _)"]},
    {:file_input, ["(_, _, _)", "(_, _, _, _)"]},
    {:live_children, ["(_)"]}
  ]

  @patterns (for macro <- [:assert, :refute],
                 {name, argument_lists} <- @queries,
                 arguments <- argument_lists,
                 prefix <- ["", "Phoenix.LiveViewTest."],
                 message <- ["", ", _"],
                 into: %{} do
               pattern = "#{macro} #{prefix}#{name}#{arguments}#{message}"
               {pattern, {macro, name}}
             end)

  @search Map.new(@patterns, fn {pattern, _label} -> {pattern, pattern} end)

  @definers [:def, :defp, :defmacro, :defmacrop]

  @impl true
  def priority, do: 355

  @impl true
  def check(ast, _opts) do
    local = locally_defined(ast)

    ast
    |> AstMatch.find_many(@search)
    |> Enum.map(&{&1.line, Map.fetch!(@patterns, &1.pattern)})
    |> Enum.reject(fn {_line, {_macro, name}} -> MapSet.member?(local, name) end)
    |> Enum.uniq_by(fn {line, _label} -> line end)
    |> Enum.sort()
    |> Enum.map(&build_issue/1)
  end

  defp locally_defined(ast) do
    {_ast, names} =
      Macro.prewalk(ast, MapSet.new(), fn
        {definer, _, [head | _]} = node, acc when definer in @definers ->
          {node, MapSet.put(acc, defined_name(head))}

        node, acc ->
          {node, acc}
      end)

    names
  end

  defp defined_name({:when, _, [head | _guards]}), do: defined_name(head)
  defp defined_name({name, _, _args}) when is_atom(name), do: name
  defp defined_name(_head), do: nil

  defp build_issue({line, {:assert, name}}) do
    issue(line, "`assert #{name}(...)` always passes: #{returns(name)} whether or not anything matches.")
  end

  defp build_issue({line, {:refute, name}}) do
    issue(line, "`refute #{name}(...)` always fails: #{returns(name)} whether or not anything matches.")
  end

  defp returns(:live_children), do: "`live_children/1` returns a list, truthy even when empty,"
  defp returns(name), do: "`#{name}` returns a query struct"

  defp issue(line, summary) do
    %Issue{
      rule: :assert_element_never_fails,
      message:
        summary <>
          " Assert on the page with `has_element?/2,3`, or render the element and match its HTML.",
      meta: %{line: line}
    }
  end
end
