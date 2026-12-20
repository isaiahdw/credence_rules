defmodule CredenceRules.Pattern.NonAssertiveMapAccess do
  @moduledoc """
  Idiomatic rule: `map[:atom_key]` with a literal atom key silently
  returns `nil` when the key is missing — usually a bug.

  Elixir gives you two ways to read a map's value:

  - `map.atom_key` — assertive. Raises `KeyError` if missing.
  - `map[:atom_key]` — non-assertive. Returns `nil` if missing.

  The official Elixir
  [anti-pattern doc](https://hexdocs.pm/elixir/main/code-anti-patterns.html#non-assertive-map-access)
  recommends `map.key` for **required** fields and reserves `map[:key]`
  for genuinely optional fields where `nil` is a valid sentinel.

  In practice, LLM-generated code reaches for `map[:key]` uniformly
  because:

  - it works on any `Access`-implementing container (so the LLM
    doesn't have to think about whether the value is a map or a Keyword)
  - the failure mode is silent — tests that don't assert on the return
    value pass even when the key is wrong

  ## Bad

      def email(user) do
        user[:email]      # if :email is required, this hides typos
      end

  ## Good

      def email(user) do
        user.email        # raises if :email is missing — bug surfaces immediately
      end

      # Or, if email really is optional:
      def email(user) do
        Map.get(user, :email)     # explicit "may be missing"
      end

  ## Not flagged

  - Variable keys (`map[k]`) and string keys (`map["k"]`).
  - **Receivers named like a keyword list** — `opts`, `options`,
    `config`, `params`, `attrs`, `args`, `meta`, and any name ending in
    `_opts` / `_options` / `_config` / `_params` / `_attrs` / `_args` /
    `_meta`, as a variable or as a field read (`node.meta[:line]`,
    `state.opts[:timeout]`). `kw[:atom]` is the idiomatic keyword read.
  - **Receivers whose keys are optional by design** — `assigns` (also
    `conn.assigns[:current_user]`, `socket.assigns[:page]`) and the
    ExUnit `tags`.
  - **Call results** — `fetch_env()[:port]`, `Mod.__opts__()[:queue]`.
    A function that returns something read by bracket returns a
    keyword list far more often than a map.
  - **A second bracket on any of the above** — `config[:http][:port]`.
  - **A read whose `nil` is branched on where it is read** — the
    condition of `if` / `unless` / `cond` (also behind `=`, `!`, `&&`,
    `||`: `if topics = context[:topics] do`), the subject of `case`,
    and the left side of `||` / `&&` (`user[:name] || "anonymous"`).
  - **A capture that is only the read** — `Enum.filter(rows, & &1[:basic])`
    selects on an optional key. `&(&1[:ref] == ref)` is flagged.
  - **The value under test in `assert` / `refute`** — a missing key
    fails `assert errors[:name] == "is invalid"`. The expected side of
    an equality is still checked: `assert found == context[:person]`
    passes when both sides are `nil`.
  - **The path argument of `put_in/2`, `update_in/2`,
    `get_and_update_in/2`, `pop_in/1` and `get_in/1`** — the brackets
    there are path syntax, not a read.
  """

  use CredenceRules.Rule

  @confidence :medium

  @do_not "Do not switch a required key to `Map.get/2`: a missing key still yields `nil`."

  @keyword_list_var_names ~w(opts options config params attrs args meta)

  @keyword_list_var_suffixes ~w(_opts _options _config _params _attrs _args _meta)

  @optional_key_names ~w(assigns tags)

  @boolean_operators [:||, :&&, :or, :and]

  @assertions [:assert, :refute]

  @equality_operators [:==, :===, :!=, :!==]

  @path_macros [put_in: 2, update_in: 2, get_and_update_in: 2, pop_in: 1, get_in: 1]

  @impl true
  def priority, do: 310

  @impl true
  def check(ast, _opts) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        # `& &1[:key]`: the capture is the read itself, used as a
        # projection or a truthiness filter.
        {:&, _, [{{:., _, [Access, :get]}, _, [{:&, _, [index]}, _key]}]}, acc when is_integer(index) ->
          {[], acc}

        # `assert actual == expected`: the expected side is still read.
        {name, _meta, [{op, _, [_actual, expected]} | _]}, acc
        when name in @assertions and op in @equality_operators ->
          {[expected], acc}

        {name, _meta, args}, acc when name in @assertions and is_list(args) ->
          {[], acc}

        {op, meta, [lhs, rhs]}, acc when op in [:||, :&&] ->
          {{op, meta, [strip_tested(lhs), rhs]}, acc}

        {kind, meta, [condition | rest]}, acc when kind in [:if, :unless, :case] and rest != [] ->
          {{kind, meta, [strip_tested(condition) | rest]}, acc}

        {:cond, meta, [[do: clauses]]}, acc when is_list(clauses) ->
          {{:cond, meta, [[do: Enum.map(clauses, &strip_cond_clause/1)]]}, acc}

        {name, meta, [_path | rest] = args} = node, acc when is_atom(name) ->
          if {name, length(args)} in @path_macros,
            do: {{name, meta, rest}, acc},
            else: {node, acc}

        # `m[:atom]` parses as `{{:., meta, [Access, :get]}, meta, [m_ast, key]}`
        # with `from_brackets: true` in the inner meta. The `Access` reference
        # is a bare atom, NOT a `{:__aliases__, _, [:Access]}` node — that
        # distinguishes it from an explicit `Access.get(...)` call.
        {{:., inner_meta, [Access, :get]}, outer_meta, [container, key]} = node, acc ->
          flag? =
            (from_brackets?(inner_meta) or from_brackets?(outer_meta)) and
              is_atom(key) and key not in [nil, true, false] and
              not exempt_receiver?(container)

          if flag?,
            do: {node, [build_issue(outer_meta, container, key) | acc]},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  defp from_brackets?(meta), do: Keyword.get(meta, :from_brackets) == true

  defp strip_cond_clause({:->, meta, [[condition], body]}),
    do: {:->, meta, [[strip_tested(condition)], body]}

  defp strip_cond_clause(other), do: other

  # An expression in a tested position with its bracket reads removed.
  # Looks through the operators and tuples that pass the read on to the
  # test: `x = m[:k]`, `!m[:k]`, `a[:x] && b[:y]`, `{a[:x], b[:y]}`.
  defp strip_tested({{:., _, [Access, :get]}, _, [container, _key]}), do: strip_tested(container)

  defp strip_tested({op, meta, [lhs, rhs]}) when op in @boolean_operators,
    do: {op, meta, [strip_tested(lhs), strip_tested(rhs)]}

  defp strip_tested({op, meta, [operand]}) when op in [:!, :not], do: {op, meta, [strip_tested(operand)]}
  defp strip_tested({:=, meta, [pattern, value]}), do: {:=, meta, [pattern, strip_tested(value)]}
  defp strip_tested({:{}, meta, elements}), do: {:{}, meta, Enum.map(elements, &strip_tested/1)}
  defp strip_tested({left, right}), do: {strip_tested(left), strip_tested(right)}
  defp strip_tested(other), do: other

  # A second bracket: `config[:http][:port]`.
  defp exempt_receiver?({{:., _, [Access, :get]}, _, [container, _key]}),
    do: exempt_receiver?(container)

  # A module attribute: `@defaults[:port]`.
  defp exempt_receiver?({:@, _, _}), do: false

  # A capture argument: `&1[:ref]`.
  defp exempt_receiver?({:&, _, [index]}) when is_integer(index), do: false

  # A variable.
  defp exempt_receiver?({name, _, ctx}) when is_atom(name) and is_atom(ctx),
    do: exempt_name?(name)

  # A local call: `fetch_env()[:port]`.
  defp exempt_receiver?({name, _, args}) when is_atom(name) and is_list(args), do: true

  # A field read (`node.meta`, `conn.assigns`) or a remote call
  # (`Mod.config()`): the field read has no parentheses.
  defp exempt_receiver?({{:., _, [_target, field]}, meta, args}) when is_atom(field) and is_list(args),
    do: args != [] or Keyword.get(meta, :no_parens) != true or exempt_name?(field)

  defp exempt_receiver?(_), do: false

  defp exempt_name?(name) do
    str = Atom.to_string(name)

    str in @keyword_list_var_names or str in @optional_key_names or
      Enum.any?(@keyword_list_var_suffixes, &String.ends_with?(str, &1))
  end

  defp build_issue(meta, container, key) do
    receiver = Macro.to_string(container)

    %Issue{
      rule: :non_assertive_map_access,
      message:
        "`#{receiver}[#{inspect(key)}]` (bracket access) silently returns `nil` if " <>
          "the key is missing — typo-friendly. Use `#{receiver}.#{key}` for required " <>
          "fields (raises `KeyError` on miss), or `Map.get(#{receiver}, #{inspect(key)})` " <>
          "if the field is genuinely optional and `nil` is a valid sentinel.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
