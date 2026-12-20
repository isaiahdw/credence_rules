defmodule CredenceRules.CrossFile.ModuleSource do
  @moduledoc """
  Per-module source metrics for the cross-file coupling rules, keyed by
  the same dotted module-name strings `ModuleGraph` uses.

  The graph knows a module's fan-in / fan-out; these rules also want to
  know how *big* the module is — a high-fan-in vocabulary type and a
  high-fan-in god-module look identical in the graph but differ on the
  page. One place computes that from the source AST.
  """

  alias CredenceRules.AstKeyword
  alias CredenceRules.TestPath
  alias CredenceRules.CrossFile.ModuleGraph

  @schema_macros [:schema, :typed_schema]
  @embedded_schema_macros [:embedded_schema, :typed_embedded_schema]
  @web_kinds [:controller, :live_view, :live_component, :html, :view, :channel]
  @entry_point_roots [:Phoenix, :Plug, :ExUnit, :ExMachina, :Oban, :Broadway, :Quantum]

  @doc """
  Map of `module-name => approximate LOC` for every file's defining
  module. LOC is the line span of the module body (max line − min line
  across its metadata) — close enough to flag "tiny" vs "substantial"
  without the source text.
  """
  @spec loc_by_module([{Path.t(), Macro.t()}]) :: %{String.t() => non_neg_integer()}
  def loc_by_module(files) do
    Enum.reduce(files, %{}, fn {_path, ast}, acc ->
      case defining_module(ast) do
        {name, body} -> Map.put(acc, name, line_span(body))
        nil -> acc
      end
    end)
  end

  @doc """
  Map of `module-name => line of its defmodule` for every file's
  defining module, for anchoring a module-level finding.
  """
  @spec line_by_module([{Path.t(), Macro.t()}]) :: %{String.t() => pos_integer()}
  def line_by_module(files) do
    for {_path, ast} <- files,
        {name, line} <- List.wrap(defmodule_line(ast)),
        is_integer(line),
        into: %{},
        do: {name, line}
  end

  defp defmodule_line({:defmodule, meta, [alias_node, _kw]}) do
    case ModuleGraph.module_name(alias_node) do
      nil -> nil
      name -> {name, Keyword.get(meta, :line)}
    end
  end

  defp defmodule_line({:__block__, _, statements}), do: Enum.find_value(statements, &defmodule_line/1)
  defp defmodule_line(_), do: nil

  @doc """
  The first `defmodule` in a file as `{module_name_string, body_ast}`,
  or `nil`. Handles both bare-atom (`Code.string_to_quoted`) and
  Sourceror keyword shapes for the `do` block.
  """
  @spec defining_module(Macro.t()) :: {String.t(), Macro.t()} | nil
  def defining_module({:defmodule, _, [alias_node, kw]}) when is_list(kw) do
    case {ModuleGraph.module_name(alias_node), AstKeyword.get(kw, :do)} do
      {name, body} when is_binary(name) -> {name, body}
      _ -> nil
    end
  end

  def defining_module({:__block__, _, statements}) do
    Enum.find_value(statements, &defining_module/1)
  end

  def defining_module(_), do: nil

  @doc """
  True if `path` is test code: it has a `test` directory in it or names
  a `*_test.exs` file. False for `nil`.
  """
  @spec test_path?(Path.t() | nil) :: boolean()
  def test_path?(path) when is_binary(path), do: TestPath.test_file?(source_path: path)
  def test_path?(_path), do: false

  @doc """
  True if the module body declares an Ecto schema: `use Ecto.Schema`,
  or a `schema "table" do` / `embedded_schema do` block (which also
  covers a project macro that wraps `use Ecto.Schema`).
  """
  @spec ecto_schema?(Macro.t()) :: boolean()
  def ecto_schema?(body) do
    any_node?(body, fn
      {:use, _, [{:__aliases__, _, [:Ecto, :Schema]} | _]} -> true
      {name, _, [_source, kw]} when name in @schema_macros and is_list(kw) -> AstKeyword.has_key?(kw, :do)
      {name, _, [kw]} when name in @embedded_schema_macros and is_list(kw) -> AstKeyword.has_key?(kw, :do)
      _ -> false
    end)
  end

  @doc """
  True if the module body declares an ExUnit case template
  (`use ExUnit.CaseTemplate`).
  """
  @spec case_template?(Macro.t()) :: boolean()
  def case_template?(body) do
    any_node?(body, fn
      {:use, _, [{:__aliases__, _, [:ExUnit, :CaseTemplate]} | _]} -> true
      _ -> false
    end)
  end

  @doc """
  True if the module body marks a framework entry point, a module the
  framework calls and application code does not:

  - `use SomeWeb, :controller` and the other Phoenix web-module kinds
    (`:live_view`, `:live_component`, `:html`, `:view`, `:channel`),
    and any kind of a module whose name ends in `Web`
    (`use MyAppWeb, :public_view`),
  - `use Phoenix.*` (`Phoenix.Controller`, `Phoenix.LiveView`,
    `Phoenix.Component`, `Phoenix.Router`, `Phoenix.Endpoint`, …),
  - `use Plug.*` or `@behaviour Plug`,
  - `use ExUnit.Case` / `use ExUnit.CaseTemplate`,
  - `use ExMachina` / `use ExMachina.*` (a test-data factory),
  - `use Oban.Worker` and the other `use Oban.*` forms (a job the
    queue performs), `use Broadway` (a pipeline whose callbacks the
    producer drives), `use Quantum` (a cron scheduler).
  """
  @spec framework_entry_point?(Macro.t()) :: boolean()
  def framework_entry_point?(body) do
    any_node?(body, fn
      {:use, _, [{:__aliases__, _, [root | _] = segments} | args]} ->
        root in @entry_point_roots or web_kind?(args, web_module?(segments))

      {:@, _, [{:behaviour, _, [{:__aliases__, _, [:Plug]}]}]} ->
        true

      _ ->
        false
    end)
  end

  defp web_kind?([kind | _], web_module?) do
    kind = unwrap(kind)
    kind in @web_kinds or (web_module? and is_atom(kind))
  end

  defp web_kind?(_args, _web_module?), do: false

  defp web_module?(segments) do
    case List.last(segments) do
      last when is_atom(last) -> last |> Atom.to_string() |> String.ends_with?("Web")
      _ -> false
    end
  end

  defp unwrap({:__block__, _, [value]}), do: value
  defp unwrap(value), do: value

  defp any_node?(ast, pred) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        _node, true -> {[], true}
        node, false -> {node, pred.(node)}
      end)

    found?
  end

  @doc "Line span of an AST: `max(line) - min(line) + 1`, or 0 if unknown."
  @spec line_span(Macro.t()) :: non_neg_integer()
  def line_span(ast) do
    {_ast, lines} =
      Macro.prewalk(ast, [], fn
        {_form, meta, _args} = node, acc when is_list(meta) ->
          case Keyword.get(meta, :line) do
            nil -> {node, acc}
            line -> {node, [line | acc]}
          end

        node, acc ->
          {node, acc}
      end)

    case lines do
      [] -> 0
      lines -> Enum.max(lines) - Enum.min(lines) + 1
    end
  end
end
