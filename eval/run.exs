# Runs the catalog over the evaluation corpus and compares the result
# with the hand labels in eval/labels.json. See docs/evaluation.md.
#
#     mix credence.eval --fetch        # clone missing projects, then run
#     mix credence.eval --lost         # also list labels that changed side
#     mix credence.eval --reuse        # read eval/results, do not run the check
#     mix credence.eval --sample       # unlabelled findings to label next
#     mix credence.eval --markdown     # the corpus table for the docs
#
# A project is parsed, never compiled or run.

defmodule CredenceRules.Eval do
  @moduledoc false

  @sample_size 8
  @labels ~w(tp fp debatable)

  def main(argv) do
    {opts, _rest} =
      OptionParser.parse!(argv,
        strict: [
          dir: :string,
          fetch: :boolean,
          reuse: :boolean,
          repo: :keep,
          lost: :boolean,
          sample: :boolean,
          markdown: :boolean
        ]
      )

    dir = Keyword.get(opts, :dir, "eval/corpus")
    wanted = Keyword.get_values(opts, :repo)

    repos =
      "eval/corpus.json"
      |> read_json()
      |> Enum.filter(&(wanted == [] or &1["name"] in wanted))

    labels = "eval/labels.json" |> read_json() |> Enum.group_by(& &1["repo"])
    results = Enum.map(repos, &run_repo(&1, dir, opts))

    cond do
      opts[:markdown] -> print_markdown(results)
      opts[:sample] -> print_sample(results, labels)
      true -> print_report(results, labels, Keyword.get(opts, :lost, false))
    end
  end

  # Result of one project: its corpus entry, line count and findings
  # keyed the way labels are (rule, path relative to the project, line).
  defp run_repo(repo, dir, opts) do
    path = Path.join(dir, repo["name"])
    ensure_checkout(repo, path, Keyword.get(opts, :fetch, false))

    File.mkdir_p!("eval/results")
    out = Path.join("eval/results", repo["name"] <> ".json")

    if not (Keyword.get(opts, :reuse, false) and File.exists?(out)) do
      script = ~s(exec mix credence.check --paths "$1" --format ai > "$2" 2> "$3")
      IO.puts(:stderr, "[credence.eval] #{repo["name"]}")
      {_output, 0} = System.cmd("sh", ["-c", script, "sh", path, out, out <> ".log"])
    end

    payload = read_json(out)

    findings =
      for {file, entries} <- payload["findings_by_file"], entry <- entries do
        Map.put(entry, "path", Path.relative_to(file, path))
      end

    %{repo: repo, lines: payload["lines"], weighted: payload["weighted_findings"], findings: findings}
  end

  defp ensure_checkout(repo, path, fetch?) do
    cond do
      File.dir?(path) ->
        :ok

      fetch? ->
        File.mkdir_p!(path)
        git!(path, ["init", "-q"])
        git!(path, ["fetch", "-q", "--depth", "1", repo["url"], repo["commit"]])
        git!(path, ["checkout", "-q", "FETCH_HEAD"])

      true ->
        Mix.raise("#{path} is missing. Pass --fetch to clone #{repo["url"]} at #{repo["commit"]}.")
    end
  end

  defp git!(path, args) do
    {_output, 0} = System.cmd("git", ["-C", path | args])
    :ok
  end

  ## Report

  defp print_report(results, labels, lost?) do
    IO.puts(pad(["project", "kind", "lines", "findings", "/kloc", "weighted/kloc", "strict/kloc"]))

    for result <- results do
      IO.puts(pad(rate_row(result)))
    end

    compared = for result <- results, row <- compare(result, labels), do: row

    IO.puts("\nLabelled findings still reported, by label:")

    for label <- @labels do
      rows = Enum.filter(compared, &(&1.label == label))
      IO.puts("  #{String.pad_trailing(label, 10)} #{Enum.count(rows, & &1.reported?)} of #{length(rows)}")
    end

    IO.puts("\nPer rule (still reported / labelled):")
    IO.puts(pad(["rule", "tp", "fp", "debatable", "tp share"], 44))

    compared
    |> Enum.group_by(& &1.rule)
    |> Enum.sort()
    |> Enum.each(fn {rule, rows} ->
      IO.puts(pad([rule | Enum.map(@labels, &kept(rows, &1))] ++ [tp_share(rows)], 44))
    end)

    if lost? do
      print_locations("Labelled true positives not reported:", compared, "tp", false)
      print_locations("Labelled false positives still reported:", compared, "fp", true)
    end
  end

  defp rate_row(%{repo: repo, lines: lines, weighted: weighted, findings: findings}) do
    [
      repo["name"],
      repo["kind"],
      lines,
      length(findings),
      per_kloc(length(findings), lines, 1),
      per_kloc(weighted, lines, 1),
      per_kloc(Enum.count(findings, &strict_failing?/1), lines, 2)
    ]
  end

  defp strict_failing?(finding) do
    not finding["advisory"] and finding["severity"] == "high" and finding["confidence"] == "high"
  end

  defp per_kloc(_count, 0, _digits), do: "-"

  defp per_kloc(count, lines, digits),
    do: :erlang.float_to_binary(count * 1000 / lines, decimals: digits)

  # Each label of the project with whether the catalog reports it.
  defp compare(%{repo: repo, findings: findings}, labels) do
    reported = MapSet.new(findings, &key/1)

    for label <- Map.get(labels, repo["name"], []) do
      %{
        repo: repo["name"],
        rule: label["rule"],
        label: label["label"],
        location: "#{label["path"]}:#{label["line"] || 0}",
        reported?: MapSet.member?(reported, key(label))
      }
    end
  end

  defp key(entry), do: {entry["rule"], entry["path"], entry["line"] || 0}

  defp kept(rows, label) do
    case Enum.filter(rows, &(&1.label == label)) do
      [] -> "-"
      of_label -> "#{Enum.count(of_label, & &1.reported?)}/#{length(of_label)}"
    end
  end

  # Share of the rule's reported, labelled findings that are true
  # positives.
  defp tp_share(rows) do
    case Enum.filter(rows, & &1.reported?) do
      [] -> "-"
      reported -> "#{round(Enum.count(reported, &(&1.label == "tp")) * 100 / length(reported))}%"
    end
  end

  defp print_locations(title, compared, label, reported?) do
    IO.puts("\n" <> title)

    for row <- compared, row.label == label, row.reported? == reported? do
      IO.puts("  #{row.repo} #{row.rule} #{row.location}")
    end
  end

  defp pad(cells, first \\ 18) do
    [head | rest] = Enum.map(cells, &to_string/1)
    String.pad_trailing(head, first) <> Enum.map_join(rest, &String.pad_leading(&1, 14))
  end

  ## Sample

  # Per project and rule of this catalog: every finding when there are
  # eight or fewer, otherwise eight spread over the sorted list. Prints
  # the sampled findings that have no label, as label entries to fill in.
  defp print_sample(results, labels) do
    catalog =
      MapSet.new(CredenceRules.rules() ++ CredenceRules.cross_file_rules(), fn module ->
        module |> CredenceRules.rule_atom() |> Atom.to_string()
      end)

    for %{repo: repo, findings: findings} <- results do
      labelled = labels |> Map.get(repo["name"], []) |> MapSet.new(&key/1)

      findings
      |> Enum.filter(&MapSet.member?(catalog, &1["rule"]))
      |> Enum.group_by(& &1["rule"])
      |> Enum.sort()
      |> Enum.flat_map(fn {_rule, of_rule} -> of_rule |> Enum.sort_by(&key/1) |> spread() end)
      |> Enum.reject(&MapSet.member?(labelled, key(&1)))
      |> Enum.each(fn finding ->
        IO.puts(
          Jason.encode!(%{
            repo: repo["name"],
            rule: finding["rule"],
            path: finding["path"],
            line: finding["line"],
            label: nil,
            note: "",
            detail: finding["detail"],
            locations: finding["locations"]
          })
        )
      end)
    end
  end

  defp spread(items) when length(items) <= @sample_size, do: items

  defp spread(items) do
    step = (length(items) - 1) / (@sample_size - 1)
    for index <- 0..(@sample_size - 1), do: Enum.at(items, round(index * step))
  end

  ## Markdown

  defp print_markdown(results) do
    IO.puts(
      "| Repository | Commit | Kind | Lines | Findings per 1,000 lines | Severity-weighted per 1,000 lines | Strict-failing per 1,000 lines |"
    )

    IO.puts("|---|---|---|---|---|---|---|")

    for %{repo: repo} = result <- results do
      [_name, kind, lines, _count, rate, weighted, strict] = rate_row(result)
      slug = String.replace_prefix(repo["url"], "https://github.com/", "")
      commit = String.slice(repo["commit"], 0, 7)
      IO.puts("| `#{slug}` | `#{commit}` | #{kind} | #{lines} | #{rate} | #{weighted} | #{strict} |")
    end
  end

  defp read_json(path), do: path |> File.read!() |> Jason.decode!()
end

CredenceRules.Eval.main(System.argv())
