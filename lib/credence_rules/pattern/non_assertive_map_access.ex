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
    `conn.assigns[:current_user]`, `socket.assigns[:page]`), `private`
    (`conn.private[:plug_session]`, `email.private[:type]`) and the
    ExUnit `tags`.
  - **Receivers the function shows to be a keyword list** — a variable
    that the same function passes to a `Keyword` function
    (`Keyword.keys(web)`), or matches from a call that returns one: an
    Erlang function (`info = :erlang.fun_info(fun)` — Erlang returns
    property lists), `Application.get_env/2,3` and its siblings, a
    `Keyword` function that builds a list, or the bindings of
    `Code.eval_file/1` and its siblings
    (`{_, bindings} = Code.eval_file(path)`).
  - **Receivers the function also reads assertively** — a variable that
    the same function reads with a dot (`info.reevaluate`) or matches
    against a map pattern with keys (`%{source: source} = info`). The
    required keys are read assertively, so the bracket marks the
    optional one.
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
  - **A read whose `nil` raises where it is read** — the value is
    dereferenced or called at once (`form[:name].value`,
    `queries[:recent].(limit)`), is an operand of `+`, `-`, `*`, `/` or
    `<>`, or is the first argument of `div/2`, `rem/2` or of a
    `String`, `Integer` or `Float` function
    (`Integer.to_string(data[:limit])`). A missing key is not silent
    there.
  - **`mix.exs`** — project, dependency and release configuration are
    keyword lists.

  "The same function" is one `def` / `defp` / `defmacro` clause, or one
  `test` / `setup` block.
  """

  use CredenceRules.Rule

  @confidence :medium

  @do_not "Do not switch a required key to `Map.get/2`: a missing key still yields `nil`."

  @keyword_list_var_names ~w(opts options config params attrs args meta)

  @keyword_list_var_suffixes ~w(_opts _options _config _params _attrs _args _meta)

  @optional_key_names ~w(assigns private tags)

  @boolean_operators [:||, :&&, :or, :and]

  @assertions [:assert, :refute]

  @equality_operators [:==, :===, :!=, :!==]

  @path_macros [put_in: 2, update_in: 2, get_and_update_in: 2, pop_in: 1, get_in: 1]

  @definitions [:def, :defp, :defmacro, :defmacrop]

  @test_blocks [:test, :setup, :setup_all, :property]

  # `nil` as an operand or first argument of these raises.
  @raising_operators [:+, :-, :*, :/, :<>]

  @raising_functions [:div, :rem]

  @raising_modules [:String, :Integer, :Float]

  @keyword_application_functions [:get_env, :fetch_env!, :get_all_env, :compile_env, :compile_env!]

  @keyword_building_functions [
    :new,
    :merge,
    :put,
    :put_new,
    :delete,
    :drop,
    :take,
    :update,
    :filter,
    :reject,
    :validate!
  ]

  @eval_functions [:eval_file, :eval_string, :eval_quoted]

  @impl true
  def priority, do: 310

  @impl true
  def check(ast, opts) do
    if mix_exs?(opts), do: [], else: ast |> scan() |> Enum.sort_by(& &1.meta.line)
  end

  defp mix_exs?(opts) do
    case Keyword.get(opts, :source_path) do
      path when is_binary(path) -> Path.basename(path) == "mix.exs"
      _ -> false
    end
  end

  # Scans one scope — a function clause, a test block, or the code
  # around them — with what that scope shows about its variables.
  # Nested scopes are scanned on their own.
  defp scan(ast) do
    body = scope_body(ast)
    known = known_receivers(body)

    {_ast, issues} =
      Macro.prewalk(body, [], fn node, acc ->
        if scope?(node),
          do: {[], Enum.reverse(scan(node), acc)},
          else: visit(node, known, acc)
      end)

    Enum.reverse(issues)
  end

  defp scope?({kind, _, [_head, blocks]}) when kind in @definitions and is_list(blocks), do: true
  defp scope?({name, _, [_ | _]}) when name in @test_blocks, do: true
  defp scope?(_node), do: false

  defp scope_body({_name, _, args} = node), do: if(scope?(node), do: args, else: node)
  defp scope_body(node), do: node

  # `& &1[:key]`: the capture is the read itself, used as a
  # projection or a truthiness filter.
  defp visit({:&, _, [{{:., _, [Access, :get]}, _, [{:&, _, [index]}, _key]}]}, _known, acc)
       when is_integer(index),
       do: {[], acc}

  # `assert actual == expected`: the expected side is still read.
  defp visit({name, _meta, [{op, _, [_actual, expected]} | _]}, _known, acc)
       when name in @assertions and op in @equality_operators,
       do: {[expected], acc}

  defp visit({name, _meta, args}, _known, acc) when name in @assertions and is_list(args),
    do: {[], acc}

  defp visit({op, meta, [lhs, rhs]}, _known, acc) when op in [:||, :&&],
    do: {{op, meta, [strip_tested(lhs), rhs]}, acc}

  defp visit({kind, meta, [condition | rest]}, _known, acc)
       when kind in [:if, :unless, :case] and rest != [],
       do: {{kind, meta, [strip_tested(condition) | rest]}, acc}

  defp visit({:cond, meta, [[do: clauses]]}, _known, acc) when is_list(clauses),
    do: {{:cond, meta, [[do: Enum.map(clauses, &strip_cond_clause/1)]]}, acc}

  defp visit({op, meta, operands}, _known, acc) when op in @raising_operators and is_list(operands),
    do: {{op, meta, Enum.map(operands, &strip_read/1)}, acc}

  defp visit({name, meta, [first | rest]}, _known, acc) when name in @raising_functions,
    do: {{name, meta, [strip_read(first) | rest]}, acc}

  defp visit({{:., _, [{:__aliases__, _, [module]}, _]} = callee, meta, [first | rest]}, _known, acc)
       when module in @raising_modules,
       do: {{callee, meta, [strip_read(first) | rest]}, acc}

  defp visit(
         {:|>, meta, [piped, {{:., _, [{:__aliases__, _, [module]}, _]}, _, args} = call]},
         _known,
         acc
       )
       when module in @raising_modules and is_list(args),
       do: {{:|>, meta, [strip_read(piped), call]}, acc}

  # `m[:k].field`, `m[:k].(args)`: `nil` raises where it is read.
  defp visit(
         {{:., dot_meta, [{{:., _, [Access, :get]}, _, [_, _]} = read | field]}, meta, args},
         _known,
         acc
       )
       when is_list(args),
       do: {{{:., dot_meta, [strip_read(read) | field]}, meta, args}, acc}

  defp visit({name, meta, [_path | rest] = args} = node, _known, acc) when is_atom(name) do
    if {name, length(args)} in @path_macros,
      do: {{name, meta, rest}, acc},
      else: {node, acc}
  end

  # `m[:atom]` parses as `{{:., meta, [Access, :get]}, meta, [m_ast, key]}`
  # with `from_brackets: true` in the inner meta. The `Access` reference
  # is a bare atom, NOT a `{:__aliases__, _, [:Access]}` node — that
  # distinguishes it from an explicit `Access.get(...)` call.
  defp visit({{:., inner_meta, [Access, :get]}, outer_meta, [container, key]} = node, known, acc) do
    flag? =
      (from_brackets?(inner_meta) or from_brackets?(outer_meta)) and
        is_atom(key) and key not in [nil, true, false] and
        not exempt_receiver?(container, known)

    if flag?,
      do: {node, [build_issue(outer_meta, container, key) | acc]},
      else: {node, acc}
  end

  defp visit(node, _known, acc), do: {node, acc}

  # The variables a scope shows to be a keyword list or reads
  # assertively. Nested scopes are left out.
  defp known_receivers(body) do
    {_ast, names} =
      Macro.prewalk(body, MapSet.new(), fn node, acc ->
        if scope?(node),
          do: {[], acc},
          else: {node, Enum.into(shown_by(node), acc)}
      end)

    names
  end

  # `var = :erlang.fun_info(fun)`, `var = Application.get_env(:app, :key)`.
  defp shown_by({:=, _, [{name, _, ctx}, value]}) when is_atom(name) and is_atom(ctx),
    do: if(returns_keyword?(value), do: [name], else: [])

  # `{result, bindings} = Code.eval_file(path)`.
  defp shown_by({:=, _, [{_result, {name, _, ctx}}, {{:., _, [{:__aliases__, _, [:Code]}, function]}, _, _}]})
       when is_atom(name) and is_atom(ctx) and function in @eval_functions,
       do: [name]

  # `%{source: source} = info`.
  defp shown_by({:=, _, [{:%{}, _, [_ | _]}, {name, _, ctx}]}) when is_atom(name) and is_atom(ctx),
    do: [name]

  # `Keyword.keys(web)`.
  defp shown_by({{:., _, [{:__aliases__, _, [:Keyword]}, _]}, _, [{name, _, ctx} | _]})
       when is_atom(name) and is_atom(ctx),
       do: [name]

  # `web |> Keyword.keys()`.
  defp shown_by({:|>, _, [{name, _, ctx}, {{:., _, [{:__aliases__, _, [:Keyword]}, _]}, _, _}]})
       when is_atom(name) and is_atom(ctx),
       do: [name]

  # `info.reevaluate`: a field read has no parentheses.
  defp shown_by({{:., _, [{name, _, ctx}, field]}, meta, []})
       when is_atom(name) and is_atom(ctx) and is_atom(field),
       do: if(Keyword.get(meta, :no_parens) == true, do: [name], else: [])

  defp shown_by(_node), do: []

  defp returns_keyword?({{:., _, [module, function]}, _, args})
       when is_atom(module) and is_atom(function) and is_list(args),
       do: erlang_module?(module)

  defp returns_keyword?({{:., _, [{:__aliases__, _, [:Application]}, function]}, _, _}),
    do: function in @keyword_application_functions

  defp returns_keyword?({{:., _, [{:__aliases__, _, [:Keyword]}, function]}, _, _}),
    do: function in @keyword_building_functions

  defp returns_keyword?({:|>, _, [_piped, call]}), do: returns_keyword?(call)
  defp returns_keyword?(_value), do: false

  defp erlang_module?(module), do: not String.starts_with?(Atom.to_string(module), "Elixir.")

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

  # A bracket read in a position where `nil` raises, replaced by its
  # receiver.
  defp strip_read({{:., _, [Access, :get]}, _, [container, _key]}), do: strip_read(container)
  defp strip_read(other), do: other

  # A second bracket: `config[:http][:port]`.
  defp exempt_receiver?({{:., _, [Access, :get]}, _, [container, _key]}, known),
    do: exempt_receiver?(container, known)

  # A module attribute: `@defaults[:port]`.
  defp exempt_receiver?({:@, _, _}, _known), do: false

  # A capture argument: `&1[:ref]`.
  defp exempt_receiver?({:&, _, [index]}, _known) when is_integer(index), do: false

  # A variable.
  defp exempt_receiver?({name, _, ctx}, known) when is_atom(name) and is_atom(ctx),
    do: exempt_name?(name) or MapSet.member?(known, name)

  # A local call: `fetch_env()[:port]`.
  defp exempt_receiver?({name, _, args}, _known) when is_atom(name) and is_list(args), do: true

  # A field read (`node.meta`, `conn.assigns`) or a remote call
  # (`Mod.config()`): the field read has no parentheses.
  defp exempt_receiver?({{:., _, [_target, field]}, meta, args}, _known)
       when is_atom(field) and is_list(args),
       do: args != [] or Keyword.get(meta, :no_parens) != true or exempt_name?(field)

  defp exempt_receiver?(_container, _known), do: false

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
