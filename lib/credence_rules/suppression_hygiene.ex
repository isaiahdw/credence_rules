defmodule CredenceRules.SuppressionHygiene do
  @moduledoc """
  Findings about `# credence:` / `# credence-file:` directives that do
  nothing:

  - `credence_suppression_unknown_rule` — the directive names something
    that is not a rule, so it suppresses nothing.
  - `credence_suppression_unused` — the directive names a rule that
    reports no finding where the directive applies.

  A rule that is not running (disabled, or an upstream rule that the
  configuration switches off) is left alone: its directive is neither
  unknown nor unused. `*` directives at file scope are left alone too.

  `per_file/3` judges directives against one file's findings and skips
  names of cross-file rules; `cross_file/3` judges those against the
  cross-file findings of the whole scan.
  """

  alias CredenceRules.Suppression

  @typedoc """
  The rule names directives are judged against, as strings:

  - `:known` — every name a directive may use;
  - `:active` — the per-file rules running in this scan;
  - `:cross_file` — the cross-file rules running in this scan;
  - `:yielding` — for an upstream rule, the rules of this catalog that
    yield to it, whose directives cover its findings too.
  """
  @type catalog :: %{
          known: MapSet.t(String.t()),
          active: MapSet.t(String.t()),
          cross_file: MapSet.t(String.t()),
          yielding: %{optional(String.t()) => [String.t()]}
        }

  @synthetic ~w(
    analyse_crashed cross_file_rule_crashed credence_suppression_added
    credence_suppression_without_reason credence_suppression_unknown_rule
    credence_suppression_unused
  )

  @doc """
  Builds the catalog for a scan. `opts` are the options the upstream
  pattern rules run with.
  """
  @spec catalog(keyword()) :: catalog()
  def catalog(opts \\ []) do
    upstream =
      for status <- Credence.Pattern.rule_status(opts),
          do: %{name: Macro.underscore(status.name), enabled: status.enabled}

    ours = Enum.map(CredenceRules.rules(), &rule_name/1)
    cross_file = Enum.map(CredenceRules.cross_file_rules(), &rule_name/1)

    other_upstream =
      Enum.map(Credence.Syntax.default_rules() ++ Credence.Semantic.default_rules(), &module_name/1)

    %{
      known:
        MapSet.new(
          Enum.map(upstream, & &1.name) ++
            other_upstream ++ ours ++ cross_file ++ all_catalog_names() ++ @synthetic
        ),
      active: MapSet.new(ours ++ for(%{enabled: true, name: name} <- upstream, do: name)),
      cross_file: MapSet.new(cross_file),
      yielding: yielding()
    }
  end

  @doc """
  Hygiene findings for the directives in `source`, judged against the
  file's `findings` as they were before suppression.
  """
  @spec per_file([map()], String.t(), catalog()) :: [map()]
  def per_file(findings, source, catalog) do
    for directive <- Suppression.directives(source),
        name <- names(directive),
        kind = per_file_verdict(directive, name, findings, catalog),
        kind != :ok do
      finding(kind, directive, name)
    end
  end

  @doc """
  Hygiene findings for directives that name a cross-file rule.
  `sources` is `%{path => source}` for every scanned file and
  `findings` the cross-file findings before suppression.
  """
  @spec cross_file(%{optional(String.t()) => String.t()}, [map()], catalog()) :: [map()]
  def cross_file(sources, findings, catalog) do
    reported = Enum.group_by(findings, &{to_string(&1.rule), Map.get(&1, :path)})

    for {path, source} <- Enum.sort(sources),
        directive <- Suppression.directives(source),
        is_list(directive.rules),
        name <- directive.rules,
        MapSet.member?(catalog.cross_file, name),
        not Enum.any?(Map.get(reported, {name, path}, []), &applies?(directive, &1)) do
      :unused |> finding(directive, name) |> Map.put(:path, path)
    end
  end

  defp names(%{rules: :all, scope: :line}), do: [:all]
  defp names(%{rules: :all}), do: []
  defp names(%{rules: rules}), do: rules

  defp per_file_verdict(directive, :all, findings, _catalog) do
    if Enum.any?(findings, &applies?(directive, &1)), do: :ok, else: :unused
  end

  defp per_file_verdict(directive, name, findings, catalog) do
    cond do
      not MapSet.member?(catalog.known, name) -> :unknown
      MapSet.member?(catalog.cross_file, name) -> :ok
      not MapSet.member?(catalog.active, name) -> :ok
      Enum.any?(findings, &(applies?(directive, &1) and name in names_of(&1, catalog))) -> :ok
      true -> :unused
    end
  end

  defp applies?(%{scope: :file}, _finding), do: true

  defp applies?(%{scope: :line, line: at}, %{line: line}) when is_integer(line),
    do: at == line or at == line - 1

  defp applies?(_directive, _finding), do: false

  defp names_of(%{rule: rule}, catalog) do
    name = to_string(rule)
    [name | Map.get(catalog.yielding, name, [])]
  end

  defp finding(kind, %{scope: scope, line: line}, name) do
    token = if scope == :file, do: "credence-file", else: "credence"
    shown = if name == :all, do: "*", else: name

    %{
      rule: rule(kind),
      line: line,
      message: message(kind, "# #{token}:#{shown}", shown, scope),
      severity: severity(kind),
      confidence: :high,
      meta: %{line: line},
      fingerprint: nil
    }
  end

  defp rule(:unknown), do: :credence_suppression_unknown_rule
  defp rule(:unused), do: :credence_suppression_unused

  defp severity(:unknown), do: :medium
  defp severity(:unused), do: :low

  defp message(:unknown, directive, name, _scope) do
    "`#{directive}` names `#{name}`, which is not a rule, so the directive suppresses " <>
      "nothing. Check the name against the rule catalog."
  end

  defp message(:unused, directive, _name, :line) do
    "`#{directive}` suppresses nothing: the rule reports no finding on this line or the " <>
      "next. Remove the directive. A finding without a line is suppressed with `# credence-file:`."
  end

  defp message(:unused, directive, _name, :file) do
    "`#{directive}` suppresses nothing: the rule reports no finding in this file. " <>
      "Remove the directive."
  end

  defp yielding do
    for rule <- CredenceRules.rules(),
        function_exported?(rule, :upstream_equivalents, 0),
        upstream <- rule.upstream_equivalents() || [],
        reduce: %{} do
      acc -> Map.update(acc, to_string(upstream), [rule_name(rule)], &[rule_name(rule) | &1])
    end
  end

  defp all_catalog_names, do: Enum.map(CredenceRules.Category.rules(), &to_string/1)

  defp rule_name(module), do: module |> CredenceRules.rule_atom() |> to_string()

  defp module_name(module), do: module |> Module.split() |> List.last() |> Macro.underscore()
end
