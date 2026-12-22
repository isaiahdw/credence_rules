defmodule CredenceRules.CrossFile.HubModule do
  @moduledoc """
  Coupling rule: a module that's depended on by many other modules
  (high fan-in) becomes a bottleneck for change. Every update to the
  hub ripples through every dependent — adding a function, changing
  a typespec, or even renaming a struct field forces re-review across
  the whole web.

  Hubs aren't always wrong: shared types, behaviour modules, and
  central configuration legitimately have high fan-in by design.
  The hazard is when application logic accumulates in a hub, because
  then the application logic carries the same blast radius as the
  shared contract.

  ## Detection

  Per module, count incoming dependencies (project-local modules
  that reference it via alias / call / struct / typespec). Flag
  modules with fan-in ≥ `:max_fan_in` (default 15) **unless** the
  module is tiny — ≤ `:max_vocab_loc` lines (default 60).

  A small module can't be accumulating application logic, which is the
  actual hazard. A high-fan-in *tiny* module is a stable vocabulary
  type (`NodeId`, `Version`, a status enum) whose wide reach is by
  design — so it's auto-exempt rather than needing an `:exclude_modules`
  entry.

  Modules that are hubs by design are exempt:

  - Ecto schemas — `use Ecto.Schema`, or a `schema "table" do` /
    `embedded_schema do` block (which covers a project macro wrapping
    `use Ecto.Schema`). Every context that touches the table names
    the schema.
  - Plain data types — a module with a top-level `defstruct` that is
    not a process owner (`use GenServer` and the like). Its functions
    operate on the struct every dependent passes around.
  - ExUnit case templates (`use ExUnit.CaseTemplate`) and any module
    in a file under a `test` directory — their dependents are tests.
  - Phoenix endpoints and routers (`use Phoenix.Endpoint`,
    `use Phoenix.Router`) — route helpers and tests name them.
  - Leaf modules — a module that depends on at most `:max_leaf_fan_out`
    (default 1) other project modules, not counting endpoints and
    routers. String, time and path helpers, UI primitives and shared
    definitions sit at the bottom of the graph: they orchestrate
    nothing in the application.
  - Modules that define no functions — shared declarations only.
  - Configuration modules — more than half of the public function
    clauses read `Application` or `System` environment.

  Stdlib / third-party deps are excluded — `Enum`, `Phoenix.Component`,
  and friends can't be flagged because they aren't in the project's
  scanned files.

  ## Carve-outs

  Some modules are intentionally hubs — a project's `Rule`
  behaviour module, a shared `Types` module, a `Config` entry
  point. Pass them in via `:exclude_modules` so they don't fire:

      config :credence_rules,
        rule_opts: %{
          hub_module: [exclude_modules: [MyApp.Types, MyApp.Behaviours.Rule]]
        }

  ## Why advisory

  High fan-in is a smell, not a defect. A shared `types.ex` or a
  behaviour module is *supposed* to have wide reach. Treat findings
  as "does this module deserve its blast radius?" — not a hard cap.
  Pair with the baseline gate if you want CI to fail only on new
  hubs.
  """

  @behaviour CredenceRules.CrossFile.Rule

  alias CredenceRules.CrossFile.{GraphSource, ModuleGraph, ModuleSource}
  alias CredenceRules.OtpModule
  alias Credence.Issue

  @default_max_fan_in 15
  @default_max_vocab_loc 60
  @default_max_leaf_fan_out 1

  @env_modules [:Application, :System]
  @env_readers [:get_env, :fetch_env, :fetch_env!, :compile_env, :compile_env!]

  @doc false
  def do_not,
    do:
      "Do not put a thin pass-through facade in front of the module or have dependents call it dynamically: every change still ripples to the same callers."

  @impl true
  def check(files, opts) do
    max_fan_in = Keyword.get(opts, :max_fan_in, @default_max_fan_in)
    max_vocab_loc = Keyword.get(opts, :max_vocab_loc, @default_max_vocab_loc)
    max_leaf_fan_out = Keyword.get(opts, :max_leaf_fan_out, @default_max_leaf_fan_out)
    {files, graph, exclude} = GraphSource.scope(files, opts)
    loc = ModuleSource.loc_by_module(files)
    by_design = hubs_by_design(files)
    route_modules = route_modules(files)
    lines = ModuleSource.line_by_module(files)

    graph.modules
    |> Enum.reject(&MapSet.member?(exclude, &1))
    |> Enum.flat_map(fn module ->
      fan_in = ModuleGraph.fan_in(graph, module) |> length()

      cond do
        fan_in < max_fan_in -> []
        tiny_vocabulary?(module, loc, max_vocab_loc) -> []
        MapSet.member?(by_design, module) -> []
        leaf?(graph, module, route_modules, max_leaf_fan_out) -> []
        true -> [build_issue(module, graph, fan_in, max_fan_in, Map.get(lines, module))]
      end
    end)
    |> Enum.sort_by(& &1.meta.path)
  end

  # A small module can't be accumulating application logic — the actual
  # hazard a hub poses. A high-fan-in *tiny* module is a stable
  # vocabulary type (`NodeId`, `Version`) whose wide reach is by design,
  # so exempt it. Modules with no source AST (BEAM-only graph) aren't
  # known small and still fire.
  defp tiny_vocabulary?(module, loc, max_vocab_loc) do
    case Map.get(loc, module) do
      nil -> false
      lines -> lines <= max_vocab_loc
    end
  end

  # A module at the bottom of the graph orchestrates nothing in the
  # application. Endpoints and routers are named to build URLs, so a
  # reference to one is not a dependency on application logic.
  defp leaf?(graph, module, route_modules, max_leaf_fan_out) do
    dependencies = graph |> ModuleGraph.fan_out(module) |> Enum.reject(&MapSet.member?(route_modules, &1))

    length(dependencies) <= max_leaf_fan_out
  end

  defp route_modules(files) do
    for {_path, ast} <- files,
        {name, body} <- List.wrap(ModuleSource.defining_module(ast)),
        endpoint_or_router?(body),
        into: MapSet.new(),
        do: name
  end

  # Schemas, data types, case templates, test support, endpoints,
  # routers, declaration-only modules and configuration modules.
  defp hubs_by_design(files) do
    for {path, ast} <- files,
        {name, body} <- List.wrap(ModuleSource.defining_module(ast)),
        ModuleSource.test_path?(path) or ModuleSource.ecto_schema?(body) or
          ModuleSource.case_template?(body) or endpoint_or_router?(body) or
          by_design_body?(body),
        into: MapSet.new(),
        do: name
  end

  defp by_design_body?(body) do
    statements = statements(body)
    public = Enum.filter(statements, &match?({:def, _, _}, &1))

    data_type?(statements, body) or no_functions?(statements) or configuration?(public)
  end

  defp statements({:__block__, _, statements}) when is_list(statements), do: statements
  defp statements(statement), do: [statement]

  defp data_type?(statements, body) do
    Enum.any?(statements, &match?({:defstruct, _, _}, &1)) and not OtpModule.uses_genserver?(body)
  end

  defp no_functions?(statements) do
    not Enum.any?(statements, &match?({kind, _, _} when kind in [:def, :defp, :defdelegate], &1))
  end

  defp configuration?([]), do: false

  defp configuration?(public) do
    Enum.count(public, &reads_env?/1) * 2 > length(public)
  end

  defp reads_env?(ast) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        {{:., _, [{:__aliases__, _, [module]}, fun]}, _, _} = node, _acc
        when module in @env_modules and fun in @env_readers ->
          {node, true}

        node, acc ->
          {node, acc}
      end)

    found?
  end

  defp endpoint_or_router?(body) do
    {_ast, found?} =
      Macro.prewalk(body, false, fn
        {:use, _, [{:__aliases__, _, [:Phoenix, kind]} | _]} = node, _ when kind in [:Endpoint, :Router] ->
          {node, true}

        node, acc ->
          {node, acc}
      end)

    found?
  end

  defp build_issue(module, graph, fan_in, threshold, line) do
    path = Map.get(graph.module_to_file, module)

    %Issue{
      rule: :hub_module,
      message:
        "`#{module}` has fan-in #{fan_in} (threshold #{threshold}). #{fan_in} other " <>
          "modules depend on it — any change ripples through all of them. If " <>
          "this module holds shared types, behaviours, or constants the wide " <>
          "reach is by design; if it holds application logic, consider " <>
          "splitting by concern so the blast radius is bounded.",
      meta: %{line: line, path: path, fan_in: fan_in}
    }
  end
end
