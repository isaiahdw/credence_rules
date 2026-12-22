defmodule CredenceRules.UsageRules do
  @moduledoc """
  Renders `usage-rules.md`: the catalog as instructions for a coding
  agent, in the format the `usage_rules` package collects from
  dependencies.

  The file opens with how to run the check and how to treat a finding,
  then lists every rule under its category with the first sentence of
  the rule's moduledoc. `mix credence.usage_rules` writes it.
  """

  alias CredenceRules.Category

  @path "usage-rules.md"

  @intro """
  # credence_rules usage rules

  `credence_rules` is a static-analysis catalog for Elixir, run with
  `mix credence.check`. Write code that passes it.

  ## Working with the check

  - Run `mix credence.check --changed` before finishing a change. It
    reports findings on the lines that differ from the default branch.
    `mix credence.check` reports the whole project.
  - `--format ai` prints JSON. Each finding carries `hint` (the fix),
    `carve_outs` (the cases where the rule is wrong) and `docs_url`.
  - Fix the code a finding points at. Read `carve_outs` first: when one
    applies, the finding is a false positive and the code stays.
  - Do not rewrite code into a different shape only to stop a rule from
    matching. The defect is still there.
  - Suppress a false positive with a comment on the line above,
    stating why: `# credence:<rule> — <reason>`. A whole file takes
    `# credence-file:<rule> — <reason>`. A directive without a reason,
    with an unknown rule name, or that suppresses nothing is itself
    reported.
  - Do not add a finding to the baseline file to make a run pass.
  """

  @doc "The path of the generated file, relative to the project root."
  @spec path() :: String.t()
  def path, do: @path

  @doc "The content of `usage-rules.md` for the rules in this build."
  @spec render() :: String.t()
  def render do
    by_category =
      (CredenceRules.rules() ++ CredenceRules.cross_file_rules())
      |> Enum.map(&{CredenceRules.rule_atom(&1), summary(&1)})
      |> Enum.group_by(fn {rule, _summary} -> Category.for_rule(rule) end)

    sections =
      for category <- Category.all(), entries = Map.get(by_category, category, []), entries != [] do
        lines = entries |> Enum.sort() |> Enum.map_join("\n", &entry/1)
        "## #{Category.label(category)}\n\n#{lines}\n"
      end

    Enum.join([@intro | sections], "\n")
  end

  defp entry({rule, summary}), do: "- `#{rule}`: #{summary}"

  # The first sentence of the moduledoc, without its "Kind rule:" label.
  defp summary(module) do
    case Code.fetch_docs(module) do
      {:docs_v1, _, _, _, %{"en" => doc}, _, _} -> first_sentence(doc)
      _ -> ""
    end
  end

  defp first_sentence(doc) do
    doc
    |> String.split("\n\n", parts: 2)
    |> hd()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.replace(~r/^[A-Za-z][A-Za-z -]* rule: /, "")
    |> String.split(~r/(?<=[.!?])\s/, parts: 2)
    |> hd()
    |> capitalize()
  end

  defp capitalize(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp capitalize(other), do: other
end
