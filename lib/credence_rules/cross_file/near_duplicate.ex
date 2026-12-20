defmodule CredenceRules.CrossFile.NearDuplicate do
  @moduledoc """
  DRY rule: two functions in different files that are almost, but not
  exactly, the same — a copy that was then edited in a few places.

  `cross_file_duplicate_block` reports code whose canonical forms are
  identical. This rule reports the pairs that rule cannot see: the
  canonical forms differ, yet most of their nodes line up.

  ## Bad

      # lib/shop/orders.ex
      def export(orders, opts) do
        rows = Enum.map(orders, &Shop.Row.from_order/1)
        header = Shop.Csv.header(:orders, opts)
        path = Shop.Storage.tmp_path("orders")
        File.write!(path, Shop.Csv.encode([header | rows]))
        Shop.Audit.record(:export, path)
        {:ok, path}
      end

      # lib/shop/invoices.ex
      def export(invoices, opts) do
        rows = Enum.map(invoices, &Shop.Row.from_invoice/1)
        header = Shop.Csv.header(:invoices, opts)
        path = Shop.Storage.tmp_path("invoices")
        File.write!(path, Shop.Csv.encode([header | rows]))
        Shop.Audit.record(:export, path)
        {:ok, path}
      end

  ## Good

      # lib/shop/export.ex
      def export(records, kind, to_row, opts) do
        rows = Enum.map(records, to_row)
        header = Shop.Csv.header(kind, opts)
        path = Shop.Storage.tmp_path(Atom.to_string(kind))
        File.write!(path, Shop.Csv.encode([header | rows]))
        Shop.Audit.record(:export, path)
        {:ok, path}
      end

  ## Detection

  The unit of comparison is a function: every clause of one name and
  arity defined directly in a `defmodule` body (see
  `CredenceRules.AstFragments.functions/1`). Functions smaller than
  `:min_nodes` AST nodes are not compared, nor are lookup tables
  written as clauses (`CredenceRules.AstClassify.lookup_table?/1`),
  whose content is the literal values the canonical form drops.

  1. **Prefilter.** Each function is summarised as the set of its
     node shapes (a node's form together with the forms of its
     children). A MinHash signature of that set is split into bands,
     and two functions become a candidate pair when a band matches, so
     the rule never compares every function against every other.
     Candidates whose shape sets have a low Jaccard index, or whose
     sizes are far apart, are discarded.
  2. **Confirmation.** The two canonical trees (see
     `CredenceRules.AstNormalize`, with every variable collapsed to one
     placeholder) are aligned top-down; child lists of different length
     are aligned as sequences, so an inserted statement does not
     misalign the statements after it. Similarity is
     `2 * matched_nodes / (nodes_a + nodes_b)`. The pair is kept when
     it reaches `:min_similarity`.

  Pairs are grouped: functions connected by near-duplicate pairs form
  one finding, attached to the lexicographically-smallest path. The
  message names every function in the group.

  ## What is left to the exact rules

  - A pair whose canonical forms are identical.
  - A pair where one identical block (a subtree, a whole multi-clause
    function, or a run of adjacent statements) makes up three quarters
    or more of the smaller function. That block is
    `cross_file_duplicate_block`'s finding.

  ## Options

  - `:min_similarity` — share of matching nodes required, `0.0`–`1.0`.
    Defaults to `0.9`.
  - `:min_nodes` — smallest function compared. Defaults to `100`,
    roughly fifteen lines.
  - `:max_nodes` — largest function compared; bounds the cost of one
    confirmation. Defaults to `3000`.
  - `:same_file` — also compare functions defined in the same file.
    Defaults to `false`.
  - `:exclude_paths` — see `CredenceRules.PathExclusion`.

  ## Why advisory

  Similar is weaker evidence than identical. Two adapters for
  different backends, or two handlers expected to diverge, are near
  duplicates on purpose. Treat a finding as a prompt to compare the two
  functions side by side.
  """

  @behaviour CredenceRules.CrossFile.Rule

  alias CredenceRules.{AstClassify, AstFragments, AstNormalize}
  alias Credence.Issue

  @default_min_similarity 0.9
  @default_min_nodes 100
  @default_max_nodes 3000

  # MinHash: `@bands * @rows` hash functions `rem(a * x + b, @prime)`.
  # With 16 bands of 3 rows a pair with Jaccard 0.6 collides in some
  # band with probability 0.98; one with Jaccard 0.2 with 0.12.
  @bands 16
  @rows 3
  @prime 2_147_483_647
  @coefficients for index <- 1..(@bands * @rows),
                    do:
                      {:erlang.phash2({:scale, index}, @prime - 1) + 1,
                       :erlang.phash2({:shift, index}, @prime)}

  # Candidate pairs below this Jaccard index of shape sets, or this
  # ratio of sizes, skip the tree confirmation.
  @min_jaccard 0.5
  @min_size_ratio 0.7

  # A band bucket pairs each member with at most this many following
  # members, and at most `@max_confirmations` pairs (highest Jaccard
  # first) reach the tree confirmation. Both cap the work a corpus of
  # look-alike functions can cause.
  @bucket_reach 48
  @max_confirmations 4000

  # Child lists differing in length are aligned by dynamic programming
  # when the table has at most this many cells, positionally otherwise.
  @max_alignment_cells 400

  # Size of the smallest block `cross_file_duplicate_block` reports,
  # and the share of the smaller function such a shared block must
  # reach for the pair to be left to that rule.
  @exact_block_nodes 20
  @dominant_share 0.75

  # Functions named in the message; a larger group ends in a count.
  # `meta.functions` always lists every member.
  @max_named 5

  @doc false
  def do_not,
    do:
      "Do not split one copy into smaller helpers or pad it with extra statements until the similarity drops: the two files still carry the same logic."

  @impl true
  def check(files, opts) do
    min_similarity = Keyword.get(opts, :min_similarity, @default_min_similarity)
    same_file? = Keyword.get(opts, :same_file, false)

    units =
      files
      |> CredenceRules.PathExclusion.filter_files(opts)
      |> function_units(opts)

    by_index = Map.new(units, &{&1.index, &1})

    units
    |> candidate_pairs(by_index, same_file?)
    |> Enum.flat_map(&confirm(&1, by_index, min_similarity))
    |> reject_exact_dominated(by_index)
    |> components()
    |> Enum.map(&build_issue(&1, by_index))
    |> Enum.sort_by(&{&1.meta.path, &1.meta.cluster_id})
  end

  @doc """
  Structural similarity of two ASTs, `0.0`–`1.0`: twice the number of
  nodes that line up, over the node count of both canonical trees.
  """
  @spec similarity(Macro.t(), Macro.t()) :: float()
  def similarity(ast_a, ast_b), do: canonical_similarity(canonical(ast_a), canonical(ast_b))

  defp canonical(ast), do: AstNormalize.canonicalize(ast, variables: :collapsed)

  defp canonical_similarity(same, same), do: 1.0

  defp canonical_similarity(canon_a, canon_b) do
    2 * matching(canon_a, canon_b) / (mass(canon_a) + mass(canon_b))
  end

  # ── Units ──────────────────────────────────────────────────────────

  defp function_units(files, opts) do
    min_nodes = Keyword.get(opts, :min_nodes, @default_min_nodes)
    max_nodes = Keyword.get(opts, :max_nodes, @default_max_nodes)

    files
    |> Enum.flat_map(fn {path, ast} ->
      for %{size: size, node: node} = function <- AstFragments.functions(ast),
          size >= min_nodes and size <= max_nodes,
          not AstClassify.lookup_table?(node),
          do: Map.put(function, :path, path)
    end)
    |> Enum.sort_by(&{&1.path, &1.range, &1.name, &1.arity})
    |> Enum.with_index()
    |> Enum.map(fn {function, index} ->
      canon = canonical(function.node)
      shapes = shapes(canon)

      Map.merge(function, %{
        index: index,
        canon: canon,
        exact_hash: AstNormalize.hash(function.node),
        shapes: shapes,
        signature: signature(shapes)
      })
    end)
  end

  # ── Prefilter ──────────────────────────────────────────────────────

  # The shape of a node is its label with the labels of its children.
  # Repeated shapes are numbered, so the set keeps how often each
  # shape occurs.
  defp shapes(canon) do
    canon
    |> collect_shapes([])
    |> Enum.frequencies()
    |> Enum.flat_map(fn {shape, count} ->
      for nth <- 1..count, do: :erlang.phash2({shape, nth})
    end)
    |> MapSet.new()
  end

  defp collect_shapes({form, _meta, args}, acc) when is_list(args) do
    acc = Enum.reduce(args, acc, &collect_shapes/2)
    [:erlang.phash2({label(form), Enum.map(args, &label/1)}) | acc]
  end

  defp collect_shapes({left, right}, acc) do
    acc = collect_shapes(right, collect_shapes(left, acc))
    [:erlang.phash2({:pair, label(left), label(right)}) | acc]
  end

  defp collect_shapes(list, acc) when is_list(list) do
    acc = Enum.reduce(list, acc, &collect_shapes/2)
    [:erlang.phash2({:list, Enum.map(list, &label/1)}) | acc]
  end

  defp collect_shapes(_leaf, acc), do: acc

  defp label({{:., _, [_module, function]}, _meta, _args}) when is_atom(function),
    do: {:remote, function}

  defp label({form, _meta, _args}) when is_atom(form), do: form
  defp label({_form, _meta, _args}), do: :call
  defp label({_left, _right}), do: :pair
  defp label(list) when is_list(list), do: :list
  defp label(leaf), do: leaf

  defp signature(shapes) do
    values = MapSet.to_list(shapes)

    Enum.map(@coefficients, fn {scale, shift} ->
      Enum.reduce(values, @prime, fn value, lowest ->
        min(lowest, rem(scale * value + shift, @prime))
      end)
    end)
  end

  # `{jaccard, i, j}` for the pairs worth a tree confirmation, best
  # candidates first.
  defp candidate_pairs(units, by_index, same_file?) do
    units
    |> band_buckets()
    |> Enum.flat_map(&bucket_pairs/1)
    |> Enum.uniq()
    |> Enum.flat_map(fn {i, j} ->
      a = Map.fetch!(by_index, i)
      b = Map.fetch!(by_index, j)

      if comparable?(a, b, same_file?) do
        jaccard = jaccard(a.shapes, b.shapes)
        if jaccard >= @min_jaccard, do: [{jaccard, i, j}], else: []
      else
        []
      end
    end)
    |> Enum.sort_by(fn {jaccard, i, j} -> {-jaccard, i, j} end)
    |> Enum.take(@max_confirmations)
  end

  # Index lists of the units sharing one band of their signatures.
  defp band_buckets(units) do
    units
    |> Enum.flat_map(fn %{index: index, signature: signature} ->
      signature
      |> Enum.chunk_every(@rows)
      |> Enum.with_index()
      |> Enum.map(fn {rows, band} -> {{band, rows}, index} end)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.values()
  end

  defp bucket_pairs([_single]), do: []

  defp bucket_pairs(indices) do
    indices
    |> Enum.sort()
    |> Enum.chunk_every(@bucket_reach + 1, 1)
    |> Enum.flat_map(fn [first | following] -> Enum.map(following, &{first, &1}) end)
  end

  defp comparable?(a, b, same_file?) do
    (same_file? or a.path != b.path) and
      a.exact_hash != b.exact_hash and
      min(a.size, b.size) / max(a.size, b.size) >= @min_size_ratio
  end

  defp jaccard(set_a, set_b) do
    shared = set_a |> MapSet.intersection(set_b) |> MapSet.size()
    shared / (MapSet.size(set_a) + MapSet.size(set_b) - shared)
  end

  # ── Confirmation ───────────────────────────────────────────────────

  defp confirm({_jaccard, i, j}, by_index, min_similarity) do
    similarity = canonical_similarity(by_index[i].canon, by_index[j].canon)
    if similarity >= min_similarity, do: [{i, j, similarity}], else: []
  end

  # Node count of a canonical tree, counted the way `matching/2`
  # counts: one per 3-tuple, 2-tuple and leaf; a list counts only its
  # elements.
  defp mass({form, _meta, args}) when is_list(args) do
    1 + form_mass(form) + mass(args)
  end

  defp mass({left, right}), do: 1 + mass(left) + mass(right)
  defp mass(list) when is_list(list), do: Enum.sum_by(list, &mass/1)
  defp mass(_leaf), do: 1

  defp form_mass(form) when is_atom(form), do: 0
  defp form_mass(form), do: mass(form)

  # Number of nodes of `a` that line up with an equal node of `b`.
  defp matching(same, same), do: mass(same)

  defp matching({form_a, _, args_a}, {form_b, _, args_b})
       when is_list(args_a) and is_list(args_b) do
    matching_forms(form_a, form_b) + align(args_a, args_b)
  end

  defp matching({left_a, right_a}, {left_b, right_b}) do
    1 + matching(left_a, left_b) + matching(right_a, right_b)
  end

  defp matching(list_a, list_b) when is_list(list_a) and is_list(list_b) do
    align(list_a, list_b)
  end

  defp matching(_a, _b), do: 0

  defp matching_forms(form, form) when is_atom(form), do: 1
  defp matching_forms(form_a, form_b) when is_atom(form_a) or is_atom(form_b), do: 0
  defp matching_forms(form_a, form_b), do: 1 + matching(form_a, form_b)

  # Aligns two child lists. Equal leading elements pair off first; the
  # rest pairs positionally when the lengths agree, and as the
  # best-scoring common subsequence when they differ.
  defp align([same | rest_a], [same | rest_b]), do: mass(same) + align(rest_a, rest_b)
  defp align([], _rest), do: 0
  defp align(_rest, []), do: 0

  defp align(list_a, list_b) do
    length_a = length(list_a)
    length_b = length(list_b)

    if length_a == length_b or length_a * length_b > @max_alignment_cells do
      list_a |> Enum.zip(list_b) |> Enum.sum_by(fn {a, b} -> matching(a, b) end)
    else
      best_subsequence(list_a, list_b)
    end
  end

  # Weighted longest-common-subsequence, one table row per element of
  # `list_a`. `row[k]` is the best score using the first `k` elements
  # of `list_b`.
  defp best_subsequence(list_a, list_b) do
    first_row = List.duplicate(0, length(list_b) + 1)

    list_a
    |> Enum.reduce(first_row, &next_row(&1, list_b, &2))
    |> List.last()
  end

  defp next_row(a, list_b, [corner | above]) do
    {row, _diagonal, _left} =
      list_b
      |> Enum.zip(above)
      |> Enum.reduce({[0], corner, 0}, fn {b, up}, {row, diagonal, left} ->
        best = max(max(up, left), diagonal + matching(a, b))
        {[best | row], up, best}
      end)

    Enum.reverse(row)
  end

  # ── Exact-duplicate overlap ────────────────────────────────────────

  defp reject_exact_dominated(pairs, by_index) do
    blocks =
      pairs
      |> Enum.flat_map(fn {i, j, _similarity} -> [i, j] end)
      |> Enum.uniq()
      |> Map.new(&{&1, exact_blocks(by_index[&1].node)})

    Enum.reject(pairs, fn {i, j, _similarity} ->
      smaller = min(by_index[i].size, by_index[j].size)
      largest_shared_block(blocks[i], blocks[j]) >= @dominant_share * smaller
    end)
  end

  # Canonical hash => size for every block of the function the exact
  # rule could report.
  defp exact_blocks(node) do
    node
    |> AstFragments.collect(min_nodes: @exact_block_nodes)
    |> Map.new(&{AstNormalize.hash(&1.node), &1.size})
  end

  defp largest_shared_block(blocks_a, blocks_b) do
    Enum.reduce(blocks_a, 0, fn {hash, size}, largest ->
      if is_map_key(blocks_b, hash), do: max(largest, size), else: largest
    end)
  end

  # ── Grouping ───────────────────────────────────────────────────────

  # Connected components of the pair graph, each as
  # `{sorted_indices, lowest_pair_similarity}`.
  defp components(pairs) do
    neighbours =
      Enum.reduce(pairs, %{}, fn {i, j, _similarity}, acc ->
        acc |> link(i, j) |> link(j, i)
      end)

    {components, _seen} =
      neighbours
      |> Map.keys()
      |> Enum.sort()
      |> Enum.reduce({[], MapSet.new()}, fn index, {components, seen} ->
        if MapSet.member?(seen, index) do
          {components, seen}
        else
          members = reach([index], neighbours, MapSet.new())
          {[members | components], MapSet.union(seen, members)}
        end
      end)

    Enum.map(components, fn members ->
      lowest =
        for {i, _j, similarity} <- pairs, MapSet.member?(members, i), reduce: 1.0 do
          lowest -> min(lowest, similarity)
        end

      {Enum.sort(members), lowest}
    end)
  end

  defp link(neighbours, from, to), do: Map.update(neighbours, from, [to], &[to | &1])

  defp reach([], _neighbours, seen), do: seen

  defp reach([index | rest], neighbours, seen) do
    if MapSet.member?(seen, index) do
      reach(rest, neighbours, seen)
    else
      reach(Map.get(neighbours, index, []) ++ rest, neighbours, MapSet.put(seen, index))
    end
  end

  # ── Reporting ──────────────────────────────────────────────────────

  defp build_issue({indices, similarity}, by_index) do
    [first | others] = Enum.map(indices, &Map.fetch!(by_index, &1))
    members = [first | others]
    paths = members |> Enum.map(& &1.path) |> Enum.uniq() |> Enum.sort()

    %Issue{
      rule: :cross_file_near_duplicate,
      message:
        "#{signature_text(first)} is a near-duplicate of " <>
          "#{others_text(others)}. The functions share " <>
          "most of their structure and differ in a few places — extract the " <>
          "common part into one function that takes the differences as " <>
          "arguments, or accept the duplication if the functions are meant to " <>
          "evolve independently.",
      meta: %{
        line: first_line(first),
        path: first.path,
        files: paths,
        locations: Enum.map(members, &location/1),
        functions: Enum.map(members, &member_id/1),
        similarity: Float.round(similarity, 2),
        size: members |> Enum.map(& &1.size) |> Enum.max(),
        # Folded into the baseline fingerprint. Built from paths and
        # function names, so it survives edits inside the functions.
        cluster_id: cluster_id(members)
      }
    }
  end

  defp first_line(%{range: {first, _last}}), do: first
  defp first_line(_member), do: nil

  defp location(%{path: path, range: {first, last}}),
    do: "#{Path.relative_to_cwd(path)}:#{first}-#{last}"

  defp location(%{path: path}), do: Path.relative_to_cwd(path)

  defp others_text(others) do
    {named, rest} = Enum.split(others, @max_named)
    names = Enum.map_join(named, ", ", &located_text/1)
    if rest == [], do: names, else: "#{names} and #{length(rest)} more"
  end

  defp signature_text(%{name: name, arity: arity}), do: "`#{name}/#{arity}`"

  defp located_text(member) do
    "#{signature_text(member)} (#{Path.relative_to_cwd(member.path)})"
  end

  defp member_id(%{path: path, name: name, arity: arity}), do: "#{path}##{name}/#{arity}"

  defp cluster_id(members) do
    members
    |> Enum.map(&member_id/1)
    |> Enum.sort()
    |> :erlang.phash2()
    |> Integer.to_string(16)
    |> String.pad_leading(8, "0")
  end
end
