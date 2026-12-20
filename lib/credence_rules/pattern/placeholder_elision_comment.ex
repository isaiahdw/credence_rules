defmodule CredenceRules.Pattern.PlaceholderElisionComment do
  @moduledoc """
  Comment rule: a comment must not stand in for code that was left out.

  `# ... rest of the code` is what remains when a file is written from
  a summary of itself: the functions the comment refers to are not in
  the file. The module compiles, and the missing behaviour shows up at
  the first call.

  ## Bad

      def handle_event("save", params, socket) do
        # ... existing code ...
      end

      # rest of implementation here

      # (same as before)

      # remaining clauses omitted for brevity

  ## Good

      def handle_event("save", params, socket) do
        {:noreply, save(socket, params)}
      end

  ## Detection

  The rule reads the source comments and flags one whose text, ignoring
  case, surrounding `...` and parentheses, is one of these phrases:

  - `rest of [the] <code>`, optionally followed by `here`, `goes here`,
    `unchanged`, `remains [the same]`, `as before`, `omitted`,
    `continues` or `...`;
  - `existing|previous|remaining|other|original <code>`, optionally
    followed by `unchanged`, `remains [unchanged]`, `stays the same`,
    `as before`, `here`, `goes here` or `omitted`;
  - `same as before`;
  - anything containing `omitted|elided|truncated|removed for brevity`.

  `<code>` is one of `code`, `implementation`, `logic`, `function(s)`,
  `method(s)`, `clause(s)`, `module`, `file`, `test(s)`, `fields`,
  `handlers` or `callbacks`.

  ## Not flagged

  - A sentence that uses the same words to say something: `# The rest of
    the code path assumes a sorted list`, `# existing code paths rely on
    this`.
  - `...` in a comment that is not one of the phrases, such as
    `# => [1, 2, ...]`.
  - `# TODO: implement` and other work markers, which
    `no_todo_or_roadmap_comment` and `stub_function` report.
  - Text inside strings and docs.
  """

  use CredenceRules.Rule

  alias CredenceRules.CommentScan

  @severity :high
  @confidence :medium

  @hint """
  Write the code the comment refers to, or delete the comment if nothing
  is missing.
  """

  @carve_outs [
    "The comment sits in an example that is meant to be abridged, such as a snippet kept as a fixture"
  ]

  @do_not "Do not reword the comment (`# unchanged below`, `# etc.`): the code it stands for is still left out."

  @code "(?:code|implementation|logic|functions?|methods?|clauses?|module|file|tests?|fields|handlers|callbacks)"

  @phrases [
    ~r/^rest of (?:the |this |your )?#{@code}(?: (?:here|goes here|unchanged|remains(?: the same| unchanged)?|as before|omitted|continues))?$/i,
    ~r/^(?:existing|previous|remaining|other|original) #{@code}(?: (?:unchanged|remains(?: unchanged| the same)?|stays the same|as before|here|goes here|omitted))?$/i,
    ~r/^same as before$/i,
    ~r/\b(?:omitted|elided|truncated|removed) for brevity\b/i
  ]

  @impl true
  def priority, do: 705

  @impl true
  def check(_ast, opts) do
    opts
    |> Keyword.get(:source, "")
    |> CommentScan.extract()
    |> Enum.filter(&elision?(&1.body))
    |> Enum.map(&build_issue/1)
  end

  defp elision?(body) do
    phrase = strip_decoration(body)
    Enum.any?(@phrases, &Regex.match?(&1, phrase))
  end

  # Drops the dots, ellipsis characters, parentheses, brackets and
  # spaces around the comment text.
  defp strip_decoration(body) do
    body
    |> String.replace(~r/^[\s.…(\[]+|[\s.…)\]]+$/u, "")
    |> String.replace(~r/\s+/, " ")
  end

  defp build_issue(%{line: line, body: body}) do
    %Issue{
      rule: :placeholder_elision_comment,
      message:
        "Comment stands in for code that is not in the file. Write the code it " <>
          "refers to, or delete the comment. Line: # #{body}",
      meta: %{line: line}
    }
  end
end
