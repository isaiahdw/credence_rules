defmodule CredenceRules.Pattern.RepeatedCaseArmBody do
  @moduledoc """
  DRY rule: within a single `case`, two (or more) clauses whose bodies
  are structurally identical signal that the clauses can be merged.

  ## Bad

      case status do
        :pending -> {:ok, %{}}
        :running -> {:ok, %{}}
        :complete -> finalise(state)
        _ -> {:error, :unknown}
      end

  ## Good — merge identical bodies

      case status do
        s when s in [:pending, :running] -> {:ok, %{}}
        :complete -> finalise(state)
        _ -> {:error, :unknown}
      end

  ## Detection

  Within one `case` expression, group `do` arms by their **exact**
  body (source position stripped, but structure, literals, AND
  variables preserved) and by the shape of their pattern. Flag any
  cluster with 2+ arms.

  Two patterns have the same shape when they differ only in literals
  (`{:error, :user, changeset, _}` and
  `{:error, :organization, changeset, _}`), which is what lets them
  merge into one clause with a guard.

  ## Not flagged

  - Arms whose patterns differ in structure (`{:ok, []}` and
    `{:exit, _reason}`, or two patterns over different record or AST
    shapes): no single pattern or guard covers both.
  - The catch-all arm, `_` or `_name`: it falls through by convention
    and often shares a body with a specific arm that has to come
    first.

  Only the `do:` arms are scanned. `rescue` / `catch` / `after`
  clauses in `try` blocks are out of scope for this rule (their
  patterns have different semantics).

  Bodies must be at least 2 AST nodes — single-token bodies like
  `:ok`, `:error`, or a bare variable are NOT flagged. Merging
  single-token arms doesn't reduce duplication enough to be worth
  the loss of explicit pattern enumeration.

  ## Exact-body comparison

  Two arms cluster only when their bodies are **identical** — same
  structure, same literal values, AND same variables — because that's
  the only case where they can collapse into one guarded clause.

  Two kinds of false positive this rules out:

  - **Lookup tables** — `:a -> 1; :b -> 2; :c -> 3`. Same shape,
    different literal returns; not duplicates, a dispatch table.
  - **Different accumulator slots** — `:a -> store(acc, key_a); :b ->
    store(acc, key_b)`. Same shape, but each writes a different
    variable. You can't merge them into `pat when pat in [...] ->
    store(acc, ???)`, so they aren't duplicates. `bar(x)` and
    `bar(y)` likewise don't cluster.

  Only arms that are byte-for-byte the same body (e.g. two arms that
  both return `{:ok, Map.put(state, :ts, now)}`) — which genuinely
  merge — are flagged.
  """

  @body_min_nodes 2

  use CredenceRules.Rule

  @do_not "Do not reorder statements in one arm so the bodies differ: the arms still do the same thing."

  @supersedes [:repeated_subtree_in_function, :repeated_subtree_in_module]

  alias CredenceRules.{AstKeyword, AstNormalize}

  @impl true
  def priority, do: 400

  @impl true
  def check(ast, _opts) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {:case, meta, [_subject, kw]} = node, acc when is_list(kw) ->
          case AstKeyword.get(kw, :do) do
            arms when is_list(arms) ->
              {node, find_clusters(arms, meta) ++ acc}

            _ ->
              {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    issues
    |> Enum.uniq_by(&{&1.meta.line, Map.get(&1.meta, :cluster)})
    |> Enum.sort_by(& &1.meta.line)
  end

  # Group arms by canonicalised body hash; emit one issue per cluster
  # with >= 2 non-wildcard arms.
  defp find_clusters(arms, case_meta) do
    arms
    |> Enum.filter(&match?({:->, _, [_pat, _body]}, &1))
    |> Enum.reject(&wildcard_clause?/1)
    |> Enum.filter(fn {:->, _, [_pat, body]} -> AstNormalize.meaningful?(body, @body_min_nodes) end)
    |> Enum.group_by(fn {:->, _, [pattern, body]} -> {body_key(body), pattern_shape(pattern)} end)
    |> Enum.filter(fn {_hash, arms} -> match?([_, _ | _], arms) end)
    |> Enum.map(fn {{hash, _shape}, dup_arms} ->
      first_line =
        dup_arms
        |> Enum.map(fn {:->, m, _} -> Keyword.get(m, :line) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.min(fn -> Keyword.get(case_meta, :line) end)

      build_issue(first_line, length(dup_arms), hash)
    end)
  end

  defp wildcard_clause?({:->, _, [[{name, _, ctx}], _body]}) when is_atom(name) and is_atom(ctx),
    do: discard?(name)

  defp wildcard_clause?(_), do: false

  defp discard?(name), do: name |> Atom.to_string() |> String.starts_with?("_")

  # The pattern with every literal replaced by a placeholder and every
  # `_name` by `_`. Map keys, call names and bound variables are kept:
  # two patterns with one shape differ in literals only.
  defp pattern_shape({:%{}, _, pairs}), do: {:%{}, Enum.map(pairs, &pair_shape/1)}

  defp pattern_shape({name, _, ctx}) when is_atom(name) and is_atom(ctx),
    do: if(discard?(name), do: :_, else: {:var, name})

  defp pattern_shape({callee, _, args}) when is_list(args),
    do: {:call, strip_meta(callee), Enum.map(args, &pattern_shape/1)}

  defp pattern_shape({left, right}), do: {pattern_shape(left), pattern_shape(right)}
  defp pattern_shape(list) when is_list(list), do: Enum.map(list, &pattern_shape/1)
  defp pattern_shape(_literal), do: :literal

  defp pair_shape({key, value}), do: {strip_meta(key), pattern_shape(value)}
  defp pair_shape(other), do: pattern_shape(other)

  defp strip_meta(ast), do: Macro.prewalk(ast, &Macro.update_meta(&1, fn _meta -> [] end))

  # Two arms cluster only when their bodies are *identical* — same
  # structure, same literals, AND same variables — so they can actually
  # collapse into one guarded clause. Strip metadata (source position)
  # but preserve everything else.
  #
  # Variables are NOT normalised: `store(acc, key_a)` and `store(acc,
  # key_b)` update different accumulator slots; you can't merge them
  # into `pat when pat in [...] -> store(acc, ???)`, so they aren't
  # duplicates. (Literals already differed under the old hash — `1` and
  # `2` never clustered — but variable positions did, which produced
  # false "duplicates".)
  defp body_key(body) do
    body
    |> strip_meta()
    |> :erlang.phash2()
  end

  defp build_issue(line, arm_count, cluster_hash) do
    %Issue{
      rule: :repeated_case_arm_body,
      message:
        "#{arm_count} `case` clauses share the same body. Merge with a guard " <>
          "(`pat1 when pat1 in [a, b] -> body`) or extract the body so the " <>
          "duplication has a name. The catch-all arm (`_` or `_name`) is " <>
          "exempt — by convention it falls through.",
      meta: %{line: line, cluster: cluster_hash}
    }
  end
end
