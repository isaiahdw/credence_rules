# credence_rules

[![CI](https://github.com/isaiahdw/credence_rules/actions/workflows/ci.yml/badge.svg)](https://github.com/isaiahdw/credence_rules/actions/workflows/ci.yml)

Reusable [Credence](https://github.com/Cinderella-Man/credence) `Pattern.Rule`
modules that target LLM failure modes not yet covered by the upstream
catalog, plus a `mix credence.check` task with a boundary / advisory
taxonomy.

CI runs the catalog against this project's own `lib/` under
`--strict` — the project eats its own dog food, and the boundary-
finding count is held at zero. Advisory findings still appear in
the report; PRs that add boundary findings fail the gate.

## Installation

Add `:credence_rules` (and `:credence` itself) to your deps:

```elixir
defp deps do
  [
    {:credence,
     github: "Cinderella-Man/credence",
     ref: "f23400e3250a368773fb8b896335d06fa7bc5a0f",
     only: [:dev, :test], runtime: false},
    {:credence_rules,
     git: "https://github.com/isaiahdw/credence_rules.git",
     only: [:dev, :test], runtime: false}
  ]
end
```

Then run:

```sh
mix deps.get
mix credence.check                 # report-only, scans lib/ + test/
mix credence.check --strict        # exits 1 on boundary findings only
mix credence.check --paths lib     # restrict to a subset of roots
mix credence.check --format github # GitHub Actions PR annotations
mix credence.check --format ai     # compact JSON envelope for LLM agents
mix credence.check --changed       # only findings on code changed vs the base branch
```

## Output formats

`--format` picks the serialisation. Findings are the same in every
format; only the presentation differs.

| Format | Use case |
|---|---|
| `text` (default) | Local terminal use. Per-file finding lists + score summary. |
| `github` | `::error file=…,line=…::message` workflow commands. Inline PR annotations. Pair with `--strict` to gate CI. |
| `ai` | Single-line JSON envelope grouped by file. Each finding carries `severity`, `confidence`, `fingerprint`, plus agent-targeted `hint` / `carve_outs` / `docs_url` fields for LLM consumption. Pipe to a coding agent. |
| `sarif` | SARIF 2.1.0 for GitHub code scanning: one result per finding with its level, fingerprint and rule help; a duplication finding lists its other copies as related locations, and with a baseline each result is marked `new` or `unchanged`. |

### Fields exposed to LLM agents (the `ai` format)

Each finding includes structured fields beyond the prose `detail`
message — the agent doesn't have to re-parse English to act:

- `hint` — concrete fix recommendation with before/after code, or
  `null` for rules that haven't defined one yet.
- `carve_outs` — list of conditions where the rule would be wrong.
  Agents should self-check each before applying the fix.
- `locations` — for the duplication rules, every copy as
  `path:first-last`; `null` for other rules.
- `do_not` — the rewrite that would only hide the finding (for
  `non_assertive_map_access`: switching to `Map.get/2`), or `null`.
- `docs_url` — URL pointing at the rule module's source. Agents
  can `WebFetch` (or curl, or paste in a browser) for the full
  moduledoc when extra context helps. Defaults to
  `https://github.com/isaiahdw/credence_rules/blob/main/…`;
  override with `:docs_url_base` Application env.
- `docs_fetch_command` — pre-baked shell command that returns the
  rule's source as raw text. Default uses `gh api` with the raw
  Accept header. For agents in shell-only environments (no
  `WebFetch`): copy / paste, get the file content back. Override
  the command template via `:docs_fetch_command_template` (e.g.
  to use curl instead).

Rules opt into hints / carve-outs via `@hint` and `@carve_outs`
module attributes (see `CredenceRules.Rule`). A rule that defines
neither reports `null` / `[]`.

Every format ends with a Quality Score and per-category breakdown:

```
═══ Summary ═══
  Files: 42    Lines: 5380    Quality Score: 99.3%
  Findings: 3 (1 boundary, 2 advisory) — 7 weighted
  Per 1,000 lines: 0.6 findings, 1.3 weighted

  Concurrency:   100.0%
  Safety:         99.5%
  Test Quality:  100.0%
  Architecture:  100.0%
  DRY:           100.0%
  Documentation:  99.8%
  Naming:        100.0%
  Idioms:        100.0%
```

The **Quality Score** is a **severity-weighted penalty** —
each finding subtracts points by severity:

```
quality_score = max(0, 100 × (1 − weighted_findings / SCALE))

severity_weight(:high)   = 5
severity_weight(:medium) = 2
severity_weight(:low)    = 1
```

With the default `SCALE = 1000`, one severity:low finding costs
**0.1 points**, one medium costs **0.2**, one high costs **0.5**.

Each fix moves the score by exactly that amount — and the score
is **immune to codebase growth**. Adding clean code doesn't
inflate the score, and adding code with findings tanks it by
the right amount regardless of how much code came along.

Each per-category score uses the same formula filtered to that
category's findings.

> **Heuristic rules cap at `:low` severity.** Rules whose
> detection is name-based, clustering, or threshold-based (see
> `CredenceRules.Finding`'s heuristic table) cap at `:low`
> regardless of category. A `rescue_catch_all` finding really IS
> a bug; a `repeated_subtree_in_module` is "you might want to
> extract a helper" — they shouldn't contribute equally to the
> score, and the cap encodes that.

### Tuning SCALE

The default is calibrated to give a useful gradient on a
typical project (mid-80s for a healthy codebase, mid-60s for a
project with significant churn). If you want a sharper signal
that bottoms out faster, lower SCALE:

```elixir
config :credence_rules,
  # SCALE=200 — each weight unit costs 0.5 points instead of 0.1
  score_scale: 200
```

Reference values for a project with ~170 weighted findings:

| SCALE | Quality Score | per low-sev fix | per high-sev fix |
|---|---|---|---|
| 200 | 15% | +0.5 | +2.5 |
| 500 | 66% | +0.2 | +1.0 |
| 1000 (default) | 83% | +0.1 | +0.5 |
| 2000 | 91.5% | +0.05 | +0.25 |

You can also override severity weights:

```elixir
config :credence_rules,
  severity_weights: %{high: 10, medium: 3, low: 1}
```

Missing keys fall back to defaults.

### What's NOT in the formula

- **Confidence** — drives `--strict`'s exit gate via
  `Finding.strict_fail?/3`, not the score.
- **Codebase size** — by design. Adding clean code shouldn't
  inflate the score; adding code with findings shouldn't be
  masked by the volume.

### Comparing projects

The score reaches 0 once a project has `SCALE` weighted findings
(1,000 by default), so it does not compare projects of different size. Every
format also reports findings and weighted findings per 1,000 non-empty
lines (`findings_per_kloc` and `weighted_per_kloc` in the `ai` format
and `--summary-json`, `properties` of the run in SARIF). Use those to
compare projects or to follow one project as it grows.

## Baseline gating

`mix credence.check` can compare findings against a snapshot so
strict mode fails only on **new** issues — drift prevention without
forcing a green-field rewrite.

```sh
# Snapshot current findings once
mix credence.check --update-baseline

# In CI: fail only on new boundary findings vs the snapshot
mix credence.check --baseline --strict
```

Default baseline path is `credence-baseline.json` (commit it). Pass
`--baseline PATH` / `--update-baseline PATH` for a custom location.
Baselined findings show in the per-file output with a `(baselined)`
tag; the `github` formatter demotes them to `::notice` so they
appear on the PR diff as context without contributing to the
failing-check verdict. Tighten over time by deleting baseline
entries as the code improves.

### Fingerprint-based matching (v2 format)

Baselines key on a **stable fingerprint** — SHA-256 (truncated to
64 bits, 16 hex chars) of `{rule, path, normalized_message,
extracted_meta}` — not the `{path, rule, line}` triple the older
v1 format used. Three properties:

- **Line-independent.** Small line moves don't churn the baseline.
- **Meta-aware.** Cross-file findings fold in distinguishing
  fields from `:meta` (cycle members, source/target module,
  cluster id) so two findings on the same `line: nil` slot for
  the same rule on the same file don't collide.
- **Cryptographic.** SHA-256 over the full payload, so two long
  cross-file messages that differ only near the end get different
  fingerprints.

`--update-baseline` always writes v2. v1 files (from earlier
versions of this library) still load — the matcher tries both
keys per entry, so existing baselines keep working until you
regenerate.

## Changed-code mode (`--changed`)

`--changed` reports only the findings on code that differs from a git
base — the view a pull request review needs.

```sh
# Findings on lines changed vs the remote default branch
mix credence.check --changed

# Compare against a specific branch, tag or commit
mix credence.check --changed --base origin/release-1.4

# Gate a PR on its own changes, including the suppressions it adds
mix credence.check --changed --strict --strict-suppressions --format github
```

The comparison runs from the merge base of the base ref and `HEAD` to
the working tree, so it covers the branch's commits plus staged,
unstaged and untracked work.

| Flag | Meaning |
|---|---|
| `--changed` | Turn the mode on. |
| `--base REF` | Base to compare against. Default: the remote default branch — `origin/HEAD`, then `origin/main`, then `origin/master`. The task raises when none of them exists. |
| `--strict-suppressions` | Raise added-suppression findings to severity `high`, which puts them in the default `--strict` gate. |

### Which findings are reported

| Finding | Reported when |
|---|---|
| Per-file, with a line | the line is added or modified |
| Per-file, without a line | its file has any change |
| Cross-file (module graph, duplicates, cycles) | the file it attaches to has any change, whatever its line; for a duplicate or a cycle, any file it involves has a change |
| `hub_module`, `module_instability` on an unchanged file | the same rule does not report it for the files as they were at the merge base |
| `doc_false_on_public_function` | its `def` line is added or modified |
| `cross_file_rule_crashed` | always |

Cross-file rules are computed over every scanned file; only the
reporting is narrowed. Per-file rules run on the changed files alone.
Every path in `--paths` must sit under the directory the task runs in.

| File | Changed lines |
|---|---|
| Modified | the lines its hunks add or modify |
| New (committed, staged or untracked) | every line |
| Renamed and edited | the lines edited after the rename |
| Renamed without edits | none — the file counts as unchanged |
| Only lost lines | none, but the file counts as changed for line-less and cross-file findings |
| Deleted | ignored |

### Score and `--strict`

The quality score, the finding counts and the `--strict` gate cover
the reported findings only. `Files` and `Lines` in the summary count
the changed files. Every format says so:

- `text` prints a `Changed-code scope: …` line above the findings and
  below the summary.
- `github` adds a `::notice::Changed-code scope: …` annotation.
- `ai` and `--summary-json` carry
  `"changed": {"base": "origin/main", "merge_base": "<sha>", "files": 3}`
  (`null` for a whole-project run).

### Suppression ratchet

Each `# credence:` / `# credence-file:` directive added relative to
the base is reported as a `credence_suppression_added` finding on the
directive's line, so a new exception is visible in review. A directive
counts as added when it sits on a changed line and its file holds more
directives with that scope, rule list and reason than at the merge
base: moving a directive adds nothing, rewording its reason or rule
list does.

The finding has severity `low` and confidence `high`, outside the
default `--strict` gate. `--strict-suppressions` raises it to severity
`high` so `--strict` exits 1 on it. It is not subject to inline
suppression.

### Combining with other flags

| Combination | Behaviour |
|---|---|
| `--paths` | Limits the scan as usual; changed files outside the paths are not reported. |
| `--baseline` | Splits the reported findings into new and baselined; `--strict` gates on the new ones. |
| `--update-baseline` | Rejected — a baseline is a snapshot of every finding. |
| `--base` or `--strict-suppressions` without `--changed` | Rejected. |

The task raises with a message naming the cause when the directory is
not in a git repository, when the base ref is not a valid or known
ref, and when the base shares no history with `HEAD`.

### CI

The merge base must be present in the clone, so fetch full history:

```yaml
- uses: actions/checkout@v4
  with:
    fetch-depth: 0
- run: mix credence.check --changed --base "origin/${{ github.base_ref }}" --strict --format github
```

## Agent instructions (`usage-rules.md`)

The package ships `usage-rules.md`: how to run the check and treat a
finding, then every rule with a one-sentence summary, grouped by
category. It follows the [`usage_rules`](https://hex.pm/packages/usage_rules)
convention, so `mix usage_rules.sync` copies it into a project's agent
instructions and an agent knows the rules before it writes code.

The file is generated from the rule moduledocs:

```sh
mix credence.usage_rules           # write the file
mix credence.usage_rules --check   # exit 1 when it is stale
```

## Complementing with Credo

This catalog targets LLM failure modes — runtime hazards, idiom
misuse, narration, GenServer / OTP shape, IOSP, naming
conventions. It deliberately doesn't measure raw **complexity**
(cyclomatic, nesting, function length, function arity) — those
are well-covered by [Credo](https://github.com/rrrene/credo) and
that's where they belong.

This catalog **does** ship DRY rules — `repeated_subtree_in_function`,
`repeated_subtree_in_module`, `cross_file_duplicate_block`,
`cross_file_near_duplicate`, `repeated_case_arm_body`,
`wildcard_import` (see the DRY section
in the rule catalog below). They overlap with some Credo checks
but the AST-clustering approach catches structurally-equivalent
duplicates that Credo's surface-level checks miss.

Running both is fine; nothing duplicate-reports verbatim. A
minimal `.credo.exs` for the dimensions this catalog skips:

```elixir
%{
  configs: [
    %{
      name: "default",
      strict: false,
      checks: [
        # Complexity — caught by Credo, not here.
        {Credo.Check.Refactor.CyclomaticComplexity, max_complexity: 12},
        {Credo.Check.Refactor.Nesting, max_nesting: 3},
        {Credo.Check.Refactor.FunctionArity, max_arity: 6},
        # Disable anything that overlaps with this catalog if you
        # don't want double-reporting (e.g. Credo's Refactor.UnlessWithElse
        # overlaps with this project's WithComplexElse intent).
      ]
    }
  ]
}
```

`mix credo --strict` plus `mix credence.check --baseline --strict`
gives you both gates.

## Configuration

`Application` env keys read by `mix credence.check`:

```elixir
# config/config.exs (or config/dev.exs + config/test.exs)
config :credence_rules,
  # Default output format. Overridden by `--format` on the CLI.
  default_format: :github,
  # Files excluded from the scan — typically codegen output.
  generated_paths: ["lib/my_app/generated_names.ex"],
  # Pre-existing modules whose names end in OOP-style suffixes
  # (Manager / Service / Helper / Handler / …) but are grandfathered
  # in rather than renamed.
  allowed_modules: [
    MyApp.Discovery.Manager,
    MyApp.OTA.Manager
  ],
  # Layer enforcement for `forbidden_module_dependency`. Each entry
  # is a `{source_pattern, target_pattern}` regex pair: any time a
  # module matching the source references one matching the target,
  # the rule fires (boundary-tier — fails `--strict`).
  forbidden_edges: [
    # Controllers can't call Repo directly — go through a context.
    {~r/Web\..*Controller$/, ~r/^MyApp\.Repo$/},
    # Schemas can't call contexts (cycle hazard).
    {~r/Schema$/, ~r/^MyApp\.Context\./},
    # Lib code can't depend on the web layer.
    {~r/^MyApp\.Lib\./, ~r/^MyAppWeb\./}
  ]
```

### Per-rule options (`:rule_opts`)

Every rule in this catalog accepts options for tuning thresholds,
allowlists, and detection knobs. To set them project-wide, use
`:rule_opts` keyed by the rule's atom name (the same atom the
finding output shows):

```elixir
config :credence_rules,
  rule_opts: %{
    # Lift large_defstruct's clustering bar
    large_defstruct: [
      min_clusters: 3,
      min_cluster_size: 4,
      scan_min_fields: 15
    ],
    # Tighten GenServer thresholds across the per-instance and
    # read-bypass shapes too
    genserver_handle_call_explosion: [
      max_handle_call: 12,
      max_handle_call_per_instance: 20,
      max_handle_call_read_bypass: 24
    ],
    # Use BEAM imports for forbidden_module_dependency edges —
    # drops alias/typespec noise
    forbidden_module_dependency: [graph_source: :beam],
    # Add project-specific side-effect modules to the predicate /
    # normalizer detectors
    iosp_predicate_side_effects: [
      side_effect_modules: ~w(Repo Req Phoenix.PubSub MyApp.Mailer MyApp.Cache)
    ],
    iosp_normalizer_side_effects: [
      normalizer_prefixes: ~w(normalize_ parse_ to_ from_ coerce_)
    ],
    # Add project cliches to the vague-test-name detector
    vague_test_name: [
      additional_vague_patterns: [~r/\Aworks fine\z/i]
    ],
    # Treat additional HTTP clients as "real external"
    real_external_client_in_test: [
      client_modules: ~w(Req HTTPoison Bamboo)
    ]
  }
```

The analyser merges these opts on top of the global ones
(`:source`, `:allowed_modules`) before calling each rule's
`check/2`. Rules without an entry use their defaults; rules with
an entry get the merged opts. See each rule's moduledoc for the
full option list.

### Named layers (`layer_violation`)

`:forbidden_edges` names individual module pairs. `layer_violation`
states the whole stack: declare the layers from top to bottom and
every dependency that points up is reported.

```elixir
config :credence_rules,
  rule_opts: %{
    layer_violation: [
      # Tiers, highest first. A layer may depend on the tiers below it.
      layers: [
        [web: ~r/^MyAppWeb\./],
        # Sibling layers share a tier: they may depend on each other,
        # but not in both directions.
        [accounts: ~r/^MyApp\.Accounts(\.|$)/, billing: ~r/^MyApp\.Billing(\.|$)/],
        [data: [~r/^MyApp\.Repo$/, ~r/^MyApp\.Schemas\./]]
      ],
      # Report project modules that match no layer.
      require_layer: true,
      # Modules outside the layering; never reported.
      exclude_modules: [MyApp.Application]
    ]
  }
```

| Option | Meaning |
|--------|---------|
| `:layers` | Tiers, highest first. A tier is a keyword list of `name: patterns`; a flat keyword list (`[web: ..., domain: ..., data: ...]`) puts each layer in its own tier. `patterns` is a regex, a string compiled as a regex, or a list of them, matched against the dotted module name. A module belongs to the first layer that matches it. The rule reports nothing when `:layers` is unset. |
| `:require_layer` | `true` reports modules that match no layer. Default `false`. |
| `:exclude_modules` | Modules (atoms or dotted strings) that belong to no layer. |
| `:graph_source`, `:exclude_paths` | Same meaning as in the other cross-file rules. |

Findings carry `meta.kind`:

| Kind | Reported when |
|------|---------------|
| `:upward_dependency` | A module depends on a module in a higher tier. One finding per module pair, on the depending module's file. |
| `:layer_cycle` | Sibling layers depend on each other through different modules. |
| `:unlayered_module` | With `:require_layer`, a module matches no layer. |

A module pair that `:forbidden_edges` forbids is reported by
`forbidden_module_dependency` alone, and a cycle between the same
modules by `circular_module_dependency` alone.

## Suppressing findings inline (`# credence:`)

A genuine exception to a rule belongs **at the code**, where the next
reader sees it — not buried in config. There are two scopes, each with
its own comment token.

### Line scope — `# credence:<rule>`

Exempts a single occurrence. Place it trailing the finding's line or on
the line directly above:

```elixir
# credence:filter_then_first — bounded 3-element list; clarity beats the micro-opt here
first_admin = users |> Enum.filter(& &1.admin?) |> List.first()

def child_spec(opts), do: adapter().child_spec(opts) # credence:nested_calls_should_pipe — facade delegation reads clearer flat
```

A directive on line _N_ covers findings on line _N_ (trailing comment)
and line _N+1_ (comment directly above).

### File scope — `# credence-file:<rule>`

Exempts the **whole file** — every matching finding in it, including
line-less cross-file findings (`hub_module`,
`cross_file_duplicate_block`, …). Place it at the top of the file,
above `defmodule`. Use it when the rule's premise doesn't hold for the
file as a whole (e.g. a module that is, by contract, a uniform pattern
matcher). This is the inline replacement for config `exclude_paths` /
`exclude_modules`:

```elixir
# credence-file:repeated_subtree_in_function — every Pattern rule shares the
#   check/2 + Macro.prewalk + build_issue shape by contract
defmodule CredenceRules.Pattern.TaggedTupleElemAccess do
```

### Common rules

Syntax: `# credence:<rule>[,<rule>…] <reason>` (and the `credence-file:`
variant).

- `<rule>` is the rule's atom name (as shown in finding output).
  Comma-separate several; `*` or `all` covers everything in scope.
- **A reason is required.** A directive with no justification still
  suppresses its target, but is itself reported as
  `credence_suppression_without_reason` — a boundary finding that fails
  `--strict`. Undocumented exceptions rot; the linter makes you write
  down _why_.
- A directive that names something other than a rule is reported as
  `credence_suppression_unknown_rule` (severity medium), and one whose
  rule reports no finding where the directive applies as
  `credence_suppression_unused` (severity low). A rule that is not
  running is exempt from both, and so is a file-scope `*`.
- Directives are read from real source comments only — a `# credence:`
  sequence inside a string or docstring is ignored.
- A cross-file finding that has a line takes a line directive like any
  other. A line-less one can only be suppressed with `credence-file:`
  (it has no line for the line-scope token to match).

## Severity, confidence, and strict mode

Every finding carries two ordinal dimensions on top of the rule / file / line:

- **`severity`** — how bad the finding is if it's real.
  - `:high` runtime hazards (data loss, deadlock, race), OTP role violations
  - `:medium` architecture / SRP / DRY smells
  - `:low` documentation, naming, narration
- **`confidence`** — how likely the detection is correct.
  - `:high` structural pattern matches that can't fire on the wrong shape
  - `:medium` heuristic detection (IOSP "mixed function" counts, name-based clustering)
  - `:low` name-only signals (vague test names, OOP-style suffixes)

Defaults come from the rule's category. Heuristic rules
(`iosp_mixed_function`, `repeated_subtree_*`, `large_defstruct`,
`vague_test_name`, `manager_service_module_name`, etc.) get
lower confidence. Rules can override per-module:

```elixir
defmodule MyApp.MyRule do
  use CredenceRules.Rule

  @severity :high
  @confidence :medium
end
```

### `--strict` gates on both dimensions

```sh
# Default: fails on severity:high AND confidence:high. Advisory rules
# cap at severity:medium, and a boundary rule rated below high/high
# (`non_assertive_map_access`, for one) is reported without failing.
mix credence.check --strict

# Stricter: include medium-severity findings (architecture, DRY,
# IOSP smells). Heuristic-confidence rules still excluded.
mix credence.check --strict --strict-min-severity medium

# Strictest: any non-:low severity, any confidence.
mix credence.check --strict --strict-min-severity medium --strict-min-confidence low
```

Output tags every finding with its dimensions: `[rule_name:42] (S:high C:high)`.

### Boundary vs advisory — backward compat

The older `boundary` / `advisory` split is preserved as a default
mapping: `advisory_rules` MapSet entries cap their severity at
`:medium`, so `--strict` (default high+high) never fails on an
advisory rule. Add a rule to `@advisory_rules` in
`lib/credence_rules.ex` to opt it out of the default gate
even if its category would otherwise push it to `:high`.

When adding a new rule, prefer "this violates an OTP role boundary"
over "this looks AI-ish." Treat global mutable facilities
(`:persistent_term`, `Application.put_env`, the process dictionary) as
suspicious by default — LLMs overuse them because they resemble static
variables or app globals.

The advisory list is maintained in `lib/credence_rules.ex` as
`@advisory_rules`. If you add a new rule, decide which tier it belongs
in and add it there if advisory.

## Boundary rules

### OTP role discipline

The Iron Law: no process without a runtime reason. GenServers
coordinate; they don't block, share global state, or do the work
themselves.

| Rule | Native replacement |
|------|--------------------|
| `conditional_supervisor_child` | child `start_link/1` returns `:ignore` |
| `ets_extract_then_enum` | `:ets.select/2` (match-spec) / `:ets.foldl/3` |
| `ets_owner_lifecycle_mismatch` | long-lived owner, OR `:persistent_term` for one-shot hydration |
| `genserver_as_kv_store` | ETS (`read_concurrency: true`), `:persistent_term`, or plain state |
| `genserver_receive_block` | spawn out + `handle_info/2`. Flags `receive` in the callbacks (`init`, `terminate`, `handle_*`) and private functions only they call; client-API functions, anonymous functions, spawned-process bodies and `after 0` flushes are not flagged. |
| `genserver_self_call_deadlock` | plain function call (or `GenServer.cast`) |
| `genserver_with_immutable_state` | plain functions on a struct (no `use GenServer`) |
| `no_genserver_callback_missing_impl` | `@impl true` annotation |
| `no_send_self_in_init` | `{:ok, state, {:continue, msg}}` + `handle_continue/2` |
| `persistent_term_abuse` | one-shot `init/1` hydration, OR ETS for live updates |
| `process_dict_in_genserver` | thread state through callback `state` arg |
| `process_whereis_for_liveness` | `Registry` + `{:via, …}` tuples |
| `sleep_in_genserver_callback` | `Process.send_after/3` + `handle_info/2` |
| `task_await_in_genserver_callback` | `Task.Supervisor.async_nolink/3` + `handle_info({ref, …}, _)` |
| `task_supervisor_without_down_handling` | `handle_info({ref, _}, _)` + `handle_info({:DOWN, _, _, _, _}, _)` |
| `unnamed_registry_or_dynamic_supervisor` | `name:` in the child's options. Flags `{Registry, opts}`, `{DynamicSupervisor, opts}`, `{Task.Supervisor, opts}`, `{Phoenix.PubSub, opts}` (or the bare module) in a list assigned to `children` or passed to `Supervisor.init/2` / `Supervisor.start_link/2`, when `opts` is a literal keyword list without `name:`. A supervised child's pid is returned to no one, so the process cannot be addressed. |
| `unsupervised_spawn` | `Task.Supervisor.start_child/2`, `{Task, fn}` in a children list, or `Task.async/1` |

### Function shape & contract

The `!` suffix, the `{:ok, _} | {:error, _}` envelope, and `m.k` vs
`m[:k]` are all contracts callers rely on. Rules in this section keep
those contracts honest.

| Rule | Native replacement |
|------|--------------------|
| `alternative_return_types` | split into `foo/N` and `foo!/N` |
| `bang_function_that_doesnt_raise` | raise on the error path (or drop the `!`) |
| `dual_key_access` | normalize keys at the boundary (atom or string, not both) |
| `function_level_else` | wrap the body in the `with` / `case` its clauses belong to. Flags `def f(x) do ... else ... end` with no `rescue` or `catch`: the `else` clauses match the body's value and raise `TryClauseError` on anything else. |
| `non_assertive_map_access` | `map.key` for required, `Map.get/2,3` for optional. Flags `map[:atom_key]`; not flagged: keyword-style receivers (`opts`, `config`, `params`, `attrs`, `assigns`, `*_opts`, …), call results, receivers the function shows to be a keyword list or also reads with `.key`, reads whose `nil` raises in place (`m[:k].field`, arithmetic), `private` fields, `mix.exs`, reads whose `nil` is branched on in place (`if`/`case`/`\|\|`), and the value under test in `assert`. |
| `rescue_catch_all` | `rescue e in [SomeError]` (or let supervisor restart). Flags `rescue _` / `rescue _e`, and `rescue e` whose body never uses `e`, in a `try` block or a function-level `rescue`. Test files are not flagged. |
| `static_apply` | `Module.fun(args)` (direct dispatch) |
| `unused_enum_operation` | `Enum.each/2` for side effects, or use the return |

### Safety

Boundaries against untrusted input and atom-table / GC blowup.

| Rule | Native replacement |
|------|--------------------|
| `binary_to_term_without_safe` | `:erlang.binary_to_term(bin, [:safe])` |
| `string_to_atom_unsafe` | `String.to_existing_atom/1` Not flagged: a value derived from `Atom.to_string/1` or from `System.get_env` / `fetch_env!`. |
| `jason_decode_atom_keys` | string keys, or `keys: :atoms!`. Flags `Jason.decode/2`, `Jason.decode!/2`, `Poison.decode/2`, `Poison.decode!/2` with `keys: :atoms`, `:jsx.decode/2` with `labels: :atom` and `:jsone.decode/2` with `keys: :atom`, nested or piped: every key of the input becomes an atom that is never garbage collected. |
| `atom_interpolation` | confirm the interpolated values are bounded (advisory — `:"a_#{b}"` has no `to_existing_atom` sugar form) |
| `mix_shell_outside_mix_task` | `Logger.<level>` or caller-injected `notify` callback (Mix is unavailable in releases) |
| `truthy_guard_non_boolean` | a guard that evaluates to a boolean (`when is_binary(x)`, `when x != nil`). Flags a `when` guard that tests a value for truthiness: a guard matches only on the literal `true`, so a truthy non-boolean never matches. A variable, field or key whose name ends in `?` or is already proven boolean via `is_boolean/1` earlier in the same `and` chain is not flagged. Confidence is `:medium`. |

### Configuration

Compile-time vs runtime is a sharp boundary in Elixir releases —
`Application.get_env` at module-attribute level pins to the build
node's config forever.

| Rule | Native replacement |
|------|--------------------|
| `application_get_env_at_compile_time` | `Application.compile_env!/2` |
| `application_put_env_in_code` | `config/*.exs` (declarative) Not flagged: a `use Application` module, a function that also starts the application (`Application.ensure_all_started`, `Mix.Task.run("app.start")`), `main/1`, and calls with `persistent: true`. |
| `missing_external_resource` | `@external_resource path` above a compile-time `File.read/1`, `File.read!/1`, `File.stream!`, `:file.read_file/1` or `:file.consult/1` (module attribute or module body). Fires when the module declares no `@external_resource`, or when the read path and every declaration are string literals and none match. Skips reads in `def`/`defmacro`/`quote`, modules defining `__mix_recompile__?/0`, and `.exs` files. |

### Ecto (database) boundary

These rules fire on N+1 queries and predicate-pushdown misses the
moment a project adopts Ecto.

| Rule | Native replacement |
|------|--------------------|
| `query_in_enum_map` | `Repo.all(from x in Q, where: x.id in ^ids)` / `Repo.preload/3` / `*_all/3`. Flags a `Repo` call in an `Enum` lambda or capture, or in the `do` body of a `for`; a `Repo` call in a `for` generator and test files are not flagged. Migrations, literal lists, a per-element `Repo.transaction`, `*_all` per chunk or group, and a list of queries run one by one are not flagged. |
| `repo_all_then_filter` | push predicate into `from … where: …`, or `having:` for an aggregate. A predicate that calls application code, and test files, are not flagged. |
| `struct_modified_before_changeset` | `Ecto.Changeset.put_change/3`, or the value in the params. Flags a `changeset` call whose first argument is a struct update (`%{user \| account_id: id}`), `Map.put/3`, `Map.merge/2` or `struct/2` on existing data, nested or piped: fields written onto the struct are data, not changes, so an update does not persist them. Skips struct literals (`%User{account_id: id}`) and plain variables. |

### Release / runtime correctness

| Rule | Native replacement |
|------|--------------------|
| `path_expand_priv` | `Path.join(:code.priv_dir(:app), "file")`; also flags `Path.expand("../priv/…", __DIR__)` inside a function → `Application.app_dir(:app, "priv/…")` |
| `placeholder_elision_comment` | the code the comment stands in for. Flags `# ... rest of the code`, `# rest of implementation here`, `# existing code unchanged`, `# (same as before)`, `# ... (remaining functions)` and `# … omitted for brevity`. Sentences that merely contain `rest` or `...` are not matched. |
| `unguarded_subscribe_in_mount` | `if connected?(socket), do: Phoenix.PubSub.subscribe(...)`. Flags `<Alias>.subscribe(...)` in a LiveView `mount/3` outside an `if` / `unless` / `case` / `cond` / `&&` / `and` on `connected?(socket)`. `mount/3` runs for the HTTP render and again on the WebSocket; the first subscription belongs to a process that exits after rendering. |

### Performance shapes that encode immutability

`length(list)` is O(n) because lists are linked; `String.length` is
O(n) because binaries are UTF-8. These rules catch the canonical
"I thought this was O(1)" mistakes.

| Rule | Native replacement |
|------|--------------------|
| `length_list_for_emptiness` | `list == []` / `match?([_ \| _], list)` |
| `string_concat_in_reduce` | iodata: `Enum.reduce(_, [], &[&2, &1]) \|> IO.iodata_to_binary` |
| `string_length_for_emptiness` | `s == ""` / `byte_size(s) == 0` |
| `list_append_in_reduce` | `acc ++ [x]` in `Enum.reduce` is O(n²) (`++` copies the left list). Prepend `[x \| acc]` and `Enum.reverse/1` once, or use `Enum.map/2`. |
| `sort_then_take_first` (advisory) | `Enum.sort(x) \|> hd()` / `List.first`/`List.last` → `Enum.min`/`max` (or `min_by`/`max_by`). O(n log n) → O(n). |
| `filter_then_first` (advisory) | `Enum.filter(e, f) \|> List.first()` / `hd(...)` → `Enum.find(e, f)` (short-circuits). |

## Advisory rules

These catch real LLM output patterns but aren't architectural — they're
naming, comments, or local readability.

### Test quality

| Rule | Catches |
|------|---------|
| `assert_element_never_fails` (boundary) | `assert element(view, sel)`, `assert form(...)`, `assert live_children(view)` and their `refute`s: the call returns a query struct or a list whether or not anything matches. Use `has_element?/2,3`, or `render/1` the element and match its HTML. |
| `assert_enum_all` | `assert Enum.all?(enum, fun)` (use a `for`-comprehension for per-element messages) |
| `assert_match_question` | `assert match?(pattern, expr)` (use `assert =`) |
| `conditional_assertion` | `assert a == 1 or b == 2` (passes when either comparison holds), and an `if`/`case`/`cond` on the result under test that asserts in one branch and does nothing in another. Type unions, `in`, and `x == 1 or x == 2` are not flagged. |
| `no_test_without_assertion` | `test "..."` blocks with no `assert`/`refute` |
| `no_trivially_truthy_assertion` | `assert true`, `assert :ok`, `assert _ = expr` |
| `process_sleep_in_test` | `Process.sleep/1` inside an `ExUnit.Case` module — use `assert_receive` / `assert_eventually` / `Mox.verify!` instead. Not flagged: a sleep inside an anonymous function handed to other code, `Process.sleep(:infinity)`, a self-recursive polling helper, and fake modules in the test file. |
| `rescue_swallow_in_test` (boundary) | a discarded `try` in a test whose `rescue _`, `rescue e` or `catch kind, reason` clause returns a value without asserting, re-raising or `flunk`: a crash or a failed `assert` in the `try` passes. Use `assert_raise`, or rescue the expected exception by name. |
| `test_name_body_mismatch` | a test name that opens with `raises`, `broadcasts`, `logs` (or `sends`/`receives`/`notifies` with a message noun) over a body with no `assert_raise`/`rescue`, `assert_receive`/`assert_broadcast`/mock expectation, or `capture_log` respectively |
| `vacuous_test` | a test whose body is literals, `Kernel` operators and standard-library data calls (`assert 1 + 1 == 2`): no application call, local helper, context or message passing |
| `weak_type_assertion` | `assert is_list(x)`, `assert %{} = x` or `assert x` as the only check a test makes on `x` (assert on the value: equality, a pattern with keys or elements, a size) |
| `real_external_client_in_test` | a `test` block that calls a real HTTP client (`Req`, `HTTPoison`, `Finch`, `Tesla`, `Mint`, `Hackney`) in a file with no Mox setup |
| `vague_test_name` | a `test "..."` whose name is too vague to say what is verified (`"works"`, `"it works"`, `"valid"`) |

### Conventions / naming

| Rule | Catches |
|------|---------|
| `def_is_prefix` | `def` / `defp` named `is_foo?` or `is_foo` (the `is_` prefix is reserved for guards). One finding per name and arity, at the first clause. |
| `manager_service_module_name` | `Foo.Manager`/`.Service`/`.Helper(s)`/`.Util(s)`/`.Handler`/`.Common`/`.Shared` (OOP service naming; `:forbidden_suffixes`). Exempt: behaviour modules (declare `@callback`/`@macrocallback`, e.g. `CommandHandler`), `*Helpers` modules under a `*Web` namespace, test code, and `*Handler` modules that define `log/2` (`:logger` handlers). Also exempt: a `*Manager` that is a Supervisor or DynamicSupervisor, or a GenServer / GenStage that handles `:DOWN` or `:EXIT`. |

### Readability / local shape

| Rule | Catches |
|------|---------|
| `case_with_single_wildcard_arm` | `case x do _ -> body end` (dead case) |
| `case_destructure_should_be_function_clause` | A function whose whole body is a two-arm `case` on a parameter — one arm destructures and binds data (binary/tuple/map/struct/list), the other is `_` with a simple fallback (`{:error, _}`, `nil`, …). Prefer function-head pattern matching + a fallback clause. Common LLM/binary-parser habit. Complements `case_arg_could_be_function_clauses` (3+ clauses) and `case_with_single_wildcard_arm` (1 arm). |
| `with_complex_else` | `with ... else` block with 4+ arms (threshold configurable) |

### Hygiene

| Rule | Catches |
|------|---------|
| `io_inspect_in_lib` | `IO.inspect` in library code (debugging leftover) |
| `magic_timeout_literal` | bare integer timeouts (extract to module attribute) |
| `stub_function` | A `def` / `defp` whose whole body is `raise "not implemented"` (also `TODO` / `unimplemented` messages and `raise RuntimeError, ...`), or a bare `:ok` / `nil` / `[]` / `%{}` / `{:ok, literal}` with a `TODO`, `FIXME`, `placeholder`, `stub` or `not implemented` comment directly above or inside it. A literal body without such a comment is not flagged, nor are files under `test/`. |

### Error-handling shape

LLMs default to Java/Python-style "log and continue" error handling, which is
the opposite of the Elixir-supervisor model. These rules push back.

| Rule | Catches |
|------|---------|
| `rescue_without_reraise` | `rescue e -> Logger.error(...); :error` — logs but swallows the exception with a generic atom (different from `rescue_catch_all`, which is for `rescue _ -> _`) |
| `reraise_without_stacktrace` | `reraise e, []` / `reraise e, nil` — `reraise` exists to preserve the stack, and `[]`/`nil` drops it. Use `__STACKTRACE__`. |
| `false_success_error` | In a function named `validate_*` / `check_*` / `verify_*` / `lint_*` / `valid?`, a `case` or `with ... else` clause `{:error, _} -> :ok` (or `true`, `[]`, `{:ok, literal}`) that matches every error and discards the reason, so each failure is reported as a pass. Skips specific reasons (`{:error, :enoent}`), guarded clauses, bare `:error`, inverted checks (the `:ok` branch returns an error, `false` or raises), and branches that do more than return the literal. |
| `failure_as_success` | A `catch` clause that matches everything (`_`, a bare variable, `_kind, _reason`) and whose whole body is `:ok`, `true`, `[]`, `%{}` or `{:ok, literal}`: every failure is answered with a success value. Skips `rescue` clauses (see `rescue_catch_all`), clauses that name a kind or value (`:exit, _`), guarded clauses, bodies that log or build a value, `nil` / `:error` bodies, and files under `test/`. |
| `raise_without_module` | `raise "message"` — becomes a generic `RuntimeError`. Pick a stdlib exception (`ArgumentError`, `KeyError`, …) or a `defexception` in your app so callers can rescue / pattern-match the failure class. Test files and `.exs` scripts are skipped. |
| `empty_map_pattern_as_shape_claim` | `%{}` in a pattern position where the body assumes keys exist — `%{}` matches every map |
| `tagged_tuple_elem_access` | `elem(result, 1)` on an `{:ok, value}` / `{:error, reason}` tuple — pattern-match the tag instead |
| `unsafe_assertive_match_on_fallible_result` | a top-level `{:ok, value} = fallible_call()` — crashes with `MatchError` on `{:error, _}`; use `case` / `with`, or the `!` variant |

### Idiomaticity (LLM-shape tells)

Patterns that LLMs ship because they pattern-match surface text without
grasping flow. Each rule names one specific "rewrap / threading-by-hand /
trinket" shape and points to the native primitive.

| Rule | Catches |
|------|---------|
| `identity_passthrough` | `case r do {:ok, v} -> {:ok, v}; {:error, e} -> {:error, e} end` — pure rewrap |
| `with_identity_do` | `with {:ok, r} <- f() do {:ok, r} end` — ceremony around a single match |
| `with_identity_else` | `with … else {:error, e} -> {:error, e}` — `else` block does nothing |
| `flat_map_filter` | `Enum.flat_map(fn x -> if cond, do: [x], else: [] end)` → `Enum.filter` |
| `try_rescue_with_safe_alternative` | `try do String.to_integer(x) rescue _ -> nil end` → `Integer.parse(x)` (also covers `Jason.decode!`, `Map.fetch!`, `Keyword.fetch!`, `Enum.fetch!`, `File.read!`, `File.write!`) |
| `nil_predicate_lambda` | `Enum.filter(fn x -> x != nil end)` / `Enum.reject(fn x -> x == nil end)` → `Enum.reject(&is_nil/1)` |
| `enum_each_assigned` | `result = Enum.each(...)` — `Enum.each/2` always returns `:ok`; the binding is wrong (wanted `Enum.map`) |
| `enum_into_for_map_new` | `Enum.into(pairs, %{})` (also piped + 3-arg mapper forms) → `Map.new/1,2`. `Enum.map(...) \|> Enum.into(%{})` is left to upstream `prefer_map_new`. |
| `hd_or_tl_call` | `hd(list)` / `tl(list)` → pattern match `[head \| rest]`. `hd([])` raises a generic `ArgumentError`; pattern matching produces an actionable `MatchError`. Not flagged: test files, a module-attribute argument (`hd(@retry_delays)`), and calls inside `defguard` / `defguardp`. |
| `if_value_else_nil` | `if value, do: value, else: nil` (and implicit-`else` form) — redundant; the bare expression already does this |
| `reduce_as_map` | `Enum.reduce([], fn x, acc -> [f(x) \| acc] end)` (reinvents `Enum.map`) — also catches the O(n²) `acc ++ [f(x)]` variant |
| `single_stage_pipe` | `x \|> foo()` with no further pipe stages — `foo(x)` is shorter and doesn't trick readers into looking for a chain that isn't there |
| `side_effect_in_pipe` | A `Logger.*` / `IO.puts`/`write`/`warn` call as a **non-terminal** pipe stage — it returns `:ok`, so the next stage gets `:ok` instead of the threaded data. Use `tap/1` (effect, value passes through) or lift it out. `IO.inspect` and last-stage effects are exempt. Advisory. |
| `nested_calls_should_pipe` | 3+ function calls nested through the **first** argument (`f(g(h(x)))`, `Enum.map(Enum.filter(Enum.uniq(l), p), f)`) read inside-out; a pipe reads top-to-bottom. Threshold `:min_pipe_depth` (default 3). Operators, control-flow, captures, data constructors, definition forms, and non-first-arg threading are excluded. Pairs with `single_stage_pipe`. Advisory. |
| `spec_returns_any` | `@spec foo(...) :: any()` / `:: term()` (also unions containing `any()`) — Dialyzer can't use it; spell out the real return type |
| `truthy_access_reused_in_body` | `if state.socket, do: :socket.close(state.socket)` — gates on an access expression then re-reads it in the body. Bind once with a pattern-matched helper or local `case` (preserving BOTH `nil` and `false` clauses to match `if`'s falsey semantics). Scoped to dot field access + `Map.get`/`Keyword.get` + bracket access; auto-skips `?`-suffix fields and bare variables. |
| `unaliased_module_use` | Fully-qualified `Some.Long.Module.func/1` used 3+ times in one function body (configurable via `min_count`) |
| `useless_try` | `try do ... end` with no `rescue`/`catch`/`after` — the `try` does nothing; drop it (let it crash) or use `case` if you wanted to branch |
| `boolean_case_over_value_case` | `case predicate?(value) do true -> use(value); false -> default end` → `case` on the value itself |
| `case_arg_could_be_function_clauses` | a function whose whole body is a `case` on one of its arguments → function-head clauses |
| `cond_shape_checks_should_case` | a `cond` whose branches test the shape of one value (`is_*`, `Map.has_key?`) and then extract from it → `case` with patterns |
| `list_check_then_head_tail` | a non-empty check followed by `hd/1`, `tl/1`, `List.first/1` or `Enum.at(list, 0)` → `[head \| tail]` pattern |
| `map_has_key_then_get` | `if Map.has_key?(map, key), do: Map.get(map, key)` → `case map do %{^key => value} -> ...` or `Map.fetch/2` |
| `match_test_then_extract` | `match?(pattern, value)` followed by extracting the same fields → one `case` that binds them |
| `nested_ok_error_cases_could_with` | nested `case` chains over `{:ok, _}` / `{:error, _}` → `with` |
| `nil_check_else_uses_value` | `if is_nil(x)` / `if x == nil` / `if x != nil` with a branch that uses `x` → pattern-match `nil` and the value |

### Comment & doc quality

LLM-generated code routinely ships with narrator commentary, restate-the-code
comments, "Phase 2" forward markers, and "fixed in PR #34" backward markers
that all rot the moment the surrounding code moves. These rules push the
project toward comments that describe the **current** code and explain WHY.

| Rule | Catches |
|------|---------|
| `narrator_comment` | `# Here we fetch X` / `# Now we validate` / `# Let's create` |
| `obvious_comment` | `# Fetch the user` above `Repo.get(User, id)` — short verb+article restatement, or a comment that spells out the called function's name (`# Generate embeddings` above `generate_embeddings(file)`). Not flagged: a heading followed by a blank line, and a comment that names something the next line does not show or gives a reason (`required`, `instead`, `again`, …). |
| `step_comment` | `# Step 1: …` / `# Step 2: …` (decompose into functions). Test files are skipped. |
| `narrator_doc` | `@moduledoc "This module provides …"` / `@doc "This function creates …"` |
| `boilerplate_doc_params` | `## Parameters\n- conn: The connection struct\n- params: A map of parameters` |
| `no_todo_or_roadmap_comment` | Forward markers: `# TODO`, `# FIXME`, `# Phase N`, `# follow-up`, `# we'll add … later` |
| `stale_reference_comment` | Backward markers: `# fixed in PR #34`, `# regression from #46`, `# previously …`, `# used to …`, `# since v0.3`, `# see commit abc123` |

The forward/backward split between `no_todo_or_roadmap_comment` and
`stale_reference_comment` is deliberate: forward markers are roadmap rot
("what we will do") and backward markers are history rot ("what we used to
do"). The right fix in both cases is to either do the work, capture the
context in the PR description, or rewrite the comment to describe the
current code.

### Architecture (module shape & function boundaries)

Module-level shape rules, IOSP, and framework-specific architectural
boundaries. None of these overlap Credo's per-function complexity
checks — they target the LLM "do everything in one place" failure
modes.

| Rule | Catches |
|------|---------|
| `iosp_mixed_function` | Functions that mix Integration (calls into other modules) and Operation (logic) — 3+ `Foo.bar(...)` calls + 3+ `if`/`case`/`cond` constructs **nested** (effective nesting depth ≥ 2) in one body. `with` and `try` never add depth; a single top-level `case`/`with` is treated as an integration dispatch, so flat protocol parsers and sequential `init/1` setup (control-flow as siblings, not nesting) are spared. Tunable via `:iosp_min_nesting_depth` (set 1 for count-only). |
| `large_defstruct` | `defstruct` whose field names form ≥ 2 naming clusters of ≥ 3 fields each (e.g. `auth_*`, `billing_*`, `pref_*` all under one struct). The clusters signal sub-entities glued together. Wide-but-single-entity structs (wire-format mirrors, persisted records, cache entries with heterogeneous names) don't cluster and aren't flagged. Allowlist: `use GenServer`/`GenStage`/`:gen_statem`, `@behaviour GenServer`/`:gen_statem`/`:gen_event`, `use Ecto.Schema`, and two-party handshake structs (`peer_*`/`local_*`, `initiator_*`/`responder_*`, `client_*`/`server_*` as the two largest clusters, or 3+ crypto-handshake field names). |
| `module_that_re_exports_only` | A module with 3+ public `def`s (`:min_defs`) where every public `def` is a one-line passthrough to a single remote module with no parameter transformation. Use `defdelegate` to document the passthrough, or drop the wrapper entirely. |
| `module_with_many_use_statements` | A `defmodule` with 5+ top-level `use` statements (configurable via `:max_uses`). LLM "kitchen sink" tell. |
| `option_branched_function` | `def go(opts \\ []) do case Keyword.get(opts, :mode) do ...` with 3+ branches. Manual dispatch via opts; split into one function per mode. |
| `boolean_flag_argument` | A function with a boolean flag parameter — a default arg whose default is `true`/`false` (`def render(doc, compact \\ false)`). A boolean usually means the function does two things, and `render(doc, true)` is unreadable. Split into two intention-named, composable functions. Not flagged: a function that returns the parameter itself, a setter named after it (`set_dirty(data, dirty \\ true)`), and test files. Advisory. |
| `oversized_message_handler_module` | A module with > 20 (configurable via `:max_handlers`) total `handle_info` + `handle_call` + `handle_cast` + `handle_event` clauses. Cross-behaviour cousin of `genserver_handle_call_explosion` — fires on `:gen_statem`, `GenEvent`, and behaviour-implementing modules that the GenServer-gated rule misses. Test modules skipped; honours `:exclude_modules`. |
| `schema_with_business_logic` | An Ecto schema module (recognised by its `schema` / `embedded_schema` block, also the `typed_*` variants) with a public function that has a side effect: it calls `Repo`, a mailer, an HTTP client, `File`, a process, `Oban`, `PubSub` or an Erlang table, or passes arguments to another module and discards the result. Changesets, `new/0,1`, computed values, query builders and `Ecto.Multi` pipelines are not flagged. The message names the call. |
| `fat_controller` | Phoenix controllers (`use ...Controller`, `use ..., :controller`) with non-action public defs (arity != 2; arity 3 also counts as an action in a controller that overrides `action/2`). Move helpers into a context — LiveViews, mailers, and tests can reuse them without going through a conn. |
| `liveview_query_in_mount` | Phoenix LiveView `mount/3` (or `mount/4`) that calls `Repo.*` / HTTP clients / `Oban.insert` without a `connected?(socket)` guard. `mount` fires twice (HTTP render + WebSocket connect); each call runs twice per page view. |
| `forbidden_module_dependency` | **Opt-in** — declare layer rules as `{source_pattern, target_pattern}` regex pairs in `:forbidden_edges`. The rule flags any time a module matching `source_pattern` references one matching `target_pattern`. Boundary-tier (fails `--strict`) since it's opt-in. |
| `logger_call_in_mix_task` | `Logger.<level>` call inside a `Mix.Tasks.*` module. Mix tasks should use `Mix.shell().info/error` for user-facing output so tests can swap in `Mix.Shell.Process` / `Mix.Shell.Quiet`. Advisory because long-running production-shaped maintenance tasks may legitimately use Logger for aggregation. |
| `iosp_normalizer_side_effects` | A function named `normalize_*`, `parse_*`, `to_*`, `from_*`, `cast_*`, `serialize_*`, `deserialize_*` or `format_*` that performs a side effect. The name promises a pure transformation. |
| `iosp_predicate_side_effects` | A function whose name ends in `?` that performs a side effect (`Repo`, HTTP, `GenServer.call`). Load the data first and decide on it. Process and filesystem probes, clock reads and ETS / `:persistent_term` lookups are exempt. |
| `liveview_db_calls_outside_mount` | A LiveView or LiveComponent that calls `Repo.*`, an HTTP client or a `Mailer` module directly from a callback or helper. Go through a context function. |
| `no_internal_module_crossing` (boundary) | A reference to a `*.Internal.*` module from outside its parent context (alias, call, `defdelegate`). The namespace marks a private API; call the context's public functions. |

#### Cross-file architecture rules

These see every scanned file at once, so they can flag patterns that span files. Built on a shared module dependency graph (`CredenceRules.CrossFile.ModuleGraph`) — only project-local modules count; stdlib and deps are filtered out.

| Rule | Tier | Catches |
|------|------|---------|
| `circular_module_dependency` | boundary | SCCs of size ≥ 2 in the module dependency graph. Cycles couple build, test, and reasoning lifetimes. Pair with the baseline gate to pin existing cycles. An unused `alias` and an Ecto association inside a `schema` block are not edges. |
| `doc_false_on_public_function` | advisory | `@doc false` on a public `def` that no other scanned file (tests included) calls, captures, delegates to or names by atom — it should be `defp`. Examined when a file has `:min_count` such functions (default 2). OTP callbacks, `@impl` functions, `:logger` handler callbacks, PubSub `dispatch/3`, dunder functions and functions the file itself refers to as public do not count. A reference the rule cannot resolve counts as a reference. |
| `hub_module` | advisory | Modules with fan-in ≥ 15 (`:max_fan_in`) AND larger than `:max_vocab_loc` (default 60) lines. High-fan-in modules are change bottlenecks. Tiny modules are auto-exempt: a small high-fan-in module is a stable vocabulary type (`NodeId`, `Version`) whose wide reach is by design, not an accumulation of logic. Also exempt: Ecto schemas, ExUnit case templates and modules in files under `test`, Phoenix endpoints and routers, and `:exclude_modules`. Also exempt: a leaf module (project fan-out ≤ `:max_leaf_fan_out`, default 1), a module that defines no functions, a data-structure module (top-level `defstruct`, not a GenServer / GenStage), and a module most of whose public functions read `Application` / `System` env. |
| `layer_violation` | boundary | **Opt-in** — named layers declared top to bottom in `rule_opts: %{layer_violation: [layers: ...]}`. Reports a module depending on a module in a higher tier, a dependency cycle between sibling layers, and (with `require_layer: true`) modules that match no layer. Skips module pairs `forbidden_module_dependency` reports and cycles `circular_module_dependency` reports. See [Named layers](#named-layers-layer_violation). |
| `module_instability` | advisory | Modules with instability = `fan_out / (fan_in + fan_out)` ≥ 0.8 AND fan-out ≥ 5 AND ≥ 2 corroborating smell signals from {`broad_interface` (≥ 5 public fns = shallow), `callback_explosion` (≥ 10 GenServer/gen_statem callback clauses), `large_shallow` (≥ 100 LOC **and** broad interface — size alone isn't a signal, since a narrow interface over a large body is a *deep* module), `cycle` (in a dependency SCC)}. Robert Martin's SDP + Ousterhout's deep modules. Role-aware: composition roots (`use Application`/`Supervisor`/`DynamicSupervisor`, `Mix.Tasks.*`), framework entry points (controllers, LiveViews, LiveComponents, views, HTML modules, channels, plugs, ExUnit cases and case templates, ExMachina factories) and test code are exempt; process owners (GenServer/gen_statem) go through the gate, so a focused one is spared but a god-process fires. A deep protocol module spanning crypto/TLV/framing for one vertical flow scores zero and is spared (no `multi_domain` signal — "unrelated vs cohesive" isn't graph-decidable). Tunable: `:max_instability`, `:min_fan_out`, `:min_signals`, `:min_public_api`, `:min_loc`, `:min_callbacks`, `:role_aware`. `use Oban.*`, `use Broadway` and `use Quantum` modules count as framework entry points. |

### GenServer responsibility

The GenServer SRP rule lives in `:concurrency` (it's a runtime
bottleneck concern, not just shape):

| Rule | Catches |
|------|---------|
| `genserver_handle_call_explosion` | GenServers with 8+ `handle_call/3` clauses (configurable via `:max_handle_call`); 16+ for per-instance servers registered with a `{:via, _, _}` name (`:max_handle_call_per_instance`) and for servers whose public read functions hit their own ETS table directly (`:max_handle_call_read_bypass`). All callers serialise through one mailbox — split by concern instead of accumulating responsibilities. |

### DRY (duplication / scope hygiene)

Inspired by the kiron0/dry VS Code extension and
[ex_dna](https://github.com/elixir-vibe/ex_dna), normalised at the AST
level. Before hashing, the canonical form
(`CredenceRules.AstNormalize`) drops what does not change the shape of
the code:

- variable names — variables are numbered by first occurrence, so
  `f(a, b, a)` matches `f(x, y, x)` and not `f(a, b, c)`;
- literal values (numbers, strings);
- the name of a `def`/`defp`/`defmacro`/`defmacrop`;
- `&&`/`||`/`!` versus `and`/`or`/`not`, and `~w(a b)` versus `["a", "b"]`;
- the field order of map and struct literals.

The duplication rules compare three kinds of fragment
(`CredenceRules.AstFragments`): a subtree, a multi-clause function
taken as one unit, and a run of adjacent sibling forms. Only the
largest duplicated fragment at a location is reported.

| Rule | Catches |
|------|---------|
| `repeated_subtree_in_function` | Same normalised AST subtree (≥ 14 nodes) appearing 2+ times in one `def`/`defp` body. Suggests extracting a private helper that takes the varying pieces as args. Dropped by default: pure data literals (lookup-table rows, tuple specs, argument keyword lists — `flag_pure_data_duplicates: true` to report) and logging / CLI scaffolding (`Logger.*`, `Mix.shell().*`, `OptionParser.parse`, `inspect`/`to_string`/`Integer.to_string(_, 16)` shapes with no project-module call — `flag_logging_idioms: true` to report). One function called with different arguments, Ecto `fragment`s and migration modules are dropped. |
| `repeated_subtree_in_module` | Same normalised code (≥ 16 nodes) appearing in 2+ distinct functions in one module, when a copy spans ≥ 3 lines (`:min_lines`) or has ≥ 30 nodes: a subtree or a run of up to four adjacent statements inside the function bodies, or two multi-clause functions with the same clauses (lookup tables written as clauses — `def code(:low), do: 1` — count as pure data). Suggests extracting a private function. Same pure-data and logging/CLI-scaffolding carve-outs as `repeated_subtree_in_function` (e.g. identical keyword-list arg shapes to a builder call; `Logger` / `Mix.shell()` / `OptionParser.parse` lines shared across functions). One function called with different arguments is dropped. |
| `repeated_case_arm_body` | Two or more non-wildcard `case` clauses whose bodies are identical (structure, literals and variables) and whose patterns differ only in literals. Suggests merging with a guard (`x when x in [a, b] -> body`). Not flagged: lookup tables (`:a -> 1; :b -> 2`), arms whose patterns differ in structure, and single-token bodies (`:ok`, a bare variable). |
| `wildcard_import` | `import Foo` without `:only` / `:except` in a module body or at the top level of a file. Brings every public function into local scope; readers can't tell whether `name(...)` is local, Kernel, or imported. Not flagged: DSL modules written to be imported whole (`Config`, `Bitwise`, `Record`, `Ecto.Query`, `Ecto.Changeset`, `Plug.Conn`, `Phoenix.Component`, `Mox`, the Phoenix/Plug/Swoosh test helpers, everything under `ExUnit`, and `Phoenix.Controller`, `Phoenix.HTML`, `Phoenix.LiveView`, the Phoenix / LiveDashboard / Oban Web routers, `Swoosh.Email`, `Telemetry.Metrics`, `Nx.Defn`), a component module imported into a module that uses `Phoenix.Component`, LiveView or LiveComponent, in a test file a `*Helpers` / `*Fixtures` / `*Factory` module and the module under test, and imports inside a function body, `test` block or `quote`. |
| `cross_file_duplicate_block` | Same normalised code (≥ 20 nodes, `:min_nodes`) appearing in 2+ distinct files: a subtree, a multi-clause function with all its clauses, or a run of adjacent statements / definitions up to `:max_window` long (default 4; `1` turns runs off). Cross-file equivalent of `repeated_subtree_in_module`. Higher threshold (cross-file extraction has higher activation energy). A cluster whose every occurrence is in a `*_test.exs` file needs ≥ 60 nodes (`:min_test_nodes`). Language idioms — subtrees that touch only stdlib (`Enum`, `Map`, `Logger`, `Application`, …) + control-flow + literals, with no call into a project module — are dropped (`flag_language_idioms: true` to report them; `extra_stdlib_modules: [...]` to widen stdlib), and so are interface mirrors — a `@callback` and the matching `@spec` (`flag_interface_mirrors: true` to report them). Attaches finding to the lexicographically-smallest path; message names every file the cluster appears in. A cluster reports when a copy spans ≥ 3 lines (`:min_lines`) or has ≥ 30 nodes. |
| `cross_file_near_duplicate` | Two functions in different files that are similar but not identical — a copy edited in a few places. Compares whole functions (all clauses of one name/arity) of ≥ 100 nodes (`:min_nodes`); a MinHash prefilter picks candidate pairs and a tree alignment confirms those with ≥ 90% matching nodes (`:min_similarity`). Exact duplicates, and pairs where one identical block covers three quarters of the smaller function, are left to `cross_file_duplicate_block`. Connected pairs form one finding, attached to the lexicographically-smallest path; the message names the functions. `same_file: true` also compares functions within one file; `:max_nodes` (default 3000) skips very large functions. |

## Layout

```
credence_rules/
├── lib/
│   ├── credence_rules.ex                          # rules/0, advisory_rules/0
│   ├── credence_rules/pattern/                    # one module per rule
│   └── mix/tasks/credence/check.ex                       # `mix credence.check`
├── test/credence_rules/pattern/                   # one test file per rule
└── eval/                                          # corpus, hand labels, `mix credence.eval`
```

`mix credence.eval` runs the catalog over real projects and compares
the result with hand labels. See [docs/evaluation.md](docs/evaluation.md).

## Adding a rule

1. Create `lib/credence_rules/pattern/my_rule.ex`:

   ```elixir
   defmodule CredenceRules.Pattern.MyRule do
     use CredenceRules.Rule

     @impl true
     def priority, do: 500

     @impl true
     def check(ast, _opts) do
       {_ast, issues} =
         Macro.prewalk(ast, [], fn node, acc ->
           # pattern-match and accumulate issues
           {node, acc}
         end)

       Enum.reverse(issues)
     end
   end
   ```

   `check/2` receives the file parsed by Sourceror with literal
   wrappers removed (`CredenceRules.SourcerorAst.unwrap_literals/1`):
   the shape `Code.string_to_quoted/2` returns, with Sourceror's
   metadata. For call-shaped matches, `CredenceRules.AstMatch.find/3`
   takes a pattern written as Elixir source and covers the piped and
   nested spellings at once:

   ```elixir
   AstMatch.find(ast, "Path.expand(path, __DIR__)", inside: "def _ do ... end")
   ```

2. Add a matching test file under `test/credence_rules/pattern/`.
3. If an upstream Credence rule reports the same defect with the same
   advice on some shapes, declare it so the defect is reported once:

   ```elixir
   @upstream_equivalents [:no_list_append_in_reduce]
   ```

   Where that upstream rule reports a line, this rule's finding on the
   line is dropped; the shapes upstream does not match are still
   reported.
4. If the rule reports a defect that a more general rule of this
   catalog also reports, declare it so the specific finding replaces
   the general one on that line:

   ```elixir
   @supersedes [:raise_without_module]
   ```

5. If the rule is advisory rather than a boundary check, add the rule
   atom to the `@advisory_rules` set in `lib/credence_rules.ex`
   (advisory classification is the one decision a linter can't auto-
   discover for you).

`CredenceRules.rules/0` discovers every module under
`CredenceRules.Pattern.*` that exports `check/2`, so a rule needs no
central registration.

## Disabling individual rules

If a rule isn't a good fit for your project, exclude it via Application
env — by atom or by module reference:

```elixir
# config/config.exs
config :credence_rules,
  disabled_rules: [
    :obvious_comment,
    :step_comment,
    CredenceRules.Pattern.UnaliasedModuleUse
  ]
```

Unknown atoms are ignored silently, so a stale entry from a deleted
rule won't break the build.
