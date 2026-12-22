defmodule Mix.Tasks.Credence.Check.Analyser do
  @moduledoc """
  In-process per-file analyser.

  Runs Credence's **Syntax** + **Pattern** phases plus the custom
  [`CredenceRules.Pattern.*`](`CredenceRules`) rules on
  the source AST. The **Semantic** phase is intentionally skipped —
  it's the only phase that calls `Code.compile_string/2`, which loads
  modules into the BEAM's global code table and can't be fully
  reclaimed (`:code.purge/1` + `:code.delete/1` leaves persistent
  traces in atoms / `:elixir_module` ETS entries / attribute storage).
  Skipping it means we can run hundreds of files in one BEAM with
  bounded memory — matching how Credo, Sobelow, and `mix format`
  handle the same problem.

  Trade-off: we lose Credence's compiler-warning diagnostics (unused
  vars, dead clauses, shadowing). Those are already surfaced by
  `mix compile --warnings-as-errors`; this project's value-add is the
  AST-only Pattern rules targeting LLM failure modes.

  ## Per-rule configuration

  Every rule in this project's catalog accepts options. To tune a
  rule's threshold project-wide, set `:rule_opts` in your
  Application env:

      config :credence_rules,
        rule_opts: %{
          large_defstruct: [min_clusters: 3, scan_min_fields: 15],
          genserver_handle_call_explosion: [
            max_handle_call: 12,
            max_handle_call_per_instance: 20,
            max_handle_call_read_bypass: 24
          ],
          forbidden_module_dependency: [graph_source: :beam],
          iosp_predicate_side_effects: [
            side_effect_modules: ~w(Repo Req Phoenix.PubSub MyApp.Mailer)
          ]
        }

  The analyser merges each rule's per-rule opts on top of the
  global opts (`:source`, `:allowed_modules`) before calling the
  rule's `check/2`. Built-in Credence rules receive only the global
  opts — they aren't keyed by atom in our `:rule_opts` map.

  Pure function of input — no shared state, safe to call concurrently
  from `Task.async_stream`.
  """

  alias CredenceRules.Finding
  alias CredenceRules.SuppressionHygiene
  alias Credence.Issue

  @type issue :: %{
          rule: atom(),
          line: pos_integer() | nil,
          message: String.t(),
          severity: Finding.level(),
          confidence: Finding.level(),
          fingerprint: String.t() | nil
        }

  @doc """
  Analyse one file. Returns `{path, [issue], line_count}` so the
  caller can stay agnostic about ordering when running
  concurrently. `line_count` is the number of non-empty source
  lines, used by `CredenceRules.Score` to compute the
  lines-clean ratio.

  `cli_opts` is a keyword list of options the CLI explicitly
  passed (currently `:graph_source`). Threaded through with
  **CLI last-wins** precedence — overrides per-rule `:rule_opts`,
  which override Application env, which overrides the rule's
  built-in defaults.
  """
  @spec analyse(Path.t(), keyword()) :: {Path.t(), [issue], non_neg_integer()}
  def analyse(path, cli_opts \\ []) do
    source = File.read!(path)
    opts_with_path = Keyword.put_new(cli_opts, :source_path, path)
    {path, analyse_source(source, opts_with_path), count_non_empty_lines(source)}
  end

  @doc """
  Count non-empty source lines. Skips lines that are pure
  whitespace; counts comments and code alike. Used as the
  denominator for the lines-clean score.
  """
  @spec count_non_empty_lines(String.t()) :: non_neg_integer()
  def count_non_empty_lines(source) do
    source
    |> String.split("\n")
    |> Enum.count(&(String.trim(&1) != ""))
  end

  @doc """
  Like `analyse/2` but takes the source string directly. Exposed
  for tests that want to drive the pipeline without touching disk.
  """
  @spec analyse_source(String.t(), keyword()) :: [issue]
  def analyse_source(source, cli_opts \\ []) do
    global_opts = [
      source: source,
      source_path: Keyword.get(cli_opts, :source_path),
      allowed_modules: Application.get_env(:credence_rules, :allowed_modules, [])
    ]

    case Credence.Syntax.analyze(source, global_opts) do
      [] ->
        # Built-in Credence rules — all share the same global opts.
        # `Credence.Pattern.analyze/2` doesn't expose per-rule opts,
        # and tuning upstream rules isn't this project's concern.
        builtin = Credence.Pattern.analyze(source, global_opts)

        # Our custom rules: parse once, then call each rule with its
        # own merged opts. Lets project authors tune any rule via
        # `:rule_opts` in Application env.
        custom = analyse_custom_rules(source, global_opts, cli_opts, builtin)
        maps = Enum.map(builtin ++ custom, &to_issue_map/1)

        suppress(maps, source) ++
          SuppressionHygiene.per_file(maps, source, SuppressionHygiene.catalog(global_opts))

      # No rule ran, so no directive can be judged unused.
      syntax_issues ->
        syntax_issues |> Enum.map(&to_issue_map/1) |> suppress(source)
    end
  end

  # Apply inline `# credence:<rule>` suppressions. Findings covered by a
  # directive are dropped; each reasonless directive becomes a
  # `credence_suppression_without_reason` finding (exceptions must be
  # justified). See `CredenceRules.Suppression`.
  #
  # A directive naming one of our rules also covers the upstream rule
  # that reports the defect in its place (`@upstream_equivalents`).
  defp suppress(maps, source) do
    {kept, reasonless} = CredenceRules.Suppression.filter(maps, source)
    yielding = yielding_rules()

    kept =
      Enum.reject(kept, fn finding ->
        yielding
        |> Map.get(finding.rule, [])
        |> Enum.any?(&match?({[], _}, CredenceRules.Suppression.filter([%{finding | rule: &1}], source)))
      end)

    kept ++ Enum.map(reasonless, &reasonless_suppression_issue/1)
  end

  # `%{upstream_rule => [our rules that yield to it]}`.
  defp yielding_rules do
    for rule <- CredenceRules.rules(),
        upstream <- maybe_call(rule, :upstream_equivalents) || [],
        reduce: %{} do
      acc -> Map.update(acc, upstream, [CredenceRules.rule_atom(rule)], &[CredenceRules.rule_atom(rule) | &1])
    end
  end

  defp reasonless_suppression_issue(%{line: line, rules: rules, scope: scope}) do
    rendered = CredenceRules.Suppression.render_rules(rules)
    token = if scope == :file, do: "credence-file", else: "credence"

    %{
      rule: :credence_suppression_without_reason,
      line: line,
      message:
        "`# #{token}:#{rendered}` suppresses a finding with no reason. Every " <>
          "exception must document why it's acceptable — add a justification: " <>
          "`# #{token}:#{rendered} — <reason>`.",
      severity: :high,
      confidence: :high,
      meta: %{line: line},
      fingerprint: nil
    }
  end

  defp analyse_custom_rules(source, global_opts, cli_opts, builtin) do
    upstream_hits = MapSet.new(builtin, &{&1.rule, issue_line(&1)})

    case Sourceror.parse_string(source) do
      {:ok, sourceror_ast} ->
        # Rules match the plain-AST shape; see `CredenceRules.SourcerorAst`.
        ast = CredenceRules.SourcerorAst.unwrap_literals(sourceror_ast)

        CredenceRules.rules()
        |> Enum.map(fn rule ->
          # Precedence (last-wins): global → rule_opts → cli_opts.
          # CLI flag always wins, so `mix credence.check
          # --graph-source beam` reaches every rule even if its
          # `:rule_opts` says otherwise.
          opts =
            global_opts
            |> Keyword.merge(CredenceRules.rule_opts(rule))
            |> Keyword.merge(cli_opts)

          # Universal `:exclude_paths` carve-out — every rule honours
          # it without needing to opt in. Configured via `:rule_opts`:
          #
          #     rule_opts: %{some_rule: [exclude_paths: ["lib/gen/"]]}
          if CredenceRules.PathExclusion.excluded?(opts),
            do: {rule, []},
            else: {rule, ast |> rule.check(opts) |> drop_upstream_duplicates(rule, upstream_hits)}
        end)
        |> drop_superseded()

      {:error, _reason} ->
        # Syntax phase would have caught a parse error; if Sourceror
        # disagrees we silently drop the file (same shape as
        # parse_files_for_cross_file). Built-in Credence already
        # reported anything actionable.
        []
    end
  end

  # A rule that declares `@upstream_equivalents` yields to those upstream
  # rules line by line: where one of them already reported the line, the
  # defect is reported once, under the upstream name. A finding with
  # `meta.last_line` covers every line through it, for an upstream rule
  # that reports a line inside the same expression.
  defp drop_upstream_duplicates(issues, rule, upstream_hits) do
    case maybe_call(rule, :upstream_equivalents) || [] do
      [] ->
        issues

      equivalents ->
        Enum.reject(issues, fn issue ->
          Enum.any?(issue_lines(issue), fn line ->
            Enum.any?(equivalents, &MapSet.member?(upstream_hits, {&1, line}))
          end)
        end)
    end
  end

  # A rule that declares `@supersedes` replaces the named rules line by
  # line: where it reports a line, their findings on that line go.
  defp drop_superseded(results) do
    superseded =
      for {rule, issues} <- results,
          general <- maybe_call(rule, :supersedes) || [],
          issue <- issues,
          into: MapSet.new(),
          do: {general, issue_line(issue)}

    results
    |> Enum.flat_map(fn {_rule, issues} -> issues end)
    |> Enum.reject(&MapSet.member?(superseded, {&1.rule, issue_line(&1)}))
  end

  defp issue_line(%Issue{meta: meta}), do: Map.get(meta || %{}, :line)

  defp issue_lines(%Issue{meta: meta} = issue) do
    case {issue_line(issue), Map.get(meta || %{}, :last_line)} do
      {first, last} when is_integer(first) and is_integer(last) and last >= first -> first..last
      {first, _last} -> [first]
    end
  end

  defp to_issue_map(%Issue{rule: rule, message: message, meta: meta}) do
    # Collapse multi-line messages so single-line output formats
    # (github workflow commands, terminal-friendly text lists) don't
    # need to re-escape.
    normalized = message |> String.replace(~r/\s+/, " ") |> String.trim()
    meta = meta || %{}

    %{
      rule: rule,
      line: Map.get(meta, :line),
      message: normalized,
      severity: Finding.severity(rule),
      confidence: Finding.confidence(rule),
      # Preserve :meta so the fingerprint can include distinguishing
      # structured fields (cycle members, target module, cluster id)
      # that may be more stable than the prose message.
      meta: meta,
      # `:path` isn't set yet (the caller adds it after the per-file
      # phase). Fingerprint is computed later in the Mix task once
      # the path is known.
      fingerprint: nil
    }
  end

  defp maybe_call(module, fun) do
    if function_exported?(module, fun, 0), do: apply(module, fun, []), else: nil
  end
end
