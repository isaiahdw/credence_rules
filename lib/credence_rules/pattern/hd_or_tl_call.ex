defmodule CredenceRules.Pattern.HdOrTlCall do
  @moduledoc """
  Style rule: `hd/1` and `tl/1` are remnants of the imperative
  "get-the-first-element / get-the-rest-of-the-list" mental model.
  Pattern matching expresses the same thing more clearly *and* fails
  predictably on an empty list (instead of raising a generic
  `ArgumentError`).

  ## Bad

      first = hd(list)
      rest = tl(list)

      def process(list) do
        Logger.info("got \#{hd(list)}")
        do_work(tl(list))
      end

  ## Good — pattern match on the function head

      def process([first | rest]) do
        Logger.info("got \#{first}")
        do_work(rest)
      end

  ## Good — pattern match in the body

      [first | rest] = list

  ## Why

  `hd([])` raises `** (ArgumentError) errors were found at the given
  arguments: ...` — which is the same generic error every other `hd/1`
  in the program produces. Pattern matching gives you a `MatchError`
  with the function name and the actual value that failed.

  ## Notes

  - `List.first/1,2` and `List.last/1,2` (which return `nil` / a
    default on empty) are fine — this rule only flags `hd/1` and
    `tl/1`.
  - Guard-friendly siblings (`is_list`, `length`, `match?`) are
    unrelated and not flagged.

  ## Not flagged

  - Test files: a file under a `test` directory, a `*_test.exs` file,
    or a module that uses `ExUnit.Case`. `hd(user.emails).email` in a
    test fails the test on an empty list, which is the wanted outcome.
  - A module-attribute argument, `hd(@retry_delays)`: the list is a
    compile-time constant.
  - Calls inside `defguard` / `defguardp`: a guard cannot pattern match.
  """

  use CredenceRules.Rule

  @confidence :medium

  @do_not "Do not swap to `List.first/1`, `Enum.at(list, 0)` or `:erlang.hd/1`: the empty list is still not matched explicitly."

  alias CredenceRules.TestPath

  @impl true
  def priority, do: 350

  @impl true
  def check(ast, opts) do
    if TestPath.test_code?(ast, opts), do: [], else: ast |> find_calls() |> Enum.reverse()
  end

  defp find_calls(ast) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {guard, _meta, _args}, acc when guard in [:defguard, :defguardp] ->
          {[], acc}

        {fun, _meta, [{:@, _, _}]} = node, acc when fun in [:hd, :tl] ->
          {node, acc}

        {fun, meta, [_arg]} = node, acc when fun in [:hd, :tl] ->
          {node, [build_issue(meta, fun) | acc]}

        # Fully-qualified Kernel form
        {{:., _, [{:__aliases__, _, [:Kernel]}, fun]}, _meta, [{:@, _, _}]} = node, acc
        when fun in [:hd, :tl] ->
          {node, acc}

        {{:., _, [{:__aliases__, _, [:Kernel]}, fun]}, meta, [_arg]} = node, acc
        when fun in [:hd, :tl] ->
          {node, [build_issue(meta, fun) | acc]}

        node, acc ->
          {node, acc}
      end)

    issues
  end

  defp build_issue(meta, fun) do
    %Issue{
      rule: :hd_or_tl_call,
      message:
        "`#{fun}/1` raises a generic `ArgumentError` on an empty list. Pattern match " <>
          "with `[head | rest]` instead — function-head or `=` — for a clearer match " <>
          "site and an actionable `MatchError` on empty input.",
      meta: %{line: Keyword.get(meta, :line), fun: fun}
    }
  end
end
