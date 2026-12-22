defmodule CredenceRules.Pattern.ProcessWhereisForLiveness do
  @moduledoc """
  Concurrency rule: `Process.whereis/1` used as an "is process alive?"
  check has a time-of-check-vs-time-of-use race.

      if Process.whereis(Foo) do
        GenServer.call(Foo, :bar)   # Foo may have crashed between
      end                            # whereis and call

  In the window between `whereis` returning a pid and your subsequent
  `GenServer.call`, the target process can crash and restart with a
  new pid (or fail to restart). Your call then either reaches the
  *new* process out-of-context, or raises `:noproc` — exactly the
  failure mode the check was meant to prevent.

  Correct patterns:

  - **Register via a Registry** and call `via_tuple` form — `GenServer`
    handles the lookup atomically.
  - **Monitor and react to `:DOWN`** — handle the absence as a positive
    signal rather than polling.
  - **Just call** — let `:noproc` surface as `{:error, :noproc}` (catch
    it explicitly with `try/catch :exit`) and trust the supervisor.

  ## Detected shapes

  - `if Process.whereis(X), do: …` / `unless Process.whereis(X), do: …`
  - `if Process.whereis(X) != nil, do: …` (and `== nil` / `is_nil`)
  - `case Process.whereis(X) do nil -> … pid -> … end`

  each only when a branch goes on to use the process:

  - a call that takes `X` as an argument (`GenServer.call(X, msg)`,
    `send(X, msg)`, `X |> GenServer.cast(msg)`);
  - a call on `X` as a module (`X.config_change(changed, removed)`);
  - in a `case`, a call that takes the pid an arm binds
    (`pid -> send(pid, msg)`).

  ## Not flagged

  - A check whose branches never use the process: choosing an option
    by whether the process is started, or returning `nil` when it is
    not.
  - `pid = Process.whereis(X); send(pid, msg)` and other assignments.
  - Modules that `use ExUnit.Case` or `use ExUnit.CaseTemplate`: a
    test owns the lifecycle of the processes it probes.

  ## Bad

      if Process.whereis(Foo) do
        GenServer.call(Foo, :ping)
      end

  ## Good — use a Registry

      def call_foo(msg) do
        GenServer.call({:via, Registry, {MyReg, Foo}}, msg)
      catch
        :exit, {:noproc, _} -> {:error, :down}
      end
  """

  use CredenceRules.Rule

  @do_not "Do not bind the result to a variable before the check, or swap to `GenServer.whereis/1`, `:erlang.whereis/1` or `Process.alive?/1`: the process can still exit between the check and the use."

  # Nodes shaped like a call that build a value or a clause.
  @literals [:{}, :%{}, :%, :<<>>, :__block__, :__aliases__, :->, :when, :=, :|]

  @impl true
  def priority, do: 350

  @impl true
  def check(ast, _opts) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        # Skip ExUnit case modules — tests legitimately probe process
        # existence for setup/assertion. The production TOCTOU concern
        # doesn't translate when the test owns the process lifecycle.
        {:defmodule, _meta, [_alias, [{:do, body}]]} = node, acc ->
          if exunit_case?(body),
            do: {[], acc},
            else: {node, acc}

        # `if Process.whereis(X), do: ...` / `unless ...`
        {kw, meta, [cond_expr | branches]} = node, acc when kw in [:if, :unless] ->
          with {:ok, name} <- liveness_subject(cond_expr),
               true <- uses_process?(branches, [name]) do
            {node, [build_issue(meta, kw) | acc]}
          else
            _ -> {node, acc}
          end

        # `case Process.whereis(X) do ... end`
        {:case, meta, [subject, arms]} = node, acc ->
          with {:ok, name} <- whereis_subject(subject),
               true <- uses_process?(arms, [name | bound_pids(arms)]) do
            {node, [build_issue(meta, :case) | acc]}
          else
            _ -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    issues
    |> Enum.uniq_by(& &1.meta.line)
    |> Enum.sort_by(& &1.meta.line)
  end

  defp exunit_case?(body) do
    stmts =
      case body do
        {:__block__, _, list} -> list
        single -> [single]
      end

    Enum.any?(stmts, fn
      {:use, _, [{:__aliases__, _, [:ExUnit, :Case]}]} -> true
      {:use, _, [{:__aliases__, _, [:ExUnit, :Case]}, _]} -> true
      {:use, _, [{:__aliases__, _, [:ExUnit, :CaseTemplate]}]} -> true
      {:use, _, [{:__aliases__, _, [:ExUnit, :CaseTemplate]}, _]} -> true
      _ -> false
    end)
  end

  # The name looked up by the condition, `{:ok, name}` or `:error`.
  defp liveness_subject({op, _, [lhs, nil]}) when op in [:==, :!=], do: whereis_subject(lhs)
  defp liveness_subject({op, _, [nil, rhs]}) when op in [:==, :!=], do: whereis_subject(rhs)
  defp liveness_subject({:is_nil, _, [arg]}), do: whereis_subject(arg)
  defp liveness_subject({:not, _, [{:is_nil, _, [arg]}]}), do: whereis_subject(arg)
  defp liveness_subject(expr), do: whereis_subject(expr)

  defp whereis_subject({{:., _, [{:__aliases__, _, [:Process]}, :whereis]}, _, [name]}),
    do: {:ok, strip_meta(name)}

  defp whereis_subject(_expr), do: :error

  # The variables that `case` arms bind to the looked-up pid: `pid ->`
  # and `pid when is_pid(pid) ->`.
  defp bound_pids([{:do, clauses} | _]) when is_list(clauses) do
    for {:->, _, [[pattern], _body]} <- clauses,
        {name, _, context} = var <- [unguarded(pattern)],
        is_atom(name) and is_atom(context) and name != :_,
        do: strip_meta(var)
  end

  defp bound_pids(_arms), do: []

  defp unguarded({:when, _, [pattern, _guard]}), do: pattern
  defp unguarded(pattern), do: pattern

  # True if `branches` holds a call that takes one of `targets` as an
  # argument, or a call on one of them as a module.
  defp uses_process?(branches, targets) do
    {_ast, found?} =
      Macro.prewalk(branches, false, fn
        {{:., _, [module, fun]}, _, args} = node, found? when is_atom(fun) and is_list(args) ->
          {node, found? or strip_meta(module) in targets or argument?(args, targets)}

        {name, _, args} = node, found? when is_atom(name) and is_list(args) and name not in @literals ->
          {node, found? or argument?(args, targets)}

        node, found? ->
          {node, found?}
      end)

    found?
  end

  defp argument?(args, targets), do: Enum.any?(args, &(strip_meta(&1) in targets))

  defp strip_meta(ast), do: Macro.prewalk(ast, &Macro.update_meta(&1, fn _meta -> [] end))

  defp build_issue(meta, shape) do
    %Issue{
      rule: :process_whereis_for_liveness,
      message:
        "`#{shape} Process.whereis(_)`-as-liveness-check has a TOCTOU race: " <>
          "the process can crash between `whereis` and the subsequent call. " <>
          "Register via a `Registry` and use `{:via, Registry, …}` tuples, " <>
          "or call and rescue `:exit, :noproc`.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
