# credence-file:cross_file_duplicate_block — this module is an AST pattern
#   matcher whose check/2 + Macro.prewalk + build_issue shape is the Rule
#   contract itself, so the structural duplication is inherent to the form
#   rather than a smell
defmodule CredenceRules.CrossFile.CircularDependency do
  @moduledoc """
  Coupling rule: detects cycles in the module dependency graph.

  Two modules `A` and `B` that depend on each other (directly or
  through any chain) form a strongly connected component (SCC).
  Cycles couple the modules' build, test, and reasoning lifetimes:
  you can't compile, test, or understand one without the other.
  They also block extracting either to a library, splitting them
  into apps, or replacing one's implementation.

  LLMs ship cycles surprisingly often because they reach for
  whichever module name is "nearby" when adding a helper, without
  noticing the back-edge. The compiler doesn't catch most cycles
  (Elixir resolves them at runtime), so they accumulate silently.

  ## Bad

      defmodule MyApp.Accounts do
        def list_admins, do: Enum.filter(list_users(), &MyApp.Users.admin?/1)
      end

      defmodule MyApp.Users do
        def admin?(user), do: MyApp.Accounts.admin_role() == user.role
      end

  Accounts → Users → Accounts. Changes to either ripple through both.

  ## Good — pick one to depend on the other

  The dependency should flow one direction. `Users` defines the data
  contract; `Accounts` consumes it. `admin_role()` either belongs in
  `Users` (since `admin?` is the only caller) or in a separate
  policy module that both depend on.

  ## Detection

  Builds the project's module dependency graph (via
  `CredenceRules.CrossFile.ModuleGraph`), runs Tarjan's SCC
  algorithm, and emits one finding per SCC of size ≥ 2. The finding
  attaches to the `defmodule` line of the lexicographically-smallest
  module, so the report doesn't flip between runs.

  A small SCC is reported as its member list. A larger one is
  reported as its size plus its shortest cycles
  (`A → B → A`) — each is a concrete loop with a back-edge to cut,
  where the member list of a large SCC is not. `meta.cycle` carries
  every member and `meta.shortest_cycles` the cycles named in the
  message.

  Stdlib / dependency modules (`Enum`, `Repo`, `Phoenix`, …) are
  filtered out at graph-build time, so they can't cause cycles in
  the report.

  With the source-built graph (`graph_source: :ast`, the default) an
  edge counts only when the file's code uses the module, so every
  module a finding names contains its part of the loop:

  - an `alias` the file never uses is not an edge (a view module
    aliasing a module for its templates),
  - an Ecto association (`belongs_to`, `has_many`, …) is not an edge.
    Two schemas that associate both ways model one relation; neither
    calls the other.

  ## Why boundary

  Cycles are a structural problem: they don't get easier with more
  features, and "I'll just add one more back-edge" makes them
  exponentially worse. Boundary-tier: `--strict` fails. Pair with
  the baseline gate to pin existing cycles and only fail on new
  ones.
  """

  @behaviour CredenceRules.CrossFile.Rule

  alias CredenceRules.CrossFile.{GraphSource, ModuleGraph, ModuleSource}
  alias CredenceRules.PathExclusion
  alias Credence.Issue

  # Modules named in a member list or a single cycle before it
  # truncates. Six fits a terminal line.
  @cycle_display_limit 6

  @doc false
  def do_not,
    do:
      "Do not hide the back-edge behind `Module.concat/1` or a module name held in a variable or config: the modules still need each other at runtime."

  # Shortest cycles named for an SCC larger than the display limit.
  @shortest_cycle_limit 3

  @impl true
  def check(files, opts) do
    files = PathExclusion.filter_files(files, opts)
    graph = files |> GraphSource.resolve(opts) |> code_edges(files, GraphSource.source(opts))
    lines = ModuleSource.line_by_module(files)

    graph
    |> ModuleGraph.strongly_connected_components()
    |> Enum.filter(&match?([_, _ | _], &1))
    |> Enum.map(&build_issue(&1, graph, lines))
    |> Enum.sort_by(& &1.meta.path)
  end

  # A source-built graph has an edge for every module a file names.
  # Keep the ones the file's code uses: an `alias` nothing in the file
  # uses and an Ecto association are not dependencies of the file's
  # code. A graph read from `.beam` files holds compiled calls only and
  # is left as is.
  defp code_edges(graph, files, :ast) do
    used =
      for {_path, ast} <- files,
          {source, _body} <- List.wrap(ModuleSource.defining_module(ast)),
          into: %{},
          do: {source, MapSet.new(ModuleGraph.code_references(ast))}

    ModuleGraph.keep_edges(graph, fn source, target ->
      used |> Map.get(source, MapSet.new()) |> MapSet.member?(target)
    end)
  end

  defp code_edges(graph, _files, _source), do: graph

  defp build_issue(scc, %ModuleGraph{module_to_file: m2f} = graph, lines) do
    [attach_to | _] = sorted = Enum.sort(scc)
    shortest = if large?(sorted), do: shortest_cycles(sorted, graph), else: []

    %Issue{
      rule: :circular_module_dependency,
      message:
        "Circular module dependency: " <>
          render(sorted, shortest) <>
          ". Modules in a cycle share build, test, and reasoning lifetimes — " <>
          "you can't change one without considering the others. Pick the " <>
          "natural dependency direction and route the back-edge through a " <>
          "third module both can depend on.",
      meta: %{
        line: Map.get(lines, attach_to),
        path: Map.get(m2f, attach_to),
        cycle: sorted,
        shortest_cycles: shortest,
        involved_files: files_of(sorted, m2f)
      }
    }
  end

  defp large?(sorted), do: length(sorted) > @cycle_display_limit

  # The file of every module in the cycle, so a run scoped to changed
  # files reports a cycle that any of them closes.
  defp files_of(modules, m2f) do
    modules
    |> Enum.map(&Map.get(m2f, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # A small cycle IS its list — you need every name to see the loop.
  # A large SCC is named by its size and its shortest cycles; the
  # complete member list is in `meta.cycle`.
  defp render(sorted, []), do: Enum.join(sorted, " ↔ ")

  defp render(sorted, shortest) do
    "#{length(sorted)} modules are mutually reachable. Shortest " <>
      "#{if match?([_], shortest), do: "cycle", else: "cycles"}: " <>
      Enum.map_join(shortest, "; ", &render_cycle/1)
  end

  # `A → B → A`, truncated past the display limit.
  defp render_cycle([first | _] = cycle) do
    case Enum.split(cycle, @cycle_display_limit) do
      {shown, []} -> Enum.join(shown ++ [first], " → ")
      {shown, rest} -> Enum.join(shown, " → ") <> " → … (+#{length(rest)} more) → " <> first
    end
  end

  # The shortest cycle through each member, deduplicated, shortest
  # first. Each cycle is a module list starting at its smallest name;
  # the edge from the last module back to the first closes it.
  defp shortest_cycles(sorted, %ModuleGraph{} = graph) do
    members = MapSet.new(sorted)

    successors =
      Map.new(sorted, fn module ->
        {module, graph |> ModuleGraph.fan_out(module) |> Enum.filter(&MapSet.member?(members, &1))}
      end)

    sorted
    |> Enum.map(&shortest_cycle_through(&1, successors))
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&rotate_to_smallest/1)
    |> Enum.uniq()
    |> Enum.sort_by(&{length(&1), &1})
    |> Enum.take(@shortest_cycle_limit)
  end

  # Breadth-first search from `start`; the first edge found back to
  # `start` closes a shortest cycle through it.
  defp shortest_cycle_through(start, successors) do
    bfs([start], %{start => nil}, start, successors)
  end

  defp bfs([], _parents, _start, _successors), do: nil

  defp bfs(frontier, parents, start, successors) do
    case Enum.find(frontier, &(start in Map.fetch!(successors, &1))) do
      nil ->
        {next, parents} =
          Enum.reduce(frontier, {[], parents}, fn module, acc ->
            successors |> Map.fetch!(module) |> Enum.reduce(acc, &visit(&1, module, &2))
          end)

        bfs(Enum.reverse(next), parents, start, successors)

      last ->
        path_to(last, parents, [])
    end
  end

  defp visit(module, from, {next, parents}) do
    if Map.has_key?(parents, module),
      do: {next, parents},
      else: {[module | next], Map.put(parents, module, from)}
  end

  defp path_to(nil, _parents, acc), do: acc
  defp path_to(module, parents, acc), do: path_to(Map.fetch!(parents, module), parents, [module | acc])

  defp rotate_to_smallest(cycle) do
    {before, rest} = Enum.split_while(cycle, &(&1 != Enum.min(cycle)))
    rest ++ before
  end
end
