# Evaluation corpus

The catalog is checked against real projects as well as fixtures. This
page records the corpus and the rates the catalog produces on it, so a
rule change can be compared with them.

## Corpus

"Maintained" projects are long-lived Phoenix applications with many
contributors. "Vibe-coded" projects describe themselves that way in
their GitHub description.

| Repository | Commit | Kind | Lines | Findings per 1,000 lines | Severity-weighted per 1,000 lines | Strict-failing per 1,000 lines |
|---|---|---|---|---|---|---|
| `hexpm/hexpm` | `288b29d` | Maintained | 182,400 | 6.9 | 11.2 | 0.25 |
| `livebook-dev/livebook` | `932cf1d` | Maintained | 90,636 | 8.2 | 14.7 | 0.71 |
| `thechangelog/changelog.com` | `31c4330` | Maintained | 32,141 | 18.0 | 31.1 | 1.18 |
| `tpendragon/glamscribe` | `ba8e7eb` | Vibe-coded | 54,793 | 8.9 | 17.9 | 0.22 |
| `noxiouz/vibe-game-portal` | `687419e` | Vibe-coded | 8,053 | 16.9 | 22.2 | 0.00 |
| `brendon9x/snap_vault` | `f4dadf4` | Vibe-coded | 7,805 | 16.9 | 31.3 | 0.77 |
| `pikdum/nx_tinygrad` | `97831d8` | Vibe-coded | 4,832 | 20.3 | 31.5 | 0.83 |
| `supermaciz/katanaute` | `860d475` | Vibe-coded | 3,946 | 10.1 | 13.7 | 0.00 |
| `cheerfulstoic/borderland_jomo` | `f7629e1` | Vibe-coded | 1,667 | 12.6 | 17.4 | 0.00 |

Severity weights are those of `CredenceRules.Score` (high 5, medium 2,
low 1). A strict-failing finding is a boundary finding rated high
severity and high confidence: what `--strict` exits 1 on.

## Reading the rates

- The rates of the two kinds overlap. The catalog measures code
  quality; it does not classify a project as machine-written.
- A project's Quality Score is not comparable between projects of
  different size. Use the per-line rates.

## Running it

Clone a project at the commit above, then from this repository:

```sh
mix credence.check --paths /path/to/clone --format ai > result.json
```

The project is parsed, never compiled or run. `lines`,
`weighted_findings` and `findings_by_file` in the result give the
rates.

## Labelling a rule

To measure a rule's precision, sample its findings from a result (all
of them up to eight, otherwise eight spread over the sorted list),
open each reported line in the project and mark it true positive,
false positive or debatable with a one-line reason. A rule belongs in
the strict gate only when its sample has no false positives.
