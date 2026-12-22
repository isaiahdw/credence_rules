defmodule CredenceRules.Pattern.RepeatedSubtreeInModule do
  @moduledoc """
  DRY rule: within a single module, the same normalised AST subtree
  appearing across two or more `def` / `defp` bodies signals an
  extract-a-private-function opportunity.

  ## Bad

      defmodule Users do
        def fetch_owners(users) do
          users
          |> Enum.filter(&(&1.role == :owner))
          |> Enum.map(& &1.name)
          |> Enum.sort()
        end

        def fetch_admins(users) do
          users
          |> Enum.filter(&(&1.role == :admin))
          |> Enum.map(& &1.name)
          |> Enum.sort()
        end
      end

  ## Good

      defmodule Users do
        def fetch_owners(users), do: names_by_role(users, :owner)
        def fetch_admins(users), do: names_by_role(users, :admin)

        defp names_by_role(users, role) do
          users
          |> Enum.filter(&(&1.role == role))
          |> Enum.map(& &1.name)
          |> Enum.sort()
        end
      end

  ## Detection

  For each `defmodule` body, collect fragments (see
  `CredenceRules.AstFragments`) from two places:

  - every `def`/`defp` clause body: its subtrees, plus runs of up to
    four adjacent statements, so a copied sequence of short statements
    is compared as a sequence;
  - the module body itself: each multi-clause function, all clauses as
    one unit, so two functions made of the same short clauses are
    compared whole. Definition names are not part of the canonical
    form (see `CredenceRules.AstNormalize`).

  Fragments are grouped by canonical hash, and clusters appearing in
  **2+ distinct functions** are flagged. For a body fragment each
  clause counts as a function. Multiple occurrences inside the same
  clause are the `repeated_subtree_in_function` rule's domain.

  Only the largest enclosing cluster reports — see
  `CredenceRules.AstFragments.drop_subsumed/1`.

  A fragment has at least 16 nodes: a private function has a name and
  an interface, and smaller idioms (`{:error, _} = err -> err`, a
  single-call `Mix.raise`) recur without decomposing into one.

  A cluster reports when one of its copies spans at least `:min_lines`
  lines (default 3) or it has at least 30 nodes. A repeated one- or
  two-line expression below that size is a call written twice, not a
  body worth a helper.

  The finding is reported at the first copy. The message names the
  functions the copies are in, and `meta.locations` lists every copy
  as `path:first-last`.

  Lookup tables written as clauses (`def code(:low), do: 1; def
  code(:high), do: 2`) are dropped: two tables over the same keys share
  a shape only because the values they map to are normalised away. See
  `CredenceRules.AstClassify.lookup_table?/1`.

  One function called with different arguments is dropped: two
  `JS.transition({…classes…}, to: target)` calls with different
  classes share the call shape and nothing else, and the function they
  call is already the helper. The same call written with the same
  arguments in two functions is reported. See
  `CredenceRules.AstClassify.varied_call?/1`.

  Pure data literals are dropped for the same reason as in the
  within-function rule: three calls to `build_and_sign([serial:
  serial, issuer: dn, …], …)` share the keyword-list shape but compute
  every field differently per variant. The call site is the boundary,
  not a missing helper. See
  `CredenceRules.AstClassify.pure_data?/1`; pass
  `flag_pure_data_duplicates: true` to report them anyway.

  Logging idioms are dropped on the same grounds: a
  `Logger.error("…: \#{inspect(reason)}")` shape recurring across two
  unrelated failure branches (one that stops, one that degrades) shares
  an AST but not a policy, so there's no helper to extract. See
  `CredenceRules.AstClassify.formatting_only?/2`; pass
  `flag_logging_idioms: true` to report them anyway.
  """

  use CredenceRules.Rule

  @do_not "Do not reshape one copy (reordered statements, pipe versus nested calls, an inserted no-op): the same logic is still written in both functions."

  alias CredenceRules.{AstClassify, AstFragments, AstKeyword}

  @min_nodes 16

  # Function names listed in the message before it truncates.
  @names_limit 4

  @impl true
  def priority, do: 410

  @impl true
  def check(ast, opts) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _meta, [_alias, kw]} = node, acc when is_list(kw) ->
          case AstKeyword.get(kw, :do) do
            nil -> {node, acc}
            body -> {node, find_duplicates(body, opts) ++ acc}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.sort_by(issues, & &1.meta.line)
  end

  defp find_duplicates(module_body, opts) do
    (body_fragments(module_body) ++ function_fragments(module_body))
    |> AstFragments.cluster()
    |> Enum.filter(&multi_function?/1)
    |> reject_boilerplate(opts)
    |> AstFragments.drop_subsumed()
    |> Enum.filter(&AstFragments.reportable_size?(&1, Keyword.take(opts, [:min_lines])))
    |> Enum.map(&build_issue(&1, opts))
  end

  # Fragments inside each clause body, tagged with the clause's index.
  defp body_fragments(module_body) do
    module_body
    |> def_bodies()
    |> Enum.with_index()
    |> Enum.flat_map(fn {{label, body}, clause} ->
      body
      |> AstFragments.collect(min_nodes: @min_nodes)
      |> Enum.map(&Map.merge(&1, %{function: clause, label: label}))
    end)
  end

  # Each multi-clause function of the module as one fragment. Its line
  # range identifies the function.
  defp function_fragments({:__block__, _meta, forms}) when is_list(forms) do
    forms
    |> AstFragments.clause_groups(min_nodes: @min_nodes)
    |> Enum.map(&Map.merge(&1, %{function: {:clauses, &1.range}, label: clauses_label(&1.node)}))
  end

  defp function_fragments(_single_form), do: []

  # A clause group's node is a block of its clauses; the first names it.
  defp clauses_label({:__block__, _, [{kind, _, [head | _]} | _]}) when kind in [:def, :defp],
    do: head_label(head)

  defp clauses_label(_node), do: nil

  # `name/arity` of a def head, or nil.
  defp head_label({:when, _, [inner | _]}), do: head_label(inner)
  defp head_label({name, _, args}) when is_atom(name) and is_list(args), do: "#{name}/#{length(args)}"
  defp head_label({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: "#{name}/0"
  defp head_label(_head), do: nil

  # Drop clusters that hash alike without being extractable logic:
  # pure data literals (most often a keyword list of arguments to the
  # same builder call — the call site is the boundary, not a missing
  # helper), logging idioms (`Logger.error("…: \#{inspect(reason)}")`
  # repeated across unrelated failure branches) and one function called
  # with different arguments. The first two are on by default and
  # re-enabled per opt — see `CredenceRules.AstClassify`.
  defp reject_boilerplate(clusters, opts) do
    Enum.reject(clusters, fn %{occurrences: [%{node: node} | _] = occurrences} ->
      AstClassify.boilerplate_duplicate?(node, opts) or
        AstClassify.varied_call?(Enum.map(occurrences, & &1.node))
    end)
  end

  defp def_bodies(module_body) do
    {_ast, list} =
      Macro.prewalk(module_body, [], fn
        {kind, _meta, [head, kw]} = node, acc when kind in [:def, :defp] and is_list(kw) ->
          case AstKeyword.get(kw, :do) do
            nil -> {node, acc}
            body -> {node, [{head_label(head), body} | acc]}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(list)
  end

  # Occurrences confined to one clause are the
  # `repeated_subtree_in_function` rule's concern.
  defp multi_function?(%{occurrences: occurrences}) do
    match?([_, _ | _], Enum.uniq_by(occurrences, & &1.function))
  end

  defp build_issue(%{occurrences: occurrences, size: size}, opts) do
    count = length(occurrences)
    fn_count = occurrences |> Enum.uniq_by(& &1.function) |> length()

    %Issue{
      rule: :repeated_subtree_in_module,
      message:
        "Duplicated subtree (#{size} nodes, #{count} occurrences across #{fn_count} " <>
          "functions#{names_clause(occurrences)}). Extract a private helper — " <>
          "the duplication is structural " <>
          "(variable names and literal values ignored), so the helper takes the " <>
          "varying pieces as args.",
      meta: %{
        line: first_line(occurrences),
        occurrences: count,
        size: size,
        functions: fn_count,
        locations: locations(occurrences, opts)
      }
    }
  end

  # The functions the copies are in, in source order.
  defp names_clause(occurrences) do
    names =
      occurrences
      |> Enum.sort_by(& &1.range)
      |> Enum.map(& &1.label)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    case Enum.split(names, @names_limit) do
      {[], _} -> ""
      {shown, []} -> ": " <> Enum.map_join(shown, ", ", &"`#{&1}`")
      {shown, rest} -> ": " <> Enum.map_join(shown, ", ", &"`#{&1}`") <> " (+#{length(rest)} more)"
    end
  end

  # Every occurrence as `path:first-last`.
  defp locations(occurrences, opts) do
    path = opts |> Keyword.get(:source_path) |> relative_path()

    for %{range: {lo, hi}} <- Enum.sort_by(occurrences, & &1.range), do: "#{path}:#{lo}-#{hi}"
  end

  defp relative_path(nil), do: "nofile"
  defp relative_path(path), do: Path.relative_to_cwd(path)

  defp first_line(occurrences) do
    occurrences
    |> Enum.flat_map(fn
      %{range: {lo, _hi}} -> [lo]
      %{range: nil} -> []
    end)
    |> Enum.min(fn -> nil end)
  end
end
