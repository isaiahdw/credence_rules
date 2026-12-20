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
| `hexpm/hexpm` | `288b29d` | Maintained | 182,400 | 6.2 | 10.5 | 0.25 |
| `livebook-dev/livebook` | `932cf1d` | Maintained | 90,636 | 7.5 | 14.0 | 0.71 |
| `thechangelog/changelog.com` | `31c4330` | Maintained | 32,141 | 17.5 | 30.5 | 1.18 |
| `tpendragon/glamscribe` | `ba8e7eb` | Vibe-coded | 54,793 | 8.5 | 17.5 | 0.22 |
| `noxiouz/vibe-game-portal` | `687419e` | Vibe-coded | 8,053 | 15.5 | 20.9 | 0.00 |
| `brendon9x/snap_vault` | `f4dadf4` | Vibe-coded | 7,805 | 16.1 | 30.5 | 0.77 |
| `pikdum/nx_tinygrad` | `97831d8` | Vibe-coded | 4,832 | 19.7 | 30.8 | 0.83 |
| `supermaciz/katanaute` | `860d475` | Vibe-coded | 3,946 | 9.4 | 12.9 | 0.00 |
| `cheerfulstoic/borderland_jomo` | `f7629e1` | Vibe-coded | 1,667 | 12.0 | 16.8 | 0.00 |

The list with full commit ids is `eval/corpus.json`.

Severity weights are those of `CredenceRules.Score` (high 5, medium 2,
low 1). A strict-failing finding is a boundary finding rated high
severity and high confidence: what `--strict` exits 1 on.

## Reading the rates

- The rates of the two kinds overlap. The catalog measures code
  quality; it does not classify a project as machine-written.
- A project's Quality Score is not comparable between projects of
  different size. Use the per-line rates.

## Running it

```sh
mix credence.eval --fetch
```

`--fetch` clones each project at its commit into `eval/corpus/`; later
runs reuse the clones. A project is parsed, never compiled or run. The
task prints the table above and, per rule, how many labelled findings
the catalog still reports.

| Option | Effect |
|---|---|
| `--repo NAME` | Run one project. Repeatable. |
| `--reuse` | Read the last results in `eval/results/` and do not run the check. |
| `--lost` | List the labelled true positives the catalog does not report and the labelled false positives it does. |
| `--sample` | Print the sampled findings that have no label, as entries for `eval/labels.json`. |
| `--markdown` | Print the corpus table. |

## Labels

`eval/labels.json` holds one entry per hand-labelled finding: project,
rule, path, line, a label and a one-line reason.

| Label | Meaning |
|---|---|
| `tp` | The rule's claim holds and a reviewer would want the change. |
| `fp` | The claim does not hold at that place. |
| `debatable` | The claim holds, and the change is not clearly an improvement. |

A label matches a finding on project, rule, path and line. The commits
are pinned, so a label stays attached to its code.

Use the labels when changing a rule: run `mix credence.eval --lost`
before and after. A tightening should remove `fp` entries from the
second list without adding `tp` entries to the first.

## Labelling a rule

`mix credence.eval --sample` prints, per project and rule, every
finding when there are eight or fewer and eight spread over the sorted
list otherwise, leaving out the ones already labelled. Open each
reported line in the project, set `label` and `note`, and add the
entry to `eval/labels.json`. A rule belongs in the strict gate only
when its labels hold no false positive.
