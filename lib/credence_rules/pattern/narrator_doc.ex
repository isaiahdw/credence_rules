# credence-file:repeated_subtree_in_module — this module is an AST pattern
#   matcher whose check/2 + Macro.prewalk + build_issue shape is the Rule
#   contract itself, so the structural duplication is inherent to the form
#   rather than a smell
defmodule CredenceRules.Pattern.NarratorDoc do
  @moduledoc """
  Doc rule: flags `@moduledoc` / `@doc` strings whose first line is the
  shape *"This <noun> <verb> …"* — narrator docs that restate the name.

  The module name already says it's a module; the function name already
  says it's a function. Docs should add information the name doesn't —
  constraints, return contracts, side effects, examples, the WHY.

  ## Bad

      @moduledoc \"""
      This module provides functionality for handling user authentication.
      \"""
      defmodule MyApp.Auth do

      @doc \"""
      This function creates a new user.
      \"""
      def create_user(attrs)

  ## Good

      @moduledoc \"""
      Wraps Bcrypt and session token generation.
      Rate-limits login attempts per IP via a sliding window.
      \"""

      @doc \"""
      Passwords must be at least 12 characters. Returns
      `{:error, :weak_password}` for common dictionary words.
      \"""

  ## Detection

  The first line of the docstring reads, case-insensitively, as:

  1. `This` or `The`,
  2. at most two more words (`The user schema …`),
  3. one of the nouns `module`, `function`, `struct`, `schema`, `plug`,
     `controller`, `view`, `component`, `channel`, `socket`, `endpoint`,
     `router`, `context`, `worker`, `server`, `supervisor`, `task`,
     `behaviour`, `macro`, `live view`,
  4. optionally `also`, `just`, `simply` or `basically`,
  5. one of the verbs `provides`, `handles`, `manages`, `implements`,
     `represents`, `holds`, `stores`, `wraps`, `encapsulates`,
     `exposes`, `creates`, `returns`, `builds`, `computes`, `generates`,
     `parses`, `validates`, `converts`, `formats` (or the bare form:
     `provide`, …), `is responsible for`, `is used to`, `is used for`,
     `serves as`, `acts as`.

  The noun and the verb are whole words in that order: "The LiveView
  side of `MyApp.Plugs.ValidateParams`" names a plug and contains
  "validate", and is not a narrator doc.

  `@doc false` is skipped (it's a deliberate hide, not narration).

  Ported from
  [`ExSlop.Check.Readability.NarratorDoc`](https://hex.pm/packages/ex_slop).
  """

  use CredenceRules.Rule

  @do_not "Do not swap the verb for a synonym (`offers`, `contains`) or push the sentence below a heading: the doc still restates the name."

  @nouns ~w(
    module function struct schema plug controller view component
    channel socket endpoint router context worker server supervisor
    task behaviour macro
  ) ++ ["live view"]

  @verbs ~w(
    provides provide handles handle manages manage implements implement
    represents represent holds hold stores store wraps wrap encapsulates
    encapsulate exposes expose creates create returns return builds build
    computes compute generates generate parses parse validates validate
    converts convert formats format
  ) ++
           [
             "is responsible for",
             "is used to",
             "is used for",
             "serves as",
             "serve as",
             "acts as",
             "act as"
           ]

  @impl true
  def priority, do: 300

  @impl true
  def check(ast, _opts) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {:@, _, [{:moduledoc, meta, [docstring]}]} = node, acc when is_binary(docstring) ->
          if narrator?(docstring),
            do: {node, [build_issue(meta, :moduledoc, docstring) | acc]},
            else: {node, acc}

        {:@, _, [{:doc, meta, [docstring]}]} = node, acc when is_binary(docstring) ->
          if narrator?(docstring),
            do: {node, [build_issue(meta, :doc, docstring) | acc]},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  defp narrator?(docstring), do: narration(docstring) != nil

  # The `[opener, noun, verb]` of a narrator first line, or nil.
  defp narration(docstring) do
    first_line =
      docstring
      |> String.trim_leading()
      |> String.split("\n", parts: 2)
      |> hd()

    case Regex.run(pattern(), first_line) do
      [_all, opener, noun, verb] -> [opener, noun, verb]
      nil -> nil
    end
  end

  defp pattern do
    nouns = Enum.map_join(@nouns, "|", &Regex.escape/1)
    verbs = @verbs |> Enum.sort_by(&(-String.length(&1))) |> Enum.map_join("|", &Regex.escape/1)

    Regex.compile!(
      "^(this|the)\\s+(?:[\\w-]+\\s+){0,2}?(#{nouns})\\s+(?:(?:also|just|simply|basically)\\s+)?(#{verbs})\\b",
      "i"
    )
  end

  defp build_issue(meta, tag, docstring) do
    snippet =
      docstring
      |> String.trim_leading()
      |> String.split("\n", parts: 2)
      |> hd()
      |> String.slice(0, 80)

    %Issue{
      rule: :narrator_doc,
      message:
        ~s(`@#{tag}` opens with "#{opening(docstring)} …" — restates the name. Document ) <>
          "constraints / return contract / WHY instead, or remove the doc. First line: " <>
          "#{snippet}",
      meta: %{line: Keyword.get(meta, :line), tag: tag}
    }
  end

  defp opening(docstring) do
    [opener, noun, verb] = narration(docstring)
    "#{opener} <#{String.downcase(noun)}> <#{String.downcase(verb)}>"
  end
end
