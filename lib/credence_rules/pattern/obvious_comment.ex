defmodule CredenceRules.Pattern.ObviousComment do
  @moduledoc """
  Comment rule: flags short verb-then-article comments that restate the
  next line of code with no technical detail.

  Conservatively defined: only short comments (≤ 60 chars) that begin
  with `<Verb> the/a/an …` and contain no digits, no perf vocabulary,
  no WHY-words. The intent is to catch noise like:

      # Fetch the user
      user = Repo.get(User, id)

      # Create the changeset
      changeset = User.changeset(user, attrs)

  A comment that only spells out the name of the function called under
  it is reported too, with or without an article:

      # Generate embeddings
      result = generate_embeddings(file)

  Comments that genuinely explain HOW or WHY are not flagged:

      # Fetch the connection from the pool, blocking up to 5s   (has digit + "blocking")
      conn = ConnectionPool.checkout!(pool, timeout: 5_000)

      # Create the changeset because validation runs in the controller
      changeset = build(...)

  ## Detection

  A comment is reported in two cases.

  **Verb-then-article comment.** All of:

  1. Comment body starts with a verb from the closed list
     (`Fetch`, `Get`, `Create`, `Build`, `Update`, …) followed by
     `the` / `a` / `an`.
  2. Body length < 60 chars.
  3. No digits (`0..9`) in body.
  4. No technical-detail vocabulary: a reason or constraint
     (`timeout`, `blocking`, `because`, `since`, `so`, `required`,
     `N+1`, `concurrent`, `idempotent`, `workaround`, …), a word that
     relates the step to another one (`different`, `another`, `again`,
     `instead`, `first time`, `now that`), or a parenthesised aside.
  5. Not a keeper keyword (TODO/FIXME/…) or tool pragma.
  6. No comment on the line before or after. The first line of a
     multi-line comment reads like a label, and the lines after it
     carry the detail.
  7. Not inside a `\"""...\"""` heredoc — `#` characters inside a
     `@doc`/`@moduledoc`/`@typedoc` example block are documentation
     labels for readers, not source comments.
  8. For a comment on its own line, the next line does not show that
     the comment says more than the code:
     - the next line is blank: the comment heads a block of code;
     - the comment names a module (`TeamClient`, `MyApp.Repo`) that
       the next line does not mention;
     - the next line calls a function named for another kind of
       action than the comment's verb (`# Create a new session` above
       `get_session_id(pid)`): the comment states an effect the call
       does not show.

  **Comment that spells out the call below it.** A comment on its own
  line whose words, without articles, are the name of a function called
  on the next line: `# Generate embeddings` above
  `generate_embeddings(file)`, `# Authorize the device` above
  `authorize_device(code)`. Conditions 3, 5, 6 and 7 apply.

  Ported from
  [`ExSlop.Check.Readability.ObviousComment`](https://hex.pm/packages/ex_slop).
  """

  use CredenceRules.Rule

  @do_not "Do not reword the comment (lowercase verb, synonym, dropped article, padding): it still restates the next line."

  # Each row is one kind of action.
  @verb_kinds [
    ~w(fetch get load read receive extract),
    ~w(create build define initialize insert add),
    ~w(update set assign store save write apply),
    ~w(delete remove close),
    ~w(check validate verify ensure),
    ~w(parse convert format transform normalize encode decode render),
    ~w(calculate compute process handle),
    ~w(send return open)
  ]

  @obvious_verbs Enum.flat_map(@verb_kinds, fn kind -> Enum.map(kind, &String.capitalize/1) end)

  @articles ~w(the a an)

  # Words a comment can drop and still name the same function.
  @filler ~w(the a an all each every this that)

  @keeper_keywords ~w(TODO FIXME HACK NOTE SAFETY WARN BUG XXX PERF)

  @tool_keywords ~w(credo: dialyzer: sobelow: coveralls noinspection elixir-ls ExUnit)

  @technical_indicators ~w(
    timeout blocking because since avoid prevent concurrent async idempotent
    otherwise necessary compat bootstrap workaround cannot
  ) ++
                          [
                            "due to",
                            "N+1",
                            "(",
                            " so ",
                            "required",
                            "needed",
                            "different",
                            "another",
                            "again",
                            "instead",
                            "first time",
                            "now that",
                            "in order",
                            "by hand",
                            "can't",
                            "shouldn't",
                            "must not",
                            "not supported"
                          ]

  @max_length 60

  @impl true
  def priority, do: 300

  @impl true
  def check(_ast, opts) do
    source = Keyword.get(opts, :source, "")
    lines = source |> String.split("\n") |> List.to_tuple()

    source
    |> CredenceRules.CommentScan.extract()
    |> one_line_comments()
    |> Enum.filter(&reportable?(&1.body, next_line(lines, &1.line)))
    |> Enum.map(&build_issue(&1.line, &1.body))
  end

  # The comments with no other comment directly above or below.
  defp one_line_comments(comments) do
    comment_lines = MapSet.new(comments, & &1.line)

    Enum.reject(comments, fn %{line: line_no} ->
      MapSet.member?(comment_lines, line_no - 1) or MapSet.member?(comment_lines, line_no + 1)
    end)
  end

  # The trimmed line after a comment that has a line to itself: `""`
  # for a blank line, `nil` at the end of the file. `:trailing` for a
  # comment that follows code on its line.
  defp next_line(lines, line_no) do
    if own_line?(lines, line_no) do
      if line_no < tuple_size(lines), do: lines |> elem(line_no) |> String.trim()
    else
      :trailing
    end
  end

  defp own_line?(lines, line_no) do
    line_no <= tuple_size(lines) and
      lines |> elem(line_no - 1) |> String.trim_leading() |> String.starts_with?("#")
  end

  defp reportable?(body, :trailing), do: obvious?(body)
  defp reportable?(body, nil), do: obvious?(body)

  defp reportable?(body, next) do
    spells_out_call?(body, next) or (obvious?(body) and not says_more?(body, next))
  end

  # The comment's words are the name of a function the next line calls.
  defp spells_out_call?(body, next) do
    words = body |> String.trim_trailing(".") |> String.downcase() |> String.split(" ", trim: true)
    name = words |> Enum.reject(&(&1 in @filler)) |> Enum.join("_")

    match?([_, _ | _], words) and Enum.all?(words, &String.match?(&1, ~r/^[a-z]+$/)) and
      String.contains?(name, "_") and not keeper_keyword?(body) and not tool_directive?(body) and
      name in called_names(next)
  end

  defp called_names(line) do
    ~r/(?<![A-Za-z0-9_:@])([a-z_][a-z0-9_]*)[!?]?\(/
    |> Regex.scan(line, capture: :all_but_first)
    |> List.flatten()
  end

  defp says_more?(_body, ""), do: true
  defp says_more?(body, next), do: names_absent_module?(body, next) or another_action?(body, next)

  # A module name in the comment: a dotted alias, or one capitalised
  # word with an inner capital after a lowercase letter.
  defp names_absent_module?(body, next) do
    squashed = squash(next)

    ~r/\b[A-Z][A-Za-z0-9]*(?:\.[A-Z][A-Za-z0-9]*)+|\b[A-Z][a-z0-9]+[A-Z][A-Za-z0-9]*/
    |> Regex.scan(body)
    |> List.flatten()
    |> Enum.any?(&(not String.contains?(squashed, squash(&1))))
  end

  # Lowercase letters and digits only, so `TeamClient` matches `team_client`.
  defp squash(text), do: text |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "")

  # The next line calls a function named for a verb of another kind
  # than the comment's verb, and none of the comment's kind.
  defp another_action?(body, next) do
    [verb | _] = String.split(body, " ", parts: 2)
    kind = Enum.find(@verb_kinds, [], &(String.downcase(verb) in &1))

    verbs =
      next
      |> called_names()
      |> Enum.flat_map(&String.split(&1, "_", trim: true))
      |> Enum.filter(&(String.capitalize(&1) in @obvious_verbs))

    verbs != [] and not Enum.any?(verbs, &(&1 in kind))
  end

  defp obvious?(body) do
    with true <- String.length(body) < @max_length,
         true <- verb_then_article?(body),
         false <- has_digit?(body),
         false <- technical?(body),
         false <- keeper_keyword?(body),
         false <- tool_directive?(body) do
      true
    else
      _ -> false
    end
  end

  defp verb_then_article?(body) do
    case String.split(body, " ", parts: 3) do
      [verb, article | _] -> verb in @obvious_verbs and article in @articles
      _ -> false
    end
  end

  defp has_digit?(body), do: String.match?(body, ~r/[0-9]/)

  defp technical?(body) do
    Enum.any?(@technical_indicators, &String.contains?(body, &1))
  end

  defp keeper_keyword?(body), do: Enum.any?(@keeper_keywords, &String.contains?(body, &1))
  defp tool_directive?(body), do: Enum.any?(@tool_keywords, &String.contains?(body, &1))

  defp build_issue(line_no, body) do
    %Issue{
      rule: :obvious_comment,
      message:
        "Obvious comment restates what the next line does (no technical detail). " <>
          "Delete it, or rewrite to explain WHY. Line: # #{body}",
      meta: %{line: line_no}
    }
  end
end
