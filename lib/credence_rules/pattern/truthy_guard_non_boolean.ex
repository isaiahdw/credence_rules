defmodule CredenceRules.Pattern.TruthyGuardNonBoolean do
  @moduledoc """
  Safety rule: a `when` guard must evaluate to the **literal
  boolean `true`** for the clause to match. Truthy non-boolean
  values (atoms, integers, lists, maps) do NOT pass the guard —
  the clause is silently skipped.

  This is one of the most common ways LLMs misapply patterns
  learned from JavaScript / Python / Ruby. In those languages,
  `if value` and `if value != null` are interchangeable. In
  Elixir guards, they're not:

      def handle(value) when value do      # ← BUG: only matches when value === true
        process(value)
      end

  If `value` is `:ok`, `[1, 2]`, `42`, or any non-`true` truthy
  value, the clause is **skipped without warning**. The function
  may raise `FunctionClauseError`, fall through to a less-specific
  clause, or silently misbehave depending on the other clauses.

  From the [Elixir patterns-and-guards docs](https://hexdocs.pm/elixir/patterns-and-guards.html):

  > If an expression evaluates to a non-boolean value (i.e. any
  > value other than `true` or `false`), the entire guard
  > expression fails to match.

  ## Bad

      def handle(value) when value do
        process(value)
      end

      def handle(%{enabled: enabled}) when enabled do
        start()
      end

      def fetch(state) when state.socket do
        :socket.send(state.socket, "hi")
      end

      def lookup(opts) when Map.get(opts, :id) do
        find(Map.get(opts, :id))
      end

  Each guard uses a value as if it were a boolean test. The
  clause matches only when the value is literally `true`.

  ## Good

  Two reliable rewrites:

  **Explicit nil/false rejection in the guard:**

      def handle(value) when value != nil and value != false do
        process(value)
      end

      def fetch(state) when state.socket != nil do
        :socket.send(state.socket, "hi")
      end

  **Pattern-match the boolean directly:**

      def handle(%{enabled: true}) do
        start()
      end

      def handle(%{enabled: false}), do: :disabled

  ## Detection

  Flags `def` / `defp` / `defmacro` / `defmacrop` heads with a
  `when` guard that tests one of these **value reads** for truth:

  - **Bare variable**: `when value`
  - **Dot field access**: `when state.flag`, `when conn.assigns.user`
  - **`Map.get/2,3`**: `when Map.get(opts, :id)` (exact `Map`
    module — `MyApp.Map.get` doesn't match)
  - **`Keyword.get/2,3`**: same
  - **Bracket access**: `when opts[:flag]`

  The read is found as the whole guard, as an operand of `and` /
  `or`, or in any of several `when` clauses on one head
  (`when is_atom(x) when x`). The first one found is reported.

  ## What's NOT flagged

  - A read named with a trailing `?`: `when done?`,
    `when entry.done?`, `when opts[:force?]`,
    `when Map.get(opts, :force?)`. The name says the value is a
    boolean.
  - Any other call: `is_atom(value)`, a `defguard` of the project
    (`is_cell(x)`), `Record.is_record(x, :tag)`, `match?/2`. A call in
    a guard is a guard, and guards return booleans.
  - `when value != nil`, `when x > 0` — comparisons
  - `when value in [:a, :b, :c]`, `when n in 1..10` — `in` operator
  - `when not flag` — `not` raises on a non-boolean instead of
    skipping the clause
  - `when value === true` — explicit boolean compare
  """

  use CredenceRules.Rule

  @severity :high
  @confidence :high

  @hint """
  Guards require `true` (literally), not truthy. Two fixes:

      # Explicit nil/false rejection
      def handle(value) when value != nil and value != false do
        process(value)
      end

      # Pattern-match the boolean directly
      def handle(%{enabled: true}) do
        start()
      end

      def handle(%{enabled: false}), do: :disabled

  For maps with a field that could be `nil` OR `false` OR a real
  value, use a separate pattern:

      def fetch(%{socket: socket}) when socket != nil and socket != false do
        :socket.send(socket, "hi")
      end
  """

  @carve_outs [
    "Any call in the guard other than `Map.get` / `Keyword.get` — `is_*` predicates, project `defguard`s, `match?/2` — returns a boolean. Auto-skipped.",
    "Guards using comparison operators (`>`, `<`, `==`, `===`, `!=`, `!==`, `>=`, `<=`) or `in` — return boolean. Auto-skipped.",
    "A variable, field or key named with a trailing `?` (`when entry.done?`) holds a boolean by convention. Auto-skipped.",
    "A field typed `boolean()` read as `when state.flag` is correct as written; the rule cannot see the type."
  ]

  @impl true
  def priority, do: 485

  @impl true
  def check(ast, _opts) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        # Match def / defp / defmacro / defmacrop heads with a guard
        {def_kind, _meta, [{:when, when_meta, [head, guard]}, _kw]} = node, acc
        when def_kind in [:def, :defp, :defmacro, :defmacrop] ->
          case non_boolean_problem(guard) do
            nil ->
              {node, acc}

            problem_expr ->
              name = head_name(head)
              {node, [build_issue(when_meta, name, problem_expr) | acc]}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  # Returns the first value read tested for truth, or nil if the
  # guard has none.
  defp non_boolean_problem({op, _, [left, right]}) when op in [:when, :and, :or],
    do: non_boolean_problem(left) || non_boolean_problem(right)

  defp non_boolean_problem({name, _, ctx} = variable) when is_atom(name) and is_atom(ctx),
    do: unless_predicate(name, variable)

  defp non_boolean_problem({{:., _, [Access, :get]}, _, [_container, key]} = access),
    do: unless_predicate(key, access)

  defp non_boolean_problem(
         {{:., _, [{:__aliases__, _, [module]}, :get]}, _, [_container, key | _] = args} = call
       )
       when module in [:Map, :Keyword] and length(args) in [2, 3],
       do: unless_predicate(key, call)

  # `state.flag`: a field read has no parentheses and no arguments.
  defp non_boolean_problem({{:., _, [subject, field]}, meta, []} = read) when is_atom(field) do
    if Keyword.get(meta, :no_parens) == true and not match?({:__aliases__, _, _}, subject),
      do: unless_predicate(field, read)
  end

  defp non_boolean_problem(_), do: nil

  # `read`, or nil when it is named with a trailing `?`.
  defp unless_predicate(name, read) when is_atom(name) do
    if not (name |> Atom.to_string() |> String.ends_with?("?")), do: read
  end

  defp unless_predicate(_name, read), do: read

  defp head_name({:when, _, [inner, _]}), do: head_name(inner)
  defp head_name({name, _, _}) when is_atom(name), do: name
  defp head_name(_), do: :unknown

  defp build_issue(meta, name, problem_expr) do
    %Issue{
      rule: :truthy_guard_non_boolean,
      message:
        "`def #{name}(...) when #{Macro.to_string(problem_expr)}` — guards require " <>
          "the literal boolean `true`, not just truthy. If `#{Macro.to_string(problem_expr)}` " <>
          "is anything other than `true` or `false`, this clause is SILENTLY skipped. " <>
          "Use `when #{Macro.to_string(problem_expr)} != nil and #{Macro.to_string(problem_expr)} != false` " <>
          "or pattern-match the boolean directly in the head.",
      meta: %{line: Keyword.get(meta, :line), function: name}
    }
  end
end
