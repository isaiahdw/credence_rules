defmodule CredenceRules.LiveViewModule do
  @moduledoc """
  Shared Phoenix LiveView module and loader-call detection for the
  LiveView data-access rules (`liveview_query_in_mount`,
  `liveview_db_calls_outside_mount`).

  A module is a LiveView module when one of its top-level statements is

  - `use <Alias>` or `use <Alias>, <opts>` where the alias ends in
    `LiveView` or `LiveComponent` — `use Phoenix.LiveView`; or
  - `use <Alias>, :live_view` / `use <Alias>, :live_component` — the
    Phoenix web-module form, `use MyAppWeb, :live_view`.

  A loader is a module that reaches a database or another service.
  Both rules take the loader names from the `:loader_modules` option,
  a list of single alias segments as strings (`"Repo"`), with a
  default list of common database, HTTP client and job queue modules.
  """

  alias CredenceRules.AstKeyword

  @default_loaders ~w(Repo HTTPoison Req Finch Tesla Oban)

  @typedoc """
  One `def` / `defp` clause written directly in a module body, bodiless
  function heads excluded. `arity` counts the parameters in the head,
  `meta` is the metadata of the `def` node, and `body` is the `do` body.
  """
  @type clause :: %{
          kind: :def | :defp,
          name: atom(),
          arity: non_neg_integer(),
          meta: keyword(),
          body: Macro.t()
        }

  @doc """
  Calls `scan` with the top-level function clauses of each LiveView
  module in `ast` and the loader names configured in the rule `opts`,
  and concatenates the results in source order of the modules.
  """
  @spec scan(Macro.t(), keyword(), ([clause()], [String.t()] -> [result])) :: [result]
        when result: term()
  def scan(ast, opts, scan) do
    loaders = Keyword.get(opts, :loader_modules, @default_loaders)

    ast
    |> module_statements()
    |> Enum.flat_map(fn statements ->
      statements |> Enum.flat_map(&clause/1) |> scan.(loaders)
    end)
  end

  defp clause({kind, meta, [head, kw]}) when kind in [:def, :defp] and is_list(kw) do
    case name_and_arity(head) do
      {name, arity} ->
        [%{kind: kind, name: name, arity: arity, meta: meta, body: AstKeyword.get(kw, :do)}]

      :error ->
        []
    end
  end

  defp clause(_statement), do: []

  defp name_and_arity({:when, _, [inner, _guard]}), do: name_and_arity(inner)

  defp name_and_arity({name, _meta, params}) when is_atom(name) and is_list(params),
    do: {name, length(params)}

  # A def written without parentheses has `nil` in place of its params.
  defp name_and_arity({name, _meta, nil}) when is_atom(name), do: {name, 0}
  defp name_and_arity(_head), do: :error

  @doc """
  True if any segment of the alias `segments` is one of `loaders`:
  `[:MyApp, :Repo]` matches `"Repo"`.
  """
  @spec loader_alias?([atom()], [String.t()]) :: boolean()
  def loader_alias?(segments, loaders) do
    Enum.any?(segments, &(Atom.to_string(&1) in loaders))
  end

  defp module_statements(ast) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _meta, [_alias, kw]} = node, acc when is_list(kw) ->
          statements = kw |> AstKeyword.get(:do) |> statements()

          if Enum.any?(statements, &live_view_use?/1),
            do: {node, [statements | acc]},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(found)
  end

  defp statements(nil), do: []
  defp statements({:__block__, _, list}), do: list
  defp statements(single), do: [single]

  defp live_view_use?({:use, _, [{:__aliases__, _, segs}]}), do: live_alias?(segs)

  defp live_view_use?({:use, _, [{:__aliases__, _, segs}, opt]}),
    do: live_alias?(segs) or live_atom?(opt)

  defp live_view_use?(_), do: false

  defp live_alias?(segs), do: List.last(segs) in [:LiveView, :LiveComponent]

  defp live_atom?(:live_view), do: true
  defp live_atom?(:live_component), do: true
  defp live_atom?({:__block__, _, [atom]}), do: live_atom?(atom)
  defp live_atom?(_), do: false
end
