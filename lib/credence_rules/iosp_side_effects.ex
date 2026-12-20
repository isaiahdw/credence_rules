defmodule CredenceRules.IospSideEffects do
  @moduledoc """
  Shared side-effect scan for the IOSP rules that judge a function by
  its name (`iosp_predicate_side_effects`,
  `iosp_normalizer_side_effects`): a function the rule expects to be
  pure is reported when its body calls a side-effecting module.

  A call counts as a side effect when it is

  - an aliased call whose alias ends in a configured module name —
    `"Repo"` matches `Repo.get/2` and `MyApp.Repo.get/2`,
    `"Phoenix.PubSub"` matches any alias ending in `Phoenix.PubSub`; or
  - a call on a configured Erlang module atom — `:ets.lookup/2`.

  A configured name that is an Elixir standard library module (`File`,
  `System`, `IO`, `Task`, …) matches only that module: `File.read/1`
  or `Elixir.File.read/1`. `MyApp.FileSystem.File.read/1` is another
  module, and so is `File.read/1` in a file that declares
  `alias MyApp.FileSystem.File`.

  Process / Port introspection calls (see `CredenceRules.IospExemptions`)
  never count. The exemption is per call: the scan carries on past an
  introspection call and still finds any other side effect in the same
  body.

  `impure_defs/4` judges whole defs by name; `calls/3` lists the
  side-effect calls of one piece of code, for rules that pick the
  functions themselves.
  """

  alias CredenceRules.{AstKeyword, IospExemptions}

  # Top-level module names of the Elixir standard library.
  @stdlib_names (
                  _ = Application.load(:elixir)

                  :elixir
                  |> Application.spec(:modules)
                  |> Enum.map(&Atom.to_string/1)
                  |> Enum.filter(&String.starts_with?(&1, "Elixir."))
                  |> MapSet.new(&(&1 |> String.split(".") |> Enum.at(1) |> String.to_atom()))
                )

  @typedoc "The side-effecting modules to look for, built by `targets/2`."
  @opaque targets :: %{
            alias_tails: MapSet.t([atom()]),
            stdlib: MapSet.t(atom()),
            erlang_atoms: MapSet.t(atom()),
            erlang_exempt: MapSet.t({atom(), atom()})
          }

  @typedoc """
  Decides whether a def is one the rule judges. Receives the def head
  with any guard removed: `{name, meta, params}`, where `params` is
  `nil` for a def written without parentheses.
  """
  @type select :: ({atom(), keyword(), [Macro.t()] | nil} -> boolean())

  @typedoc """
  Rule-specific exemption for an aliased call, given the alias segments
  and the function name.
  """
  @type exempt :: ([atom()], atom() -> boolean())

  @doc """
  Builds the scan targets from dotted module names (`"Repo"`,
  `"Phoenix.PubSub"`) and Erlang module atoms (`:ets`).
  """
  @spec targets([String.t()], [atom()]) :: targets()
  def targets(modules, erlang_atoms) do
    {stdlib, tails} =
      modules
      |> Enum.map(&alias_tail/1)
      |> Enum.split_with(&stdlib_name?/1)

    %{
      alias_tails: MapSet.new(tails),
      stdlib: MapSet.new(stdlib, &hd/1),
      erlang_atoms: MapSet.new(erlang_atoms),
      erlang_exempt: MapSet.new()
    }
  end

  @doc """
  Returns `targets` with the given Erlang calls, as `{module, function}`
  pairs (`{:ets, :lookup}`), not counted as side effects.
  """
  @spec exempt_erlang(targets(), [{atom(), atom()}]) :: targets()
  def exempt_erlang(targets, calls),
    do: %{targets | erlang_exempt: MapSet.union(targets.erlang_exempt, MapSet.new(calls))}

  defp stdlib_name?([name]), do: MapSet.member?(@stdlib_names, name)
  defp stdlib_name?(_segments), do: false

  @doc """
  Returns `{name, line}` for every `def` / `defp` in `ast` that `select`
  accepts and whose `do` body contains a side-effect call, in source
  order. `line` is the line of the def head.

  An aliased call for which `exempt?` returns true is not a side
  effect.
  """
  @spec impure_defs(Macro.t(), targets(), select(), exempt()) :: [{atom(), pos_integer() | nil}]
  def impure_defs(ast, targets, select, exempt? \\ fn _segments, _fun -> false end) do
    targets = unshadowed(targets, ast)

    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {def_kind, _meta, [head, kw]} = node, acc when def_kind in [:def, :defp] and is_list(kw) ->
          with {name, meta, _params} = bare_head <- without_guard(head),
               true <- select.(bare_head),
               true <- side_effect_call?(AstKeyword.get(kw, :do), targets, exempt?) do
            {node, [{name, Keyword.get(meta, :line)} | acc]}
          else
            _ -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(found)
  end

  @doc """
  Returns `targets` without the standard library names that an `alias`
  in `ast` gives to another module (`alias MyApp.FileSystem.File`
  shadows `File`). Pass the whole file as `ast`.
  """
  @spec unshadowed(targets(), Macro.t()) :: targets()
  def unshadowed(targets, ast),
    do: %{targets | stdlib: MapSet.difference(targets.stdlib, shadowed_names(ast))}

  @doc """
  Returns the side-effect calls in `ast` as `"Module.fun"` strings
  (`"Repo.insert"`, `":ets.insert"`), in source order, each once.

  An aliased call for which `exempt?` returns true is not a side
  effect.

      iex> targets = CredenceRules.IospSideEffects.targets(["Repo"], [:ets])
      iex> ast = Code.string_to_quoted!("Repo.insert(x); :ets.insert(t, y); Map.put(m, :a, 1)")
      iex> CredenceRules.IospSideEffects.calls(ast, targets)
      ["Repo.insert", ":ets.insert"]
  """
  @spec calls(Macro.t(), targets(), exempt()) :: [String.t()]
  def calls(ast, targets, exempt? \\ fn _segments, _fun -> false end) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn node, acc ->
        case side_effect(node, targets, exempt?) do
          nil -> {node, acc}
          label -> {node, [label | acc]}
        end
      end)

    found |> Enum.reverse() |> Enum.uniq()
  end

  defp without_guard({:when, _, [inner, _guard]}), do: without_guard(inner)

  defp without_guard({name, _meta, params} = head)
       when is_atom(name) and (is_list(params) or is_nil(params)),
       do: head

  defp without_guard(_head), do: :no

  defp side_effect_call?(nil, _targets, _exempt?), do: false

  defp side_effect_call?(body, targets, exempt?) do
    {_ast, found?} =
      Macro.prewalk(body, false, fn
        _node, true -> {[], true}
        node, false -> {node, side_effect(node, targets, exempt?) != nil}
      end)

    found?
  end

  # The `"Module.fun"` label of a side-effect call node, or nil.
  #
  # Aliased call: `Repo.insert(...)`, `MyApp.Repo.get(...)`,
  # `Phoenix.PubSub.broadcast(...)`.
  defp side_effect({{:., _, [{:__aliases__, _, segments}, fun]}, _, _}, targets, exempt?)
       when is_atom(fun) do
    if not exempt_alias_call?(segments, fun, exempt?) and alias_matches?(segments, targets),
      do: "#{Enum.join(segments, ".")}.#{fun}"
  end

  # Erlang module call: `:ets.lookup(...)`. Sourceror wraps the module
  # atom as `{:__block__, _, [:ets]}`.
  defp side_effect({{:., _, [erl_module, fun]}, _, _}, targets, _exempt?) when is_atom(fun) do
    with atom when is_atom(atom) and not is_nil(atom) <- erlang_atom(erl_module),
         true <- MapSet.member?(targets.erlang_atoms, atom),
         false <- IospExemptions.introspection_erlang_call?(atom, fun),
         false <- MapSet.member?(targets.erlang_exempt, {atom, fun}) do
      ":#{atom}.#{fun}"
    else
      _ -> nil
    end
  end

  defp side_effect(_node, _targets, _exempt?), do: nil

  defp erlang_atom(atom) when is_atom(atom), do: atom
  defp erlang_atom({:__block__, _, [atom]}) when is_atom(atom), do: atom
  defp erlang_atom(_target), do: nil

  defp exempt_alias_call?(segments, fun, exempt?) do
    IospExemptions.introspection_call?(segments, fun) or exempt?.(segments, fun)
  end

  defp alias_matches?([name], %{stdlib: stdlib} = targets),
    do: MapSet.member?(stdlib, name) or tail_in?([name], targets)

  defp alias_matches?([:"Elixir", name], %{stdlib: stdlib} = targets),
    do: MapSet.member?(stdlib, name) or tail_in?([:"Elixir", name], targets)

  defp alias_matches?(segments, targets), do: tail_in?(segments, targets)

  defp tail_in?(segments, %{alias_tails: alias_tails}),
    do: Enum.any?(alias_tails, &tail_matches?(segments, &1))

  # Short names the file's aliases give to modules other than the
  # top-level module of that name: `alias MyApp.FileSystem.File` and
  # `alias MyApp.Jobs, as: Task` shadow `File` and `Task`.
  defp shadowed_names(ast) do
    {_ast, names} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:alias, _, [target | rest]} = node, acc ->
          {node, target |> alias_short_names(rest) |> Enum.into(acc)}

        node, acc ->
          {node, acc}
      end)

    names
  end

  defp alias_short_names({{:., _, [{:__aliases__, _, _base}, :{}]}, _, members}, _rest) do
    for {:__aliases__, _, parts} <- members, do: List.last(parts)
  end

  defp alias_short_names({:__aliases__, _, parts}, [[{:as, {:__aliases__, _, [short]}} | _]]),
    do: if(parts == [short], do: [], else: [short])

  defp alias_short_names({:__aliases__, _, [_, _ | _] = parts}, _rest), do: [List.last(parts)]

  defp alias_short_names(_target, _rest), do: []

  defp tail_matches?(segments, tail_segments) do
    seg_len = length(segments)
    tail_len = length(tail_segments)

    seg_len >= tail_len and
      Enum.drop(segments, seg_len - tail_len) == tail_segments
  end

  defp alias_tail(name) when is_binary(name) do
    name
    |> String.split(".")
    |> Enum.map(&String.to_atom/1)
  end
end
