defmodule CredenceRules.Pattern.UnnamedRegistryOrDynamicSupervisor do
  @moduledoc """
  OTP rule: a `Registry`, `DynamicSupervisor`, `Task.Supervisor` or
  `Phoenix.PubSub` started under a supervisor needs a `name:`.

  These processes exist to be called by others: `Registry.register/3`,
  `DynamicSupervisor.start_child/2`, `Task.Supervisor.async/2` and
  `Phoenix.PubSub.subscribe/2` all take the name. A supervisor's
  children list keeps no pid for the caller, so a child started without
  a name cannot be addressed. `Registry` and `Phoenix.PubSub` refuse to
  start at all.

  ## Bad

      children = [
        {Registry, keys: :unique},
        {DynamicSupervisor, strategy: :one_for_one},
        Task.Supervisor
      ]

      Supervisor.init(children, strategy: :one_for_one)

  ## Good

      children = [
        {Registry, keys: :unique, name: MyApp.Registry},
        {DynamicSupervisor, strategy: :one_for_one, name: MyApp.WorkerSupervisor},
        {Task.Supervisor, name: MyApp.TaskSupervisor}
      ]

      Supervisor.init(children, strategy: :one_for_one)

  ## Detection

  The rule reads a list literal that is

  - assigned to a variable named `children`, or
  - the first argument of `Supervisor.init/2` or
    `Supervisor.start_link/2`, nested or piped,

  and flags each element that is one of the four modules written bare,
  or a `{module, opts}` tuple whose `opts` is a literal keyword list
  with no `name:` key.

  ## Not flagged

  - `{module, opts}` where `opts` is a variable, a call or any other
    expression that is not a literal keyword list.
  - A child spec built another way: a map, `Supervisor.child_spec/2`,
    `Registry.child_spec/1`.
  - A children list assembled with `++`, a comprehension or a helper
    function.
  - `start_link` called outside a children list, where the caller keeps
    the pid.
  """

  use CredenceRules.Rule

  alias CredenceRules.AstMatch

  @severity :high
  @confidence :high

  @hint """
  Add `name: MyApp.SomeName` to the child's options and pass that name
  to the functions that use the process.
  """

  @carve_outs [
    "The supervisor's own module looks the child up with `Supervisor.which_children/1` and hands the pid out"
  ]

  @do_not "Do not move the options into a variable, wrap the child in `Supervisor.child_spec/2`, or rename the `children` list: the process still starts without a name."

  @children_lists %{
    assignment: "_ = list",
    init: "Supervisor.init(list, _)",
    start_link: "Supervisor.start_link(list, _)"
  }

  @named_modules [[:Registry], [:DynamicSupervisor], [:Task, :Supervisor], [:Phoenix, :PubSub]]

  @impl true
  def priority, do: 345

  @impl true
  def check(ast, _opts) do
    ast
    |> AstMatch.find_many(@children_lists)
    |> Enum.flat_map(&children(&1.node))
    |> Enum.flat_map(&unnamed/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&build_issue/1)
  end

  # The elements of the list literal in a matched node. The node keeps
  # its metadata, which the captures do not.
  defp children({:=, _, [{:children, _, context}, list]}) when is_atom(context),
    do: list_literal(list)

  defp children({:=, _, [_other, _value]}), do: []
  defp children({:|>, _, [list, _call]}), do: list_literal(list)
  defp children({_call, _, [list | _]}), do: list_literal(list)
  defp children(_node), do: []

  defp list_literal(list) when is_list(list), do: list
  defp list_literal(_expression), do: []

  defp unnamed({{:__aliases__, meta, segments}, opts}) when segments in @named_modules do
    if Keyword.keyword?(opts) and not Keyword.has_key?(opts, :name),
      do: [{Keyword.get(meta, :line), segments}],
      else: []
  end

  defp unnamed({:__aliases__, meta, segments}) when segments in @named_modules,
    do: [{Keyword.get(meta, :line), segments}]

  defp unnamed(_child), do: []

  defp build_issue({line, segments}) do
    module = Enum.join(segments, ".")

    %Issue{
      rule: :unnamed_registry_or_dynamic_supervisor,
      message:
        "`#{module}` is started in a children list without `name:`. A supervised " <>
          "child's pid is not returned to anyone, so the process cannot be " <>
          "addressed. Add `name:` to its options.",
      meta: %{line: line}
    }
  end
end
