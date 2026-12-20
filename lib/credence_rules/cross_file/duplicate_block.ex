defmodule CredenceRules.CrossFile.DuplicateBlock do
  @moduledoc """
  DRY rule: the same normalised code appearing in two or more scanned
  files. The cross-file equivalent of
  `CredenceRules.Pattern.RepeatedSubtreeInModule` — same canonical
  form (see `CredenceRules.AstNormalize`), but the cluster spans the
  whole project.

  ## Detection

  Each file is broken into fragments by
  `CredenceRules.AstFragments.collect/2`:

  - every AST subtree,
  - every multi-clause function, all clauses as one unit — so a
    function made of short clauses is compared whole,
  - every run of adjacent sibling forms up to `:max_window` long
    (default 4) — so a copied sequence of short statements or
    definitions is compared as a sequence.

  Fragments of at least `:min_nodes` AST nodes (default 20 — above the
  in-module rule's 16, because cross-file extraction has a higher
  activation energy than module-local) are grouped by canonical hash.
  A cluster is flagged when it has occurrences in two or more distinct
  files; within-file duplicates are the domain of
  `repeated_subtree_in_function` / `repeated_subtree_in_module`.

  Each cluster emits **one** finding, attached to the
  lexicographically-smallest file path, so the report is stable across
  runs. The message names every file the cluster appears in.

  ## Subsumption

  Only the largest enclosing cluster reports. A cluster is dropped when
  every one of its occurrences lies inside an occurrence of a larger
  kept cluster, so a duplicated function does not also report its
  body, and a duplicated run of statements does not also report each
  statement. A duplicated run longer than `:max_window` reports once,
  as its largest window. See
  `CredenceRules.AstFragments.drop_subsumed/1`.

  ## A call written twice is not a block

  A cluster reports when one of its copies spans at least `:min_lines`
  lines (default 3) or it has at least 30 nodes. Below that the shared
  code is a single call statement, or a one-line wrapper and its
  `@spec`: there is no body to move into a shared function. See
  `CredenceRules.AstFragments.reportable_size?/2`.

  ## Test-only clusters need a larger block

  Tests repeat their arrange and assert lines on purpose: a test reads
  top to bottom without chasing helpers. A cluster whose every
  occurrence is in a `*_test.exs` file is flagged only at
  `:min_test_nodes` AST nodes or more (default 60), which leaves out
  a repeated assertion, a request pipeline, or a couple of fixture
  lines and keeps a copied block of setup. A cluster with any
  occurrence outside a `*_test.exs` file — `lib/`, or support code
  such as case templates under `test/support/` — uses `:min_nodes`.

  ## Language idioms aren't duplication

  A cluster whose subtree touches only stdlib (`Enum`, `Map`,
  `Logger`, `Application`, `File`, …), control-flow, and
  literals/variables — with no call into a project module — is a
  language idiom, not a missing abstraction. `case Map.get(m, k) do nil
  -> d; v -> v end`, `Logger.warning("[M] Failed: \#{inspect(r)}")`,
  and `if Application.get_env(...) do {:ok, x} = Store.load(...); x else
  default end` recur across unrelated modules because that's just how
  Elixir is written; extracting a shared helper would impose a fake
  abstraction over modules that are intentionally independent. Such
  clusters are dropped — see
  `CredenceRules.AstClassify.references_module?/2`. Pass
  `flag_language_idioms: true` to report them, or
  `extra_stdlib_modules: [...]` to widen what counts as stdlib.

  ## Facade / behaviour mirrors aren't duplication

  A behaviour module's `@callback foo(...) :: ret` and a facade's
  matching `@spec foo(...) :: ret` share the inner type signature (the
  `:callback` / `:spec` atoms differ, so the `@` nodes don't cluster,
  but the `name(args) :: ret` signature does). These mirror by design —
  `lib/my_app/thread.ex` <-> `lib/my_app/thread/adapter.ex` is the
  canonical pair. Collapsing the interface into a macro or generic
  dispatch helper would reduce locality and make it harder to read, so
  clusters whose subtree is a type declaration (`@spec` / `@callback` /
  `@type` / …) or a function-spec signature (`name(args) :: ret`) are
  dropped. Pass `flag_interface_mirrors: true` to report them.

  The facade's one-line `def foo(args), do: adapter().foo(args)` bodies
  sit below this rule's node threshold and have no twin in the
  behaviour file, so they don't surface here; their within-facade
  repetition is `repeated_subtree_in_module`'s concern.

  ## Why advisory

  Some cross-file duplication is principled — protocol implementations
  for distinct types, parallel database adapters, near-mirror test
  fixtures. Treat findings as "is this duplication intentional, or is
  there a shared abstraction waiting to be named?" — not a hard cap.
  """

  @behaviour CredenceRules.CrossFile.Rule

  alias CredenceRules.{AstClassify, AstFragments}
  alias Credence.Issue

  @default_min_nodes 20
  @default_min_test_nodes 60

  @doc false
  def do_not,
    do:
      "Do not reshape one copy (reordered statements, pipe versus nested calls, an inserted no-op) so the canonical forms differ: the logic is still duplicated across files."

  @impl true
  def check(files, opts) do
    skip_idioms? = not Keyword.get(opts, :flag_language_idioms, false)
    skip_mirrors? = not Keyword.get(opts, :flag_interface_mirrors, false)

    fragment_opts =
      opts
      |> Keyword.take([:max_window])
      |> Keyword.put(:min_nodes, Keyword.get(opts, :min_nodes, @default_min_nodes))

    files
    |> CredenceRules.PathExclusion.filter_files(opts)
    |> collect_fragments(fragment_opts)
    |> AstFragments.cluster()
    |> Enum.filter(&multi_file?/1)
    |> Enum.reject(&small_test_cluster?(&1, Keyword.get(opts, :min_test_nodes, @default_min_test_nodes)))
    |> reject_language_idioms(skip_idioms?, opts)
    |> AstFragments.drop_subsumed()
    |> Enum.filter(&AstFragments.reportable_size?(&1, Keyword.take(opts, [:min_lines])))
    |> reject_interface_mirrors(skip_mirrors?)
    |> Enum.map(&build_issue/1)
    |> Enum.sort_by(&{&1.meta.path, &1.meta.cluster_id})
  end

  # A cross-file duplicate that touches only stdlib (`Enum`, `Map`,
  # `Logger`, `Application`, …), control-flow, and literals is a
  # language idiom — two unrelated modules both reaching for the same
  # `case Map.get(m, k) do nil -> d; v -> v end`, not a shared concept
  # waiting to be named. Cross-file extraction has to justify crossing
  # a module boundary; a subtree with no project-module call doesn't,
  # so it's dropped. See
  # `CredenceRules.AstClassify.references_module?/2`.
  defp reject_language_idioms(clusters, false, _opts), do: clusters

  defp reject_language_idioms(clusters, true, opts) do
    Enum.filter(clusters, fn %{occurrences: [%{node: node} | _]} ->
      AstClassify.references_module?(node, opts)
    end)
  end

  # Facade / behaviour mirror pairs duplicate by design and shouldn't
  # be DRY'd. A behaviour's `@callback foo(...) :: ret` and the
  # facade's matching `@spec foo(...) :: ret` share the inner type
  # signature — the `:callback` / `:spec` atoms differ, so the `@`
  # nodes don't cluster, but the `name(args) :: ret` signature does.
  # Collapsing the interface into a macro or a generic dispatch helper
  # would reduce locality and make it harder to read — the duplication
  # IS the readable interface.
  #
  # See `lib/my_app/thread.ex` <-> `lib/my_app/thread/adapter.ex`.
  # (The facade's one-line `def foo(args), do: adapter().foo(args)`
  # bodies are below this rule's node threshold and have no twin in the
  # behaviour file; their within-facade repetition is
  # `repeated_subtree_in_module`'s concern, not this rule's.)
  #
  # Runs after subsumption, unlike the language-idiom filter: an
  # `@spec` parses to nested clusters (`@` wrapping `spec` wrapping
  # `::`), and only the largest enclosing one is reported. Judging that
  # cluster lets `type_declaration?/1` match the `@`-rooted node.
  defp reject_interface_mirrors(clusters, false), do: clusters

  defp reject_interface_mirrors(clusters, true) do
    Enum.reject(clusters, fn %{occurrences: [%{node: node} | _]} ->
      interface_mirror?(node)
    end)
  end

  @type_attrs [:spec, :callback, :macrocallback, :type, :typep, :opaque]

  # A run of adjacent forms mirrors an interface when every form does.
  defp interface_mirror?({:__block__, _, [_, _ | _] = forms}),
    do: Enum.all?(forms, &interface_mirror?/1)

  defp interface_mirror?(node) do
    type_declaration?(node) or type_signature?(node)
  end

  # `@spec` / `@callback` / `@type` and friends.
  defp type_declaration?({:@, _, [{attr, _, _}]}) when attr in @type_attrs, do: true
  defp type_declaration?(_), do: false

  # A function-spec signature `name(args) :: return` — the shape shared
  # by a `@spec` and its mirroring `@callback`. The LHS is a
  # call-shaped node (atom name, list args), which distinguishes it
  # from a variable annotation (`x :: t`) or a bitstring segment.
  defp type_signature?({:"::", _, [{fun, _, args}, _ret]}) when is_atom(fun) and is_list(args),
    do: true

  defp type_signature?(_), do: false

  defp collect_fragments(files, opts) do
    Enum.flat_map(files, fn {path, ast} ->
      ast
      |> AstFragments.collect(opts)
      |> Enum.map(&Map.put(&1, :path, path))
    end)
  end

  # Every copy is in a `*_test.exs` file and the block is below the
  # test-only threshold.
  defp small_test_cluster?(%{size: size} = cluster, min_test_nodes) do
    size < min_test_nodes and Enum.all?(paths(cluster), &String.ends_with?(&1, "_test.exs"))
  end

  defp multi_file?(cluster), do: match?([_, _ | _], paths(cluster))

  # The distinct files of a cluster, sorted.
  defp paths(%{occurrences: occs}), do: occs |> Enum.map(& &1.path) |> Enum.uniq() |> Enum.sort()

  defp build_issue(%{occurrences: occs, size: size, hash: hash} = cluster) do
    [attach_to | rest] = paths = paths(cluster)

    other_paths = Enum.map_join(rest, ", ", &Path.relative_to_cwd/1)

    %Issue{
      rule: :cross_file_duplicate_block,
      message:
        "Duplicated subtree (#{size} nodes, #{length(occs)} occurrences across " <>
          "#{length(paths)} files). Same shape appears at: #{other_paths}. The " <>
          "duplication is structural (variable names and literal values " <>
          "ignored) — extract a shared helper that takes the varying pieces as " <>
          "args, or accept the duplication if the modules are intentionally " <>
          "independent.",
      meta: %{
        line: first_line(occs, attach_to),
        path: attach_to,
        size: size,
        occurrences: length(occs),
        files: paths,
        locations: locations(occs),
        # Folded into the baseline fingerprint, so two clusters with
        # the same files, size and count stay distinct.
        cluster_id: cluster_id(hash)
      }
    }
  end

  # Where the block starts in the file the finding attaches to.
  defp first_line(occs, path) do
    occs
    |> Enum.filter(&(&1.path == path and &1.range != nil))
    |> Enum.map(fn %{range: {first, _last}} -> first end)
    |> Enum.min(fn -> nil end)
  end

  # Every occurrence as `path:first-last`, for locating the copies.
  defp locations(occs) do
    occs
    |> Enum.map(&location/1)
    |> Enum.sort()
  end

  defp location(%{path: path, range: {first, last}}),
    do: "#{Path.relative_to_cwd(path)}:#{first}-#{last}"

  defp location(%{path: path}), do: Path.relative_to_cwd(path)

  # The canonical hash as a short hex string — readable in baseline
  # JSON and deterministic for a given canonical form.
  defp cluster_id(hash) do
    hash
    |> Integer.to_string(16)
    |> String.pad_leading(8, "0")
    |> String.upcase()
  end
end
