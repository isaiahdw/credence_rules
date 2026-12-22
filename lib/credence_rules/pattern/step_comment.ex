defmodule CredenceRules.Pattern.StepComment do
  @moduledoc """
  Comment rule: flags `# Step N: …` bookkeeping inside a single function.

  When a function needs numbered steps in comments, the steps want to
  be functions. Extracting each step into a well-named function turns
  the sequence into a self-documenting pipeline:

  ## Bad

      def process(data) do
        # Step 1: Validate the input
        validated = validate(data)

        # Step 2: Transform the data
        transformed = transform(validated)

        # Step 3: Save to database
        save(transformed)
      end

  ## Good

      def process(data) do
        data
        |> validate()
        |> transform()
        |> save()
      end

  ## Detection

  A comment that starts with `Step`, `step` or `STEP` followed by a
  number: `# Step 1: …`, `# step 2 - …`, `# STEP 3`. Prose that merely
  begins with the word ("step and repeat until …") is not a step label.

  Test code is skipped — a file under a `test` directory or named
  `*_test.exs`. The numbered phases of an end-to-end test label a
  protocol flow and do not want to be separate functions.

  Ported from
  [`ExSlop.Check.Readability.StepComment`](https://hex.pm/packages/ex_slop).
  """

  use CredenceRules.Rule

  @do_not "Do not reword the marker to `# First:` or `# 1.`: the function still narrates numbered steps instead of naming them."

  alias CredenceRules.TestPath

  @step_label ~r/^(STEP|Step|step)\s+\d+\b/

  @impl true
  def priority, do: 300

  @impl true
  def check(_ast, opts) do
    if TestPath.test_file?(opts) do
      []
    else
      opts
      |> Keyword.get(:source, "")
      |> CredenceRules.CommentScan.extract()
      |> Enum.flat_map(fn %{line: line_no, body: body} ->
        if step_comment?(body), do: [build_issue(line_no, body)], else: []
      end)
    end
  end

  defp step_comment?(body), do: Regex.match?(@step_label, body)

  defp build_issue(line_no, body) do
    %Issue{
      rule: :step_comment,
      message:
        ~s("Step N:" comment — extract each step into a well-named function and let the ) <>
          "pipe sequence document the flow. Line: # #{body}",
      meta: %{line: line_no}
    }
  end
end
