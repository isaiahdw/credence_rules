defmodule CredenceRules.Pattern.UnaliasedModuleUse do
  @moduledoc """
  Readability rule: a fully-qualified module name used **3+ times in
  one function body** without an `alias` is noise. LLMs tend to paste
  the full module name into every call rather than aggregate aliases at
  the top of the module.

  Unlike a "no fully-qualified names anywhere" rule, this only fires on
  dense use *within a single function* — one or two qualified calls is
  fine, but five `Ecto.Changeset.put_change` calls in one function body
  wants `alias Ecto.Changeset`.

  ## Bad

      def build(user, attrs) do
        user
        |> Ecto.Changeset.cast(attrs, [:name])
        |> Ecto.Changeset.validate_required([:name])
        |> Ecto.Changeset.put_change(:active, true)
      end

  ## Good

      alias Ecto.Changeset

      def build(user, attrs) do
        user
        |> Changeset.cast(attrs, [:name])
        |> Changeset.validate_required([:name])
        |> Changeset.put_change(:active, true)
      end

  ## Detection

  - Counts dot calls of the shape `Mod.Sub.func(...)` per function body.
  - Single-segment modules (e.g. `Enum`, `String`) are skipped — they
    can't usefully be aliased shorter.
  - Module names that already appear in an `alias` declaration anywhere
    in the file are skipped (we don't want to fight existing aliases).
  - A module whose alias would take a name already in use is skipped:
    - its last segment is an Elixir standard library module (`File`,
      `Path`, `String`, `Enum`, `Map`, `Process`, `System`, `Logger`,
      `Code`, `Task`, `Registry`, …) — `alias FileSystem.File` would
      shadow `File` for the rest of the module. `Config` is the one
      exception: `alias MyApp.Config` is reported.
    - its last segment is the short name of another alias in the file
      (`alias MyApp.Podcast` blocks `alias Policies.Admin.Podcast`)
  - Threshold defaults to 3; override via `min_count: N` opt.

  Ported from
  [`ExSlop.Check.Readability.UnaliasedModuleUse`](https://hex.pm/packages/ex_slop).
  """

  use CredenceRules.Rule

  @default_min_count 3

  # Top-level module names of Elixir and the applications it ships with.
  # `Config` is left out: it is used through `import Config` in config
  # scripts, so `alias MyApp.Config` shadows nothing in application code.
  @stdlib_names [:elixir, :logger, :mix, :ex_unit, :eex, :iex]
                |> Enum.flat_map(fn app ->
                  _ = Application.load(app)
                  Application.spec(app, :modules) || []
                end)
                |> Enum.map(&Atom.to_string/1)
                |> Enum.filter(&String.starts_with?(&1, "Elixir."))
                |> MapSet.new(&(&1 |> String.split(".") |> Enum.at(1)))
                |> MapSet.delete("Config")

  @impl true
  def priority, do: 200

  @impl true
  def check(ast, opts) do
    min_count = Keyword.get(opts, :min_count, @default_min_count)
    aliases = collect_aliases(ast)
    aliased = MapSet.new(aliases, & &1.name)
    taken = MapSet.new(aliases, & &1.short)

    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {op, _, _} = node, acc when op in [:def, :defp] ->
          {node, collect_dense_uses(node, aliased, min_count) ++ acc}

        node, acc ->
          {node, acc}
      end)

    issues
    |> Enum.reject(&name_taken?(&1.meta.name, taken))
    |> Enum.reverse()
  end

  defp name_taken?(name, taken) do
    short = name |> String.split(".") |> List.last()
    MapSet.member?(@stdlib_names, short) or MapSet.member?(taken, short)
  end

  # Every module the file aliases, as `%{name: "A.B.C", short: "C"}`;
  # `short` is the `as:` name when one is given. `alias A.{B, C}` yields
  # one entry per member.
  defp collect_aliases(ast) do
    {_ast, aliases} =
      Macro.prewalk(ast, [], fn
        {:alias, _, [target | rest]} = node, acc ->
          {node, alias_entries(target, rest) ++ acc}

        node, acc ->
          {node, acc}
      end)

    aliases
  end

  defp alias_entries({{:., _, [{:__aliases__, _, base}, :{}]}, _, members}, _rest) do
    for {:__aliases__, _, parts} <- members, entry <- alias_entry(base ++ parts, nil), do: entry
  end

  defp alias_entries({:__aliases__, _, parts}, rest) do
    as =
      case rest do
        [[{:as, {:__aliases__, _, [short]}}]] -> Atom.to_string(short)
        _ -> nil
      end

    alias_entry(parts, as)
  end

  defp alias_entries(_target, _rest), do: []

  # `alias __MODULE__.Sub` has a non-atom head: it takes the short name
  # `Sub` but names no module a qualified call could spell out.
  defp alias_entry(parts, as) do
    short = as || parts |> List.last() |> Atom.to_string()
    name = if Enum.all?(parts, &is_atom/1), do: name_of(parts), else: nil

    [%{name: name, short: short}]
  end

  # For each fun body, count fully-qualified Mod.Sub.func references
  # and emit one issue per module that exceeds the threshold (locating
  # at the first use site).
  defp collect_dense_uses(fun_ast, aliased, min_count) do
    {_, counts} = Macro.prewalk(fun_ast, %{}, &count_qualified_call/2)

    counts
    |> Enum.filter(fn {name, %{count: count}} ->
      count >= min_count and not MapSet.member?(aliased, name)
    end)
    |> Enum.map(fn {name, %{count: count, line: line}} -> build_issue(name, count, line) end)
  end

  # Skip the inside of `alias` declarations — they have a real
  # __aliases__ but aren't a "use" of the module.
  defp count_qualified_call({:alias, _, _}, acc), do: {nil, acc}

  # Skip module attributes — the @type body etc. references types,
  # not call sites.
  defp count_qualified_call({:@, _, _}, acc), do: {nil, acc}

  defp count_qualified_call(
         {:., meta, [{:__aliases__, _, [_, _ | _] = parts}, fun]} = node,
         acc
       )
       when is_atom(fun) do
    if Enum.all?(parts, &is_atom/1) do
      name = name_of(parts)
      line = Keyword.get(meta, :line)

      acc =
        Map.update(acc, name, %{count: 1, line: line}, fn existing ->
          %{existing | count: existing.count + 1}
        end)

      {node, acc}
    else
      {node, acc}
    end
  end

  defp count_qualified_call(node, acc), do: {node, acc}

  defp name_of(parts), do: Enum.map_join(parts, ".", &Atom.to_string/1)

  defp build_issue(name, count, line) do
    %Issue{
      rule: :unaliased_module_use,
      message:
        "`#{name}` used #{count}× in one function body — add `alias #{name}` at the top of " <>
          "the module and use the short name. Long fully-qualified names buried inline are " <>
          "an LLM tell: experienced authors aggregate aliases.",
      meta: %{line: line, name: name, count: count}
    }
  end
end
