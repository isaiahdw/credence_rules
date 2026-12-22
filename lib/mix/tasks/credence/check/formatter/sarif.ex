defmodule Mix.Tasks.Credence.Check.Formatter.Sarif do
  @moduledoc """
  SARIF 2.1.0 formatter, for GitHub code scanning and other SARIF
  consumers.

  The output is one run:

  - `tool.driver.rules` lists each rule that reported, with its hint as
    `help`, its source as `helpUri` and its category and
    boundary/advisory class under `properties`.
  - `results` holds one entry per finding. `level` follows severity
    (`high` → `error`, `medium` → `warning`, `low` → `note`). The
    finding's fingerprint is in `partialFingerprints`, so a consumer
    tracks a finding across runs the same way the baseline does. A
    duplication finding lists its other copies as `relatedLocations`.
  - With a baseline loaded, each result carries `baselineState`: `new`
    or `unchanged`.

  A finding without a line has no `region`, which places it on the
  file. Paths are relative to the working directory, under the
  `%SRCROOT%` base.
  """

  alias CredenceRules.{Category, Finding}

  @schema "https://json.schemastore.org/sarif-2.1.0.json"
  @fingerprint_key "credenceFingerprint/v1"

  @spec render(map()) :: String.t()
  def render(%{issues: issues} = report) do
    rules = issues |> Enum.map(& &1.rule) |> Enum.uniq() |> Enum.sort()
    index = rules |> Enum.with_index() |> Map.new()
    baseline_state = baseline_state(report)

    Jason.encode!(%{
      "$schema" => @schema,
      "version" => "2.1.0",
      "runs" => [
        %{
          "tool" => %{
            "driver" => %{
              "name" => "credence_rules",
              "version" => version(),
              "informationUri" => "https://github.com/isaiahdw/credence_rules",
              "rules" => Enum.map(rules, &rule_descriptor/1)
            }
          },
          "results" =>
            issues
            |> Enum.sort_by(&{&1.path, &1.line || 0, &1.rule})
            |> Enum.map(&result(&1, index, baseline_state)),
          "properties" => run_properties(report)
        }
      ]
    }) <> "\n"
  end

  defp run_properties(%{score: %{totals: totals, per_kloc: per_kloc}}) do
    %{
      "lines" => totals.lines,
      "findingsPerKloc" => per_kloc && per_kloc.findings,
      "weightedPerKloc" => per_kloc && per_kloc.weighted
    }
  end

  defp run_properties(_report), do: %{}

  defp rule_descriptor(rule) do
    %{
      "id" => Atom.to_string(rule),
      "properties" => %{
        "category" => Category.for_rule(rule),
        "advisory" => CredenceRules.advisory?(rule)
      }
    }
    |> put_present("help", help(Finding.hint_for(rule)))
    |> put_present("helpUri", Finding.docs_url(rule))
  end

  defp help(hint) when is_binary(hint), do: %{"text" => String.trim(hint)}
  defp help(_hint), do: nil

  defp result(issue, index, baseline_state) do
    %{
      "ruleId" => Atom.to_string(issue.rule),
      "ruleIndex" => Map.fetch!(index, issue.rule),
      "level" => level(Map.get(issue, :severity)),
      "message" => %{"text" => issue.message},
      "locations" => [location(issue.path, issue.line, nil)],
      "properties" => %{
        "severity" => Map.get(issue, :severity),
        "confidence" => Map.get(issue, :confidence)
      }
    }
    |> put_present("partialFingerprints", fingerprints(Map.get(issue, :fingerprint)))
    |> put_present("relatedLocations", related(Map.get(issue, :meta)))
    |> put_present("baselineState", baseline_state.(issue))
  end

  defp level(:high), do: "error"
  defp level(:medium), do: "warning"
  defp level(_severity), do: "note"

  defp location(path, first, last) do
    physical = %{
      "artifactLocation" => %{
        "uri" => path |> to_string() |> Path.relative_to_cwd(),
        "uriBaseId" => "%SRCROOT%"
      }
    }

    %{"physicalLocation" => put_present(physical, "region", region(first, last))}
  end

  defp region(first, last) when is_integer(first) and first > 0 and is_integer(last),
    do: %{"startLine" => first, "endLine" => last}

  defp region(first, _last) when is_integer(first) and first > 0, do: %{"startLine" => first}
  defp region(_first, _last), do: nil

  defp fingerprints(fingerprint) when is_binary(fingerprint), do: %{@fingerprint_key => fingerprint}
  defp fingerprints(_fingerprint), do: nil

  # `meta.locations` entries are `path:first-last`, or a bare path.
  defp related(%{locations: [_ | _] = locations}) do
    locations
    |> Enum.with_index()
    |> Enum.map(fn {entry, id} ->
      case Regex.run(~r/^(.*):(\d+)-(\d+)$/, entry) do
        [_, path, first, last] ->
          path
          |> location(String.to_integer(first), String.to_integer(last))
          |> Map.put("id", id)

        nil ->
          entry |> location(nil, nil) |> Map.put("id", id)
      end
    end)
  end

  defp related(_meta), do: nil

  defp baseline_state(%{baseline_status: {:loaded, _path}} = report) do
    new_keys = report |> Map.get(:new_issues, report.issues) |> MapSet.new(&Finding.key/1)
    &if(MapSet.member?(new_keys, Finding.key(&1)), do: "new", else: "unchanged")
  end

  defp baseline_state(_report), do: fn _issue -> nil end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp version do
    case Application.spec(:credence_rules, :vsn) do
      nil -> "0.0.0"
      vsn -> List.to_string(vsn)
    end
  end
end
