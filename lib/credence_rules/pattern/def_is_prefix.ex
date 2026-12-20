defmodule CredenceRules.Pattern.DefIsPrefix do
  @moduledoc """
  Convention rule: the `is_` prefix on a function name is reserved for
  guards.

  Elixir's standard library uses the `is_` prefix exclusively for
  guard-safe predicates: `is_atom/1`, `is_binary/1`, `is_list/1`,
  `is_map_key/2`, etc. These are defined via `defguard/1` (or as BIFs)
  so they can appear in `when` clauses and `case`/`with`/`cond` guards.

  A `def is_foo?` (or worse, `def is_foo`) is a function that *looks
  like* a guard but can't be used as one. Callers reading the code
  will reach for `when is_foo?(x)` and discover at compile time that
  it doesn't compile.

  Naming conventions:

  - **Boolean-returning regular functions:** `foo?/1` (`valid?/1`,
    `expired?/1`, `member?/2`)
  - **Boolean-returning guards:** `defguard is_foo(x) when …`
  - **Predicate over a value:** `Foo.valid?/1`, not `Foo.is_valid/1`

  ## Bad

      def is_valid_time?(cert), do: cert.not_after > now()

      # Caller can't write:
      def handle(cert) when is_valid_time?(cert), do: ...  # CompileError

  ## Good

      def valid_time?(cert), do: cert.not_after > now()

      # A body made of guard-safe calls can be a guard:
      defguard is_adult(user) when user.age >= 18

  ## Reporting

  One finding per name and arity, at the first clause. The message
  offers the `?` name. It also offers a `defguard` when the function
  has a single unguarded clause whose arguments are plain variables
  and whose body uses only operators and functions allowed in guards.
  """

  use CredenceRules.Rule

  @impl true
  def priority, do: 260

  @skipped_names ~w(is_list is_map is_binary)

  # The operators and Kernel functions allowed in guards.
  @guard_safe MapSet.new(
                ==: 2,
                !=: 2,
                ===: 2,
                !==: 2,
                <: 2,
                <=: 2,
                >: 2,
                >=: 2,
                and: 2,
                or: 2,
                not: 1,
                in: 2,
                +: 1,
                +: 2,
                -: 1,
                -: 2,
                *: 2,
                /: 2,
                abs: 1,
                binary_part: 3,
                bit_size: 1,
                byte_size: 1,
                ceil: 1,
                div: 2,
                elem: 2,
                floor: 1,
                hd: 1,
                is_atom: 1,
                is_binary: 1,
                is_bitstring: 1,
                is_boolean: 1,
                is_exception: 1,
                is_exception: 2,
                is_float: 1,
                is_function: 1,
                is_function: 2,
                is_integer: 1,
                is_list: 1,
                is_map: 1,
                is_map_key: 2,
                is_nil: 1,
                is_non_struct_map: 1,
                is_number: 1,
                is_pid: 1,
                is_port: 1,
                is_reference: 1,
                is_struct: 1,
                is_struct: 2,
                is_tuple: 1,
                length: 1,
                map_size: 1,
                node: 0,
                node: 1,
                rem: 2,
                round: 1,
                self: 0,
                tl: 1,
                trunc: 1,
                tuple_size: 1
              )

  @impl true
  def check(ast, _opts) do
    {_ast, clauses} =
      Macro.prewalk(ast, [], fn
        {kind, _meta, [head, body]} = node, acc when kind in [:def, :defp] ->
          case extract_name_meta(head) do
            {name, name_meta, args} ->
              str = Atom.to_string(name)

              if String.starts_with?(str, "is_") and str not in @skipped_names do
                clause = %{kind: kind, name: str, meta: name_meta, head: head, args: args, body: body}
                {node, [clause | acc]}
              else
                {node, acc}
              end

            :no ->
              {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    clauses
    |> Enum.reverse()
    |> Enum.group_by(&{&1.name, length(&1.args)})
    |> Enum.map(fn {_key, [first | _] = group} -> build_issue(first, guard_candidate?(group)) end)
    |> Enum.sort_by(& &1.meta.line)
  end

  defp extract_name_meta({:when, _, [inner, _]}), do: extract_name_meta(inner)

  defp extract_name_meta({name, meta, args}) when is_atom(name) and is_list(args),
    do: {name, meta, args}

  defp extract_name_meta(_), do: :no

  # A single unguarded clause over plain variables whose body is a
  # guard-safe expression.
  defp guard_candidate?([%{head: {:when, _, _}}]), do: false

  defp guard_candidate?([%{args: args, body: [{:do, body}]}]),
    do: Enum.all?(args, &variable?/1) and guard_safe?(body)

  defp guard_candidate?(_), do: false

  defp variable?({name, _, ctx}), do: is_atom(name) and is_atom(ctx)
  defp variable?(_), do: false

  defp guard_safe?({:__block__, _, _}), do: false
  defp guard_safe?({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: true

  # `user.age`: a field read on a guard-safe subject.
  defp guard_safe?({{:., _, [subject, field]}, meta, []}) when is_atom(field),
    do: Keyword.get(meta, :no_parens) == true and guard_safe?(subject)

  defp guard_safe?({name, _, args}) when is_atom(name) and is_list(args),
    do: MapSet.member?(@guard_safe, {name, length(args)}) and Enum.all?(args, &guard_safe?/1)

  defp guard_safe?(list) when is_list(list), do: Enum.all?(list, &guard_safe?/1)
  defp guard_safe?({left, right}), do: guard_safe?(left) and guard_safe?(right)
  defp guard_safe?(literal), do: is_atom(literal) or is_number(literal) or is_binary(literal)

  defp build_issue(clause, guard_candidate?) do
    %{kind: kind, name: name, meta: meta, args: args} = clause
    bare = name |> String.replace_prefix("is_", "") |> String.trim_trailing("?")

    guard_advice =
      if guard_candidate? do
        params = Enum.map_join(args, ", ", &Macro.to_string/1)
        ", or convert to `defguard is_#{bare}(#{params}) when …` if it should be guard-usable"
      else
        ""
      end

    %Issue{
      rule: :def_is_prefix,
      message:
        "`#{kind} #{name}` looks like a guard but isn't — the `is_` prefix is " <>
          "reserved for `defguard`-defined predicates that work in `when` " <>
          "clauses. Rename to `#{bare}?` (regular `?`-suffix predicate)" <>
          guard_advice <> ".",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
