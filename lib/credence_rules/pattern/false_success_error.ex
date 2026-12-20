defmodule CredenceRules.Pattern.FalseSuccessError do
  @moduledoc """
  Error-handling rule: a validation function must not answer "success"
  on the branch where the thing it checked failed.

  A function named `validate_*`, `check_*`, `verify_*`, `lint_*` or
  `valid?` exists to report problems. An `{:error, _}` branch that
  discards the reason and returns `:ok`, `true`, `[]` or `{:ok, literal}`
  makes every failure look like a pass: the caller proceeds on input
  that was never validated, and nothing records why.

  ## Bad

      def check_lint(source) do
        case Lint.run(source) do
          {:ok, diagnostics} -> diagnostics
          {:error, _reason} -> []
        end
      end

      def validate_config(path) do
        with {:ok, raw} <- File.read(path),
             {:ok, config} <- decode(raw) do
          validate_keys(config)
        else
          {:error, _} -> :ok
        end
      end

  ## Good

      def check_lint(source) do
        case Lint.run(source) do
          {:ok, diagnostics} -> {:ok, diagnostics}
          {:error, reason} -> {:error, {:lint_failed, reason}}
        end
      end

      def validate_config(path) do
        with {:ok, raw} <- File.read(path),
             {:ok, config} <- decode(raw) do
          validate_keys(config)
        end
      end

  ## Detection

  Inside a `def`/`defp` whose name has one of the words `check`, `lint`,
  `validate`, `verify` or `valid` (split on `_`, ignoring a trailing `?`
  or `!`), the rule looks at the `case` and `with ... else` expressions
  whose value the function returns: the last expression of the body,
  followed through the branches of `if`, `cond`, `case` and `with`. A
  clause is flagged when all of these hold:

  - its pattern is an `:error` tuple whose payload is only variables or
    `_`, with no guard, so it matches every error;
  - its body is exactly `:ok`, `true`, `[]`, or an `:ok` tuple of
    literals;
  - for a `case`, a sibling clause matches `:ok` or an `:ok` tuple, so
    the subject is a tagged result;
  - the success path does not signal failure itself.

  ## Not flagged

  - Specific reasons: `{:error, :enoent} -> :ok` or a guarded clause
    states which failure is acceptable.
  - Bare `:error -> :ok`, the `Map.fetch/2` "nothing to check" shape.
  - Inverted checks, where success of the inner call is the failure
    (`{:ok, _user} -> {:error, :taken}`; `{:error, _} -> :ok`): any
    `:ok` clause (or `with` body) containing `:error`, `false`, `raise`,
    `throw` or `exit`, or returning a tuple tagged with another atom
    (`{:ok, user} -> {:taken, user}`).
  - A `case` or `with` whose value the function discards, such as a
    best-effort `File.rm/1` before the result.
  - Error branches that do anything besides return the literal (log,
    emit telemetry, build a value).
  - Functions without a validation word in the name. The name carries
    the contract that makes a swallowed error a wrong answer, so
    best-effort helpers such as `cleanup/1` are out of scope.
  - Function-head dispatch (`defp handle({:error, _}), do: :ok`).
  """

  use CredenceRules.Rule

  @severity :medium
  @confidence :medium

  @hint """
  Return the error from the branch (`{:error, reason} -> {:error, reason}`),
  or drop the branch so a `with` passes it through. If one specific
  failure is acceptable, match that reason alone (`{:error, :enoent} -> :ok`)
  and let the others propagate.
  """

  @carve_outs [
    "The checked step is optional by design and its failure means there is nothing to validate",
    "The function's contract is a list of diagnostics and an unreadable input is reported elsewhere"
  ]

  @do_not "Do not rename the function, add a log line to the error branch, or move the branch into a helper clause: a failed check is still reported as success."

  @validation_words ~w(check lint validate verify valid)

  @impl true
  def priority, do: 425

  @impl true
  def check(ast, _opts) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {kind, _, [head, body]} = node, acc when kind in [:def, :defp] ->
          case validation_name(head) do
            nil -> {node, acc}
            name -> {node, false_successes(body, name) ++ acc}
          end

        node, acc ->
          {node, acc}
      end)

    issues |> Enum.uniq_by(& &1.meta.line) |> Enum.sort_by(& &1.meta.line)
  end

  defp validation_name({:when, _, [head | _guards]}), do: validation_name(head)

  defp validation_name({name, _, args}) when is_atom(name) and is_list(args) do
    words =
      name
      |> Atom.to_string()
      |> String.trim_trailing("?")
      |> String.trim_trailing("!")
      |> String.split("_", trim: true)

    if Enum.any?(words, &(&1 in @validation_words)), do: name
  end

  defp validation_name(_head), do: nil

  defp false_successes(body, name) when is_list(body) do
    case List.keyfind(body, :do, 0) do
      {:do, expression} ->
        expression
        |> result_expressions()
        |> Enum.flat_map(fn
          {:case, _, [_subject, [{:do, clauses}]]} -> case_false_successes(clauses)
          {:with, _, args} -> with_false_successes(List.last(args))
        end)
        |> Enum.map(&build_issue(&1, name))

      nil ->
        []
    end
  end

  defp false_successes(_body, _name), do: []

  # The `case` and `with` expressions whose value is the value of
  # `expression`.
  defp result_expressions({:__block__, _, [_ | _] = statements}),
    do: statements |> List.last() |> result_expressions()

  defp result_expressions({:case, _, [_subject, [{:do, clauses}]]} = node) when is_list(clauses),
    do: [node | clause_results(clauses)]

  defp result_expressions({:with, _, [_ | _] = args} = node) do
    case List.last(args) do
      blocks when is_list(blocks) -> [node | Enum.flat_map(blocks, &block_results/1)]
      _ -> []
    end
  end

  defp result_expressions({:cond, _, [[{:do, clauses}]]}) when is_list(clauses),
    do: clause_results(clauses)

  defp result_expressions({branch, _, [_condition, blocks]})
       when branch in [:if, :unless] and is_list(blocks),
       do: Enum.flat_map(blocks, &block_results/1)

  defp result_expressions(_expression), do: []

  defp block_results({:else, clauses}) when is_list(clauses), do: clause_results(clauses)
  defp block_results({_key, body}), do: result_expressions(body)
  defp block_results(_other), do: []

  defp clause_results(clauses) do
    Enum.flat_map(clauses, fn
      {:->, _, [_patterns, body]} -> result_expressions(body)
      _ -> []
    end)
  end

  defp case_false_successes(clauses) do
    ok_bodies = for {:->, _, [[pattern], body]} <- clauses, ok_pattern?(pattern), do: body

    if ok_bodies != [] and not Enum.any?(ok_bodies, &signals_failure?/1),
      do: Enum.filter(clauses, &false_success_clause?/1),
      else: []
  end

  defp with_false_successes(blocks) do
    with true <- Keyword.keyword?(blocks),
         {:ok, body} <- Keyword.fetch(blocks, :do),
         {:ok, else_clauses} when is_list(else_clauses) <- Keyword.fetch(blocks, :else),
         false <- signals_failure?(body) do
      Enum.filter(else_clauses, &false_success_clause?/1)
    else
      _ -> []
    end
  end

  defp false_success_clause?({:->, _, [[pattern], body]}),
    do: catch_all_error?(pattern) and success_value?(body)

  defp false_success_clause?(_clause), do: false

  defp ok_pattern?(:ok), do: true
  defp ok_pattern?({:when, _, [pattern | _guard]}), do: ok_pattern?(pattern)
  defp ok_pattern?({:=, _, [left, right]}), do: ok_pattern?(left) or ok_pattern?(right)
  defp ok_pattern?(pattern), do: match?([:ok | _], tuple_items(pattern))

  defp catch_all_error?(pattern) do
    case tuple_items(pattern) do
      [:error | [_ | _] = payload] -> Enum.all?(payload, &variable?/1)
      _ -> false
    end
  end

  defp variable?({name, _, context}) when is_atom(name) and is_atom(context), do: true
  defp variable?(_pattern), do: false

  defp success_value?(value) when value in [:ok, true, []], do: true

  defp success_value?(value) do
    case tuple_items(value) do
      [:ok | payload] -> Enum.all?(payload, &literal?/1)
      _ -> false
    end
  end

  defp literal?(value)
       when is_atom(value) or is_number(value) or is_binary(value) or value == [],
       do: true

  defp literal?({:%{}, _, []}), do: true
  defp literal?(_value), do: false

  defp tuple_items({left, right}), do: [left, right]
  defp tuple_items({:{}, _, items}) when is_list(items), do: items
  defp tuple_items(_other), do: []

  # True when the code names a failure: an `:error` atom (bare or as a
  # tuple tag), `false`, a `raise`/`throw`/`exit`, or a result tuple
  # tagged with an atom other than `:ok`.
  defp signals_failure?(body) do
    other_tag?(result_value(body)) or names_failure?(body)
  end

  defp result_value({:__block__, _, [_ | _] = statements}), do: List.last(statements)
  defp result_value(value), do: value

  defp other_tag?(value),
    do: match?([tag | _] when is_atom(tag) and tag not in [:ok, nil, true], tuple_items(value))

  defp names_failure?(body) do
    {_ast, found?} =
      Macro.prewalk(body, false, fn
        node, _found when node in [:error, false] -> {node, true}
        {exit, _, args} = node, _found when exit in [:raise, :throw, :exit] and is_list(args) -> {node, true}
        node, found -> {node, found}
      end)

    found?
  end

  defp build_issue({:->, meta, [[pattern], body]}, name) do
    %Issue{
      rule: :false_success_error,
      message:
        "`#{name}` returns `#{Macro.to_string(body)}` for " <>
          "`#{Macro.to_string(pattern)}`: every error from the checked step is " <>
          "reported as success and the reason is discarded. Return the error, or " <>
          "match the specific reason that is acceptable.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
