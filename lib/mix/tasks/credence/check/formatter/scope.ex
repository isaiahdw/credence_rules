defmodule Mix.Tasks.Credence.Check.Formatter.Scope do
  @moduledoc """
  Renders the scope notice for a changed-code report, so the score and
  counts are not read as whole-project figures. Empty for a report
  without `:changed`.
  """

  @spec text_line(map()) :: iodata()
  def text_line(report), do: line(report, "[credence.check] ")

  @spec github_line(map()) :: iodata()
  def github_line(report), do: line(report, "::notice::")

  defp line(report, prefix) do
    case describe(report) do
      nil -> ""
      description -> [prefix, description, "\n"]
    end
  end

  defp describe(%{changed: %{base: base, merge_base: merge_base, files: files}}) do
    "Changed-code scope: findings and strict gate cover only lines changed vs " <>
      "#{base} (merge base #{String.slice(merge_base, 0, 12)}) in #{files} file(s); " <>
      "the score counts those files' lines — not the whole project."
  end

  defp describe(_report), do: nil
end
