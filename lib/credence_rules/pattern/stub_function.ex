defmodule CredenceRules.Pattern.StubFunction do
  @moduledoc """
  Completeness rule: a function that only raises "not implemented", or
  only returns a placeholder value under a TODO comment, is unwritten.

  A stub lets its callers compile and, when it returns `:ok` or
  `{:ok, []}`, lets them run: the feature looks finished to everything
  except the user who needs it.

  ## Bad

      def export(report) do
        raise "not implemented"
      end

      # TODO: implement
      def sync(_account), do: :ok

      def permissions(_user) do
        # placeholder
        {:ok, []}
      end

  ## Good

      def export(report), do: Exporter.run(report)

      @impl true
      def terminate(_reason, _state), do: :ok

  ## Detection

  A `def` or `defp` clause with a `do` block only, whose whole body is
  either:

  - `raise "..."` or `raise RuntimeError, "..."` (also `message: "..."`)
    where the message contains `not implemented`, `not yet implemented`,
    `unimplemented` or `TODO`; or
  - `:ok`, `nil`, `[]`, `%{}` or an `:ok` tuple of such literals, with a
    marker comment in the comment block directly above the `def` line,
    on the `def` line, or inside the body. A marker is `TODO`, `FIXME`,
    `placeholder`, `stub`, `not implemented`, `unimplemented`, `to be
    implemented` or `implement this|me|later|here`.

  ## Not flagged

  - A literal body with no marker comment: callbacks such as
    `terminate/2` or `handle_info/2` return `:ok` by design.
  - A `raise` with another exception module, an interpolated message,
    or a message that names an unsupported case in other words.
  - A body with any other expression next to the `raise` or the literal.
  - A marker comment separated from the `def` by a blank line or an
    attribute.
  - Files under a `test` directory, where stubs are test doubles.
  - A `raise` in a `defimpl ..., for: Any` block: the fallback of a
    derivable protocol raises for structs that do not derive it.
  - A `TODO` or `FIXME` comment that schedules a removal (`TODO: Remove
    when all customers are migrated`): the function is written and
    marked for deletion.
  """

  use CredenceRules.Rule

  @supersedes [:raise_without_module]

  alias CredenceRules.{AstKeyword, CommentScan, FunctionDef, LiteralValue, TestPath}

  @severity :medium
  @confidence :medium

  @hint """
  Write the function. If the work is deferred, remove the function and
  its callers until it exists, or return `{:error, :not_implemented}` so
  callers handle the gap.
  """

  @carve_outs [
    "A default callback of a behaviour whose implementations are required to override it",
    "A protocol implementation of an operation the data type never supports, where `raise` is the permanent outcome"
  ]

  @do_not "Do not delete the marker comment, reword the message, or raise another exception module: the function is still unwritten."

  @unwritten_message ~r/\bnot (?:yet )?implemented\b|\bunimplemented\b|\bTODO\b/i

  @marker ~r/\b(?:TODO|FIXME|placeholder|stub|stubbed|unimplemented)\b|\bnot (?:yet )?implemented\b|\bto be implemented\b|\bimplement (?:this|me|later|here)\b/i

  @removal_note ~r/\b(?:TODO|FIXME)\b:?\s+(?:remove|delete|drop)\b/i

  @impl true
  def priority, do: 435

  @impl true
  def check(ast, opts) do
    if TestPath.test_file?(opts) do
      []
    else
      source = Keyword.get(opts, :source, "")
      fallback_lines = any_fallback_lines(ast)

      for %{blocks: [do: body]} = clause <- FunctionDef.clauses(ast),
          reason = stub_reason(body, clause, source, fallback_lines),
          do: build_issue(clause, reason)
    end
  end

  defp stub_reason(body, %{meta: meta}, source, fallback_lines) do
    line = Keyword.get(meta, :line)

    cond do
      unwritten_raise?(body) and not MapSet.member?(fallback_lines, line) ->
        "only raises a \"not implemented\" error"

      placeholder?(body) and marked?(line, source) ->
        marked_reason(body)

      true ->
        nil
    end
  end

  # The lines of the function clauses inside `defimpl ..., for: Any`.
  defp any_fallback_lines(ast) do
    {_ast, lines} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:defimpl, _meta, [_protocol | opts]} = node, acc ->
          if any_impl?(opts),
            do: {node, node |> FunctionDef.clauses() |> clause_lines() |> MapSet.union(acc)},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    lines
  end

  defp any_impl?(opts) do
    Enum.any?(opts, fn kw ->
      is_list(kw) and match?({:__aliases__, _, [:Any]}, AstKeyword.get(kw, :for))
    end)
  end

  defp clause_lines(clauses), do: MapSet.new(clauses, &Keyword.get(&1.meta, :line))

  defp marked_reason(body),
    do: "only returns `#{Macro.to_string(body)}` and is marked unfinished by a comment"

  defp unwritten_raise?({:raise, _, [message]}), do: unwritten_message?(message)

  defp unwritten_raise?({:raise, _, [{:__aliases__, _, [:RuntimeError]}, message]}),
    do: unwritten_message?(message)

  defp unwritten_raise?(_body), do: false

  defp unwritten_message?(message) when is_binary(message),
    do: Regex.match?(@unwritten_message, message)

  defp unwritten_message?([{:message, message}]), do: unwritten_message?(message)
  defp unwritten_message?(_message), do: false

  defp placeholder?(body),
    do: body in [:ok, nil] or LiteralValue.empty_collection?(body) or LiteralValue.ok_tuple?(body)

  defp marked?(nil, _source), do: false

  defp marked?(def_line, source) do
    comments = Map.new(CommentScan.extract(source), &{&1.line, &1.body})
    lines = source |> String.split("\n") |> List.to_tuple()

    (lines_above(def_line, lines) ++ lines_within(def_line, lines, comments))
    |> Enum.any?(&marker?(Map.get(comments, &1, "")))
  end

  defp marker?(comment),
    do: Regex.match?(@marker, comment) and not Regex.match?(@removal_note, comment)

  # The comment-only lines that end on the line before the `def`.
  defp lines_above(def_line, lines) do
    (def_line - 1)..1//-1
    |> Enum.take_while(&String.starts_with?(text(lines, &1), "#"))
  end

  # The `def` line, and for a `do ... end` body the lines down to its
  # `end`. The body is a single literal, so the first line that holds
  # only `end` closes it.
  defp lines_within(def_line, lines, comments) do
    head = lines |> text(def_line) |> without_comment(Map.get(comments, def_line))

    if String.ends_with?(head, " do") do
      last = tuple_size(lines)
      body = Enum.take_while((def_line + 1)..last//1, &(text(lines, &1) != "end"))
      [def_line | body]
    else
      [def_line]
    end
  end

  defp text(lines, line) when line >= 1 and line <= tuple_size(lines),
    do: lines |> elem(line - 1) |> String.trim()

  defp text(_lines, _line), do: ""

  defp without_comment(text, nil), do: text

  defp without_comment(text, comment),
    do:
      text
      |> String.trim_trailing()
      |> String.trim_trailing(comment)
      |> String.trim_trailing("#")
      |> String.trim_trailing()

  defp build_issue(%{kind: kind, name: name, meta: meta}, reason) do
    %Issue{
      rule: :stub_function,
      message:
        "`#{kind} #{name}` #{reason}: the function is a stub. Write it, or make " <>
          "the gap visible to callers with `{:error, :not_implemented}`.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
