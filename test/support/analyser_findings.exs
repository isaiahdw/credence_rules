defmodule CredenceRules.TestSupport.AnalyserFindings do
  @moduledoc """
  Runs a source string through the `mix credence.check` per-file
  analyser, for rule tests that assert a rule fires on the AST and with
  the severity and confidence the task reports.
  """

  alias Mix.Tasks.Credence.Check.Analyser

  @doc """
  Returns the findings `rule` produces for `source`, in the order the
  analyser reports them. `opts` go to the analyser, such as
  `:source_path` for a rule that reads the file's location.
  """
  @spec for_rule(String.t(), atom(), keyword()) :: [map()]
  def for_rule(source, rule, opts \\ []) do
    source
    |> Analyser.analyse_source(opts)
    |> Enum.filter(&(&1.rule == rule))
  end
end
