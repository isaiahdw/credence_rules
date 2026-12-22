defmodule CredenceRules.Changed.SuppressionRatchet do
  @moduledoc """
  Reports `# credence:` / `# credence-file:` directives added relative
  to a git base, as `:credence_suppression_added` findings.

  A directive counts as added when it sits on a changed line and the
  file holds more directives with the same scope, rule set and reason
  than it did at the merge base. Moving a directive within a file adds
  nothing; rewording its reason or rule list does.

  Findings carry `severity: :low`, `confidence: :high`, so the default
  `--strict` gate ignores them. `severity: :high` in the options puts
  them in the gate.
  """

  alias CredenceRules.{Changed, Suppression}
  alias CredenceRules.Changed.Git

  @rule :credence_suppression_added

  @doc """
  Findings for the directives added in `paths`.

  Options: `:severity` (default `:low`); `:git` and `:cd` as in
  `CredenceRules.Changed.load/2`.
  """
  @spec findings(Changed.t(), [String.t()], keyword()) :: [map()]
  def findings(%Changed{} = changed, paths, opts \\ []) do
    {severity, opts} = Keyword.pop(opts, :severity, :low)
    {git, git_opts} = Keyword.pop(opts, :git, Git)

    changed
    |> Changed.changed_paths(paths)
    |> Enum.filter(&(Path.extname(&1) in [".ex", ".exs"]))
    |> Enum.sort()
    |> Enum.flat_map(fn path ->
      previous = previous_source(git, changed, path, git_opts)

      path
      |> current_source()
      |> added(previous, &Changed.line_changed?(changed, path, &1))
      |> Enum.map(&finding(&1, path, changed.base, severity))
    end)
  end

  @doc """
  Directives of `current` that sit on a line accepted by `changed_line?`
  and exceed the matching directives of `previous`.
  """
  @spec added(String.t(), String.t(), (pos_integer() -> boolean())) :: [Suppression.directive()]
  def added(current, previous, changed_line?) do
    current_directives = Suppression.directives(current)
    current_counts = Enum.frequencies_by(current_directives, &identity/1)
    previous_counts = previous |> Suppression.directives() |> Enum.frequencies_by(&identity/1)

    current_directives
    |> Enum.filter(&changed_line?.(&1.line))
    |> Enum.group_by(&identity/1)
    |> Enum.flat_map(fn {identity, directives} ->
      excess = Map.fetch!(current_counts, identity) - Map.get(previous_counts, identity, 0)
      Enum.take(directives, max(excess, 0))
    end)
    |> Enum.sort_by(& &1.line)
  end

  defp identity(%{scope: scope, rules: rules, reason: reason}), do: {scope, rules, reason}

  defp current_source(path) do
    case File.read(path) do
      {:ok, source} -> source
      {:error, _reason} -> ""
    end
  end

  defp previous_source(git, changed, path, git_opts) do
    case git.show(changed.merge_base, Changed.previous_path(changed, path), git_opts) do
      {:ok, source} -> source
      :error -> ""
    end
  end

  defp finding(%{scope: scope, line: line, rules: rules, reason: reason}, path, base, severity) do
    token = if scope == :file, do: "credence-file", else: "credence"

    %{
      rule: @rule,
      path: path,
      line: line,
      message:
        "`# #{token}:#{Suppression.render_rules(rules)}` is a suppression added relative to " <>
          "#{base} (#{reason || "no reason given"}). Confirm the exception is justified.",
      severity: severity,
      confidence: :high,
      meta: %{line: line},
      fingerprint: nil
    }
  end
end
