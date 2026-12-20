defmodule CredenceRules.Pattern.StringToAtomUnsafe do
  @moduledoc """
  Safety rule: `String.to_atom/1` and `:erlang.binary_to_atom/1,2`
  silently grow the atom table.

  Atoms are not garbage-collected. Every distinct atom occupies a slot
  in the global atom table (default capacity ~1M). Once exhausted, the
  BEAM crashes the entire node — there's no way to free atoms. Any
  code path that turns *untrusted input* into atoms via `to_atom` is
  a DoS vector.

  The fix is `String.to_existing_atom/1` (or
  `:erlang.binary_to_existing_atom/1,2`) which raises `ArgumentError`
  if the atom doesn't already exist. Trusted, bounded inputs (a
  whitelist of rule names, a fixed enum) are safe with `to_atom`; the
  rule skips the bounded shapes it can recognise (see "Not flagged")
  and reports the rest for review.

  ## Bad

      # `name` comes from a JSON payload — attacker controls the
      # atom-table-growth rate.
      type = String.to_atom(payload["type"])

  ## Good

      # The atom exists if and only if your code already mentions it
      # somewhere — bounded by your own surface area.
      type = String.to_existing_atom(payload["type"])

  ## Atom-literal interpolation is a different rule

  Elixir lowers `:"a_\#{b}"` to `:erlang.binary_to_atom(<<…>>, :utf8)`
  — the exact call this rule matches. Those sites are reported by
  `atom_interpolation` instead, because the advice below does not fit
  them: there is no interpolation sugar for `binary_to_existing_atom`,
  so "use the existing-atom variant" is not an actionable fix. This
  rule defers to
  `CredenceRules.Pattern.AtomInterpolation.interpolated_binary?/1`
  so each site is reported exactly once.

  What stays here: `String.to_atom/1`, `:erlang.list_to_atom/1`, and
  `binary_to_atom` on a non-literal first argument — where swapping in
  the existing-atom variant is the right fix as written.

  ## Not flagged

  - **Test files**: a file under a `test` directory, a `*_test.exs`
    file, or a module that uses `ExUnit.Case`.
  - **A value checked against an allowlist**: the argument is a
    variable that a surrounding guard or condition tests with `in` —
    a `when` guard on the function head or on a `case` / `fn` clause,
    a `cond` clause, the `if` whose `do` block holds the call, or a
    `for` filter.

        def language(name) when name in ["elixir", "erlang"], do: String.to_atom(name)

        if level in levels, do: String.to_atom(level)

  - **A value drawn from a fixed collection**: the argument is a
    variable that iterates a literal list, a `~w` sigil, a literal
    range or a module attribute, in a `for` generator or an `Enum`
    function.
  - **The name of an atom, read back**: the argument is, or is a
    variable matched from, `Atom.to_string/1`, or iterates a list
    built from it. The atom exists already.

        names = for {var, _} <- vars, name = Atom.to_string(var), do: name
        for name <- names, do: Keyword.get(binding, String.to_atom(name))

  - **An environment variable**: the argument is, or is a variable
    matched from, `System.get_env/1,2` or `System.fetch_env!/1`, also
    through `String.trim/1`, `String.downcase/1`, `String.upcase/1`,
    `String.capitalize/1` and `String.split/2,3`. The operator sets it
    once, for the life of the node.

        if keys = System.get_env("LOG_METADATA") do
          for key <- String.split(keys, ","), do: String.to_atom(key)
        end

  - **An internal name built around an argument**: the argument is an
    interpolated string with literal text in which every interpolated
    value is a parameter of the enclosing `defp`, or an allowlisted or
    iterated variable as above: `String.to_atom("old_\#{flag}")`.
  - **Node names and cookies**: the argument, or the variable the
    result is matched into, is named for a node or a cookie
    (`String.to_atom(cookie)`, `node = String.to_atom(data.name)`,
    `String.to_atom(NodePool.get_name())`,
    `String.to_atom(System.fetch_env!("RELEASE_COOKIE"))`).
    Distribution takes both as atoms, so a new atom is the only option.

  ## Allowlist

  When you legitimately need to mint new atoms from a bounded source
  (e.g. test-rule discovery, codegen), suppress with a reason:

      # credence:string_to_atom_unsafe — bounded: keys come from the
      #   compile-time @rule_names list, not from user input
      type = String.to_atom(name)
  """

  use CredenceRules.Rule

  @confidence :medium

  @do_not "Do not swap to `List.to_atom/1` or `Module.concat/1`: the atom table still grows with the input."

  alias CredenceRules.{AtomSource, TestPath}
  alias CredenceRules.Pattern.AtomInterpolation

  @distribution_words ~w(node nodes cookie cookies)

  @impl true
  def priority, do: 470

  @impl true
  def check(ast, opts) do
    if TestPath.test_code?(ast, opts) do
      []
    else
      for {node, context} <- AtomSource.sites(ast, &(conversion(&1) != nil)),
          {meta, arg, name, replacement} = conversion(node),
          not bounded?(arg, context),
          not distribution_name?(arg, context),
          do: build_issue(meta, name, replacement)
    end
  end

  defp conversion({{:., _, [{:__aliases__, _, [:String]}, :to_atom]}, meta, [arg]}),
    do: {meta, arg, "String.to_atom/1", "String.to_existing_atom/1"}

  # `:"a_#{b}"` lowers to `:erlang.binary_to_atom/2` and belongs to
  # `atom_interpolation`.
  defp conversion({{:., _, [:erlang, :binary_to_atom]}, meta, [arg | _] = args})
       when length(args) in [1, 2] do
    if not AtomInterpolation.interpolated_binary?(arg),
      do: {meta, arg, ":erlang.binary_to_atom/#{length(args)}", ":erlang.binary_to_existing_atom"}
  end

  defp conversion({{:., _, [:erlang, :list_to_atom]}, meta, [arg]}),
    do: {meta, arg, ":erlang.list_to_atom/1", ":erlang.list_to_existing_atom"}

  defp conversion(_node), do: nil

  defp bounded?(arg, context) do
    AtomSource.bounded_value?(arg, context) or
      (AtomSource.literal_text(arg) != "" and
         AtomSource.interpolates_only?(arg, AtomInterpolation.internal_names(context)))
  end

  defp distribution_name?(arg, context) do
    [context.assigned_to | subject_names(arg)]
    |> Enum.flat_map(&words/1)
    |> Enum.any?(&(&1 in @distribution_words))
  end

  # The names that say what the argument is: a variable, the field read,
  # or the function called with its module and string arguments.
  defp subject_names({name, _, var_context}) when is_atom(name) and is_atom(var_context), do: [name]

  defp subject_names({{:., _, [target, name]}, _, args}) when is_atom(name) and is_list(args) do
    segments =
      case target do
        {:__aliases__, _, segments} -> segments
        _target -> []
      end

    [name | segments] ++ Enum.filter(args, &is_binary/1)
  end

  defp subject_names({name, _, args}) when is_atom(name) and is_list(args), do: [name]
  defp subject_names(_arg), do: []

  defp words(nil), do: []

  defp words(name) do
    name
    |> to_string()
    |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1_\\2")
    |> String.downcase()
    |> String.split(~r/[^a-z0-9]+/, trim: true)
  end

  defp build_issue(meta, name, replacement) do
    %Issue{
      rule: :string_to_atom_unsafe,
      message:
        "`#{name}` grows the atom table without bound — DoS risk on " <>
          "untrusted input. Use `#{replacement}` to require the atom to " <>
          "already exist, or suppress with a comment if the input set is " <>
          "demonstrably bounded.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
