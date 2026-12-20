defmodule CredenceRules.Pattern.ProcessSleepInTest do
  @moduledoc """
  Test-quality rule: flags `Process.sleep/1` inside files that
  `use ExUnit.Case` (or `ExUnit.CaseTemplate`). Sleeps in tests are
  almost always a substitute for waiting on an actual condition, and
  they trade a clean test for a flaky one as soon as the host CI is
  loaded.

  ## Bad

      test "the worker eventually processes the job" do
        start_supervised!(Worker)
        Worker.enqueue(:work)
        Process.sleep(200)
        assert Worker.completed?() == true
      end

  ## Good — wait on a real signal

      test "the worker eventually processes the job" do
        start_supervised!(Worker)
        Worker.enqueue(:work)
        assert_eventually(Worker.completed?())
      end

  Use `assert_receive/2,3` for message-based work, `Mox.verify!/1` for
  expectations, `assert_eventually/2` (or your project's equivalent
  helper) for state polling, and the `:timer.tc/1` macro when you
  genuinely need to measure elapsed time.

  ## Detection

  The rule runs on files that `use ExUnit.Case` or
  `use ExUnit.CaseTemplate`, and reports `Process.sleep/1` in the test
  modules of such a file: `test`, `setup` and helper function bodies.
  Library code that needs `Process.sleep` (rate-limit backoff, retry
  loops) is unaffected.

  ## Not flagged

  - A sleep inside an anonymous function: `fn -> Process.sleep(100) end`
    handed to the code under test, a spawned process or a stub
    simulates slow or hung work. The exception is a function passed to
    a wrapper that runs it in place (`capture_log`, `capture_io`,
    `with_log`, `with_io`, `assert_raise`, `:timer.tc`, `Enum` and
    `Stream` functions), which is part of the test's own flow.
  - `Process.sleep(:infinity)`: it parks a process and waits on nothing.
  - A sleep in a module of the test file that uses no case template: a
    fake such as `defmodule SlowResolver`.
  - A sleep in a function that calls itself: the back-off of a polling
    helper such as `wait_until/2`.
  """

  use CredenceRules.Rule

  @do_not "Do not swap to `:timer.sleep/1` or `receive do after ms -> :ok end`, or move the sleep into a helper outside the test file: the test still waits on time instead of a signal."

  alias CredenceRules.AstKeyword

  @in_place_locals [:capture_log, :capture_io, :with_log, :with_io, :assert_raise]
  @in_place_modules [[:Enum], [:Stream], [:ExUnit, :CaptureLog], [:ExUnit, :CaptureIO]]

  @impl true
  def priority, do: 600

  @impl true
  def check(ast, _opts) do
    if exunit_file?(ast),
      do: find_sleeps(ast),
      else: []
  end

  defp exunit_file?(ast) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        {:use, _, [{:__aliases__, _, [:ExUnit, :Case]} | _]} = node, _ -> {node, true}
        {:use, _, [{:__aliases__, _, [:ExUnit, :CaseTemplate]} | _]} = node, _ -> {node, true}
        node, acc -> {node, acc}
      end)

    found?
  end

  # Returning `[]` in place of a node stops the walk from descending
  # into it.
  defp find_sleeps(ast) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [_alias, kw]} = node, acc when is_list(kw) ->
          if test_module?(AstKeyword.get(kw, :do)), do: {node, acc}, else: {[], acc}

        {kind, _, [head, kw]} = node, acc when kind in [:def, :defp] and is_list(kw) ->
          if calls?(kw, head_name(head)), do: {[], acc}, else: {node, acc}

        {:fn, _, _}, acc ->
          {[], acc}

        {{:., meta, [{:__aliases__, _, [:Process]}, :sleep]}, _, [duration]} = node, acc ->
          if duration == :infinity,
            do: {node, acc},
            else: {node, [build_issue(meta) | acc]}

        {callee, meta, args} = node, acc when is_list(args) ->
          if in_place?(callee),
            do: {{callee, meta, Enum.map(args, &open_fn/1)}, acc},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  defp test_module?(body) do
    body
    |> statements()
    |> Enum.any?(fn
      {:use, _, [{:__aliases__, _, segments} | _]} ->
        segments |> List.last() |> Atom.to_string() |> String.ends_with?(["Case", "CaseTemplate"])

      _statement ->
        false
    end)
  end

  defp statements({:__block__, _, statements}), do: statements
  defp statements(single), do: [single]

  defp head_name({:when, _, [head | _guards]}), do: head_name(head)
  defp head_name({name, _, _args}) when is_atom(name), do: name
  defp head_name(_head), do: nil

  defp calls?(_ast, nil), do: false

  defp calls?(ast, name) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        {^name, _, args} = node, _acc when is_list(args) -> {node, true}
        node, acc -> {node, acc}
      end)

    found?
  end

  defp in_place?(name) when is_atom(name), do: name in @in_place_locals
  defp in_place?({:., _, [{:__aliases__, _, module}, _fun]}), do: module in @in_place_modules
  defp in_place?({:., _, [:timer, :tc]}), do: true
  defp in_place?(_callee), do: false

  # Replaces a `fn` with a block of its clauses, so the walk reads the
  # body as part of the enclosing code.
  defp open_fn({:fn, meta, clauses}), do: {:__block__, meta, clauses}
  defp open_fn(arg), do: arg

  defp build_issue(meta) do
    %Issue{
      rule: :process_sleep_in_test,
      message:
        "`Process.sleep/1` inside an ExUnit test — wait on a real signal " <>
          "(`assert_receive/2,3`, `assert_eventually/2`, `Mox.verify!/1`) " <>
          "instead. Sleeps make tests flaky on loaded CI.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
