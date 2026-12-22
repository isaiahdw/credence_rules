defmodule CredenceRules.AstMatch do
  @moduledoc """
  Pattern-string matching for rules, backed by `ExAST`.

  A pattern is Elixir source: `"Path.expand(path, __DIR__)"`. Named
  variables capture the node they match, `_` matches anything, `...`
  matches any run of arguments or statements, and a piped call matches
  its nested form, so one pattern covers `x |> Path.expand(__DIR__)`
  and `Path.expand(x, __DIR__)`.

      AstMatch.find(ast, "Path.expand(path, __DIR__)", inside: "def _ do ... end")
      #=> [%{line: 4, captures: %{path: "../priv/data.csv"}, node: {...}}]

  Captured literals come back as plain terms, whether `ast` is a plain
  AST or a Sourceror one.
  """

  @type match :: %{line: pos_integer() | nil, captures: map(), node: Macro.t()}
  @type labelled_match :: %{
          pattern: term(),
          line: pos_integer() | nil,
          captures: map(),
          node: Macro.t()
        }

  @doc """
  Returns every node in `ast` matching `pattern`, in source order.

  Options:

    * `:inside` — a pattern, or list of patterns; keep only matches
      nested in a node matching one of them.
  """
  @spec find(Macro.t(), String.t(), keyword()) :: [match()]
  def find(ast, pattern, opts \\ []) do
    opts
    |> Keyword.get(:inside)
    |> List.wrap()
    |> case do
      [] -> search(ast, pattern, [])
      scopes -> Enum.flat_map(scopes, &search(ast, pattern, inside: &1))
    end
    |> Enum.uniq_by(&{&1.line, &1.node})
    |> Enum.sort_by(& &1.line)
  end

  @doc """
  Returns every node in `ast` matching any of `patterns`, a map of
  label to pattern. Each match carries the label of the pattern it
  matched under `:pattern`.

      AstMatch.find_many(ast, %{"File.read!/1" => "File.read!(path)"})
      #=> [%{pattern: "File.read!/1", line: 2, captures: %{path: "a.txt"}, node: {...}}]
  """
  @spec find_many(Macro.t(), %{optional(term()) => String.t()}) :: [labelled_match()]
  def find_many(ast, patterns) do
    ast
    |> ExAST.Patcher.find_many(patterns)
    |> Enum.map(&%{pattern: &1.pattern, line: line(&1.node), captures: &1.captures, node: &1.node})
  end

  defp search(ast, pattern, opts) do
    ast
    |> ExAST.Patcher.find_all(pattern, opts)
    |> Enum.map(&%{line: line(&1.node), captures: &1.captures, node: &1.node})
  end

  defp line({_form, meta, _args}) when is_list(meta), do: Keyword.get(meta, :line)
  defp line(_), do: nil
end
