defmodule CredenceRules.CrossFile.LayerViolation do
  @moduledoc """
  Architecture rule: named layers with one allowed dependency direction.

  A project declares its layers as module-name patterns, ordered from
  the top of the stack to the bottom. A layer may depend on the layers
  below it. The rule reports the dependencies that break that order.

  ## Configuration

  Layers are configured under `:rule_opts`:

      config :credence_rules,
        rule_opts: %{
          layer_violation: [
            layers: [
              [web: ~r/^MyAppWeb\\./],
              [accounts: ~r/^MyApp\\.Accounts(\\.|$)/, billing: ~r/^MyApp\\.Billing(\\.|$)/],
              [data: [~r/^MyApp\\.Repo$/, ~r/^MyApp\\.Schemas\\./]]
            ],
            require_layer: true,
            exclude_modules: [MyApp.Application]
          ]
        }

  - `:layers` — the tiers, highest first. A tier is a keyword list of
    `name: patterns` layers; layers in one tier are siblings. A flat
    keyword list (`[web: ..., domain: ..., data: ...]`) puts each layer
    in its own tier. `patterns` is a regex, a string compiled as a
    regex, or a list of them, matched against the dotted module name. A
    module belongs to the first layer that matches it. An entry of any
    other shape raises `ArgumentError`.
  - `:require_layer` — when `true`, report project modules that match no
    layer. Defaults to `false`.
  - `:exclude_modules` — modules (atoms or dotted strings) that belong
    to no layer and are never reported.
  - `:graph_source` and `:exclude_paths` behave as in the other
    cross-file rules.
  - `:forbidden_edges` — overrides the `forbidden_module_dependency`
    policy used to skip already-reported dependencies.

  The rule reports nothing when `:layers` is unset or empty.

  ## Bad

  With the configuration above:

      defmodule MyApp.Schemas.User do
        def changeset(user, attrs), do: MyAppWeb.Gettext.validate(user, attrs)
      end

  `data` is below `web`, so `MyApp.Schemas.User` may not depend on
  `MyAppWeb.Gettext`.

      defmodule MyApp.Accounts.Signup do
        def run(attrs), do: MyApp.Billing.Plans.default() |> create(attrs)
      end

      defmodule MyApp.Billing.Invoices do
        def owner(invoice), do: MyApp.Accounts.Users.get(invoice.user_id)
      end

  `accounts` and `billing` share a tier and depend on each other.

  ## Good

      defmodule MyAppWeb.UserController do
        def create(conn, params), do: MyApp.Accounts.Signup.run(params) |> respond(conn)
      end

  Dependencies point down the stack, and sibling layers depend on each
  other in one direction only.

  ## Detection

  The rule assigns each node of the module dependency graph
  (`CredenceRules.CrossFile.ModuleGraph`) to a layer and emits
  `:layer_violation` findings, with the kind named in `meta.kind`:

  - `:upward_dependency` — a module depends on a module in a higher
    tier. One finding per module pair, attached to the depending
    module's file at the first line that names the target.
  - `:layer_cycle` — sibling layers form a dependency cycle. One finding
    per cycle, attached to the file of one of the modules that create
    it, with one module pair per layer as evidence.
  - `:unlayered_module` — with `:require_layer`, a module matches no
    layer.

  ## Overlap with other rules

  - A module pair that `forbidden_module_dependency` reports under the
    configured `:forbidden_edges` is not reported as an upward
    dependency.
  - Dependencies between modules of one module-level cycle are left out
    of the layer cycle search, because `circular_module_dependency`
    reports that cycle. A layer cycle is reported when the layers depend
    on each other through different modules.

  ## Limitations

  - Graph nodes are each file's first top-level module; modules nested
    inside it share its layer.
  - With the `:ast` graph source a dependency is any mention of a module
    by its full name, so a reference written through a renamed alias is
    not seen.

  ## Why boundary

  The rule is opt-in: the layer order is a policy the project wrote
  down, and a dependency against it is a violation of that policy, not
  a heuristic.
  """

  @behaviour CredenceRules.CrossFile.Rule

  alias CredenceRules.CrossFile.{GraphSource, ModuleGraph}
  alias CredenceRules.PathExclusion
  alias CredenceRules.Pattern.ForbiddenModuleDependency
  alias Credence.Issue

  @doc false
  def do_not,
    do:
      "Do not route the call through a pass-through module in an allowed layer or reach the target through a computed module name: the lower layer still depends on the higher one."

  @impl true
  def check(files, opts) do
    case parse_layers(Keyword.get(opts, :layers, [])) do
      [] ->
        []

      layers ->
        files = PathExclusion.filter_files(files, opts)
        graph = GraphSource.resolve(files, opts)
        layer_of = assign_layers(graph, layers, excluded_modules(opts))
        edges = cross_layer_edges(graph, layer_of)

        (upward_issues(edges, graph, files, opts) ++
           cycle_issues(edges, graph) ++
           unlayered_issues(graph, layer_of, opts))
        |> Enum.sort_by(&{&1.meta.path, &1.meta.line, &1.message})
    end
  end

  # `[%{name: atom, tier: index, patterns: [Regex.t()]}]` in match order.
  defp parse_layers(tiers) when is_list(tiers) do
    tiers
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {{name, patterns}, tier} when is_atom(name) -> [layer(name, patterns, tier)]
      {siblings, tier} when is_list(siblings) -> Enum.map(siblings, &sibling_layer(&1, tier))
      {other, _tier} -> invalid_layers!(other)
    end)
  end

  defp parse_layers(other), do: invalid_layers!(other)

  defp sibling_layer({name, patterns}, tier) when is_atom(name), do: layer(name, patterns, tier)
  defp sibling_layer(other, _tier), do: invalid_layers!(other)

  defp layer(name, patterns, tier) do
    %{name: name, tier: tier, patterns: patterns |> List.wrap() |> Enum.map(&to_regex/1)}
  end

  defp to_regex(%Regex{} = regex), do: regex
  defp to_regex(pattern) when is_binary(pattern), do: Regex.compile!(pattern)
  defp to_regex(other), do: invalid_layers!(other)

  defp invalid_layers!(value) do
    raise ArgumentError,
          "layer_violation: expected `:layers` entries of the form `name: patterns` " <>
            "or a list of them, with regex or string patterns; got: #{inspect(value)}"
  end

  defp excluded_modules(opts) do
    opts
    |> Keyword.get(:exclude_modules, [])
    |> MapSet.new(fn
      module when is_atom(module) -> module |> Atom.to_string() |> String.replace_prefix("Elixir.", "")
      module when is_binary(module) -> module
    end)
  end

  # `%{module => layer}` for the graph nodes that belong to a layer.
  defp assign_layers(%ModuleGraph{modules: modules}, layers, excluded) do
    for module <- modules,
        not MapSet.member?(excluded, module),
        layer = Enum.find(layers, &matches?(&1, module)),
        into: %{},
        do: {module, layer}
  end

  defp matches?(%{patterns: patterns}, module), do: Enum.any?(patterns, &Regex.match?(&1, module))

  # Module dependencies whose ends sit in different layers, sorted.
  defp cross_layer_edges(%ModuleGraph{forward: forward}, layer_of) do
    for {source, targets} <- forward,
        from = Map.get(layer_of, source),
        target <- targets,
        to = Map.get(layer_of, target),
        from.name != to.name do
      %{source: source, target: target, from: from, to: to}
    end
    |> Enum.sort_by(&{&1.source, &1.target})
  end

  defp upward_issues(edges, graph, files, opts) do
    forbidden = forbidden_edges(opts)
    asts = Map.new(files)

    edges
    |> Enum.filter(&(&1.to.tier < &1.from.tier))
    |> Enum.reject(&ForbiddenModuleDependency.forbids?(forbidden, &1.source, &1.target))
    |> Enum.map(fn edge ->
      path = Map.get(graph.module_to_file, edge.source)
      build_upward_issue(edge, path, reference_line(Map.get(asts, path), edge.target))
    end)
  end

  # The edges `forbidden_module_dependency` reports in this run: none
  # when that rule is disabled.
  defp forbidden_edges(opts) do
    if ForbiddenModuleDependency in CredenceRules.rules() do
      ForbiddenModuleDependency
      |> CredenceRules.rule_opts()
      |> Keyword.merge(Keyword.take(opts, [:forbidden_edges]))
      |> ForbiddenModuleDependency.configured_edges()
    else
      []
    end
  end

  defp reference_line(nil, _target), do: nil

  defp reference_line(ast, target) do
    {_ast, line} =
      Macro.prewalk(ast, nil, fn
        {:__aliases__, meta, _segments} = node, nil ->
          if ModuleGraph.module_name(node) == target,
            do: {node, Keyword.get(meta, :line)},
            else: {node, nil}

        node, line ->
          {node, line}
      end)

    line
  end

  # Sibling-layer cycles. Upward edges are reported on their own and
  # downward edges cannot close a cycle without one, so only edges
  # inside a tier take part.
  defp cycle_issues(edges, graph) do
    module_cycle_of = module_cycle_index(graph)

    sibling_edges =
      Enum.filter(edges, fn edge ->
        edge.from.tier == edge.to.tier and
          not same_module_cycle?(module_cycle_of, edge.source, edge.target)
      end)

    layer_graph = %ModuleGraph{
      modules: sibling_edges |> Enum.flat_map(&[&1.from.name, &1.to.name]) |> MapSet.new(),
      forward:
        Enum.reduce(sibling_edges, %{}, fn edge, acc ->
          Map.update(acc, edge.from.name, MapSet.new([edge.to.name]), &MapSet.put(&1, edge.to.name))
        end)
    }

    layer_graph
    |> cycles()
    |> Enum.map(&build_cycle_issue(Enum.sort(&1), sibling_edges, graph))
  end

  # `%{module => cycle id}` for modules in a module-level cycle.
  defp module_cycle_index(graph) do
    graph
    |> cycles()
    |> Enum.with_index()
    |> Enum.flat_map(fn {cycle, id} -> Enum.map(cycle, &{&1, id}) end)
    |> Map.new()
  end

  defp cycles(graph) do
    graph
    |> ModuleGraph.strongly_connected_components()
    |> Enum.filter(&match?([_, _ | _], &1))
  end

  defp same_module_cycle?(index, source, target) do
    id = Map.get(index, source)
    not is_nil(id) and id == Map.get(index, target)
  end

  defp unlayered_issues(graph, layer_of, opts) do
    if Keyword.get(opts, :require_layer, false) do
      excluded = excluded_modules(opts)

      graph.modules
      |> Enum.reject(&(Map.has_key?(layer_of, &1) or MapSet.member?(excluded, &1)))
      |> Enum.sort()
      |> Enum.map(&build_unlayered_issue(&1, Map.get(graph.module_to_file, &1)))
    else
      []
    end
  end

  defp build_upward_issue(edge, path, line) do
    %Issue{
      rule: :layer_violation,
      message:
        "Layer violation: `#{edge.source}` (layer `#{edge.from.name}`) depends on " <>
          "`#{edge.target}` (layer `#{edge.to.name}`). `#{edge.from.name}` is below " <>
          "`#{edge.to.name}` in `:layers`, so it may not depend on it. Invert the " <>
          "dependency (pass the value in, or define a behaviour in the lower layer) " <>
          "or move the module to the layer it belongs to.",
      meta: %{
        line: line,
        path: path,
        kind: :upward_dependency,
        source: edge.source,
        target: edge.target
      }
    }
  end

  defp build_cycle_issue(cycle, sibling_edges, graph) do
    witnesses =
      Enum.flat_map(cycle, fn layer ->
        sibling_edges
        |> Enum.find(&(&1.from.name == layer and &1.to.name in cycle))
        |> List.wrap()
      end)

    [first | _] = witnesses

    %Issue{
      rule: :layer_violation,
      message:
        "Layer cycle: sibling layers " <>
          Enum.map_join(cycle, " ↔ ", &"`#{&1}`") <>
          " depend on each other (" <>
          Enum.map_join(witnesses, "; ", &"`#{&1.source}` → `#{&1.target}`") <>
          "). Pick one direction between them, or move the shared code to a lower layer.",
      meta: %{
        line: nil,
        path: Map.get(graph.module_to_file, first.source),
        kind: :layer_cycle,
        cycle: Enum.map(cycle, &Atom.to_string/1),
        involved_files:
          witnesses
          |> Enum.map(&Map.get(graph.module_to_file, &1.source))
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()
          |> Enum.sort()
      }
    }
  end

  defp build_unlayered_issue(module, path) do
    %Issue{
      rule: :layer_violation,
      message:
        "`#{module}` matches no layer in `:layers`. Add a pattern that covers it, " <>
          "or list it in `:exclude_modules`.",
      meta: %{line: nil, path: path, kind: :unlayered_module, source: module}
    }
  end
end
