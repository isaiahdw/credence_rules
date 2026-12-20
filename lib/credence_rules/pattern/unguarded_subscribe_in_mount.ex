defmodule CredenceRules.Pattern.UnguardedSubscribeInMount do
  @moduledoc """
  LiveView rule: `mount/3` must subscribe to PubSub topics only on the
  connected socket.

  `mount/3` runs twice. The first run renders the page for the HTTP
  response in a process that exits as soon as the HTML is sent; the
  second runs in the LiveView process once the WebSocket connects. A
  subscription made in the first run belongs to the request process:
  it does work on every page load and receives nothing the view can
  use.

  ## Bad

      def mount(_params, _session, socket) do
        Phoenix.PubSub.subscribe(MyApp.PubSub, "orders")
        {:ok, assign(socket, orders: [])}
      end

  ## Good

      def mount(_params, _session, socket) do
        if connected?(socket), do: Phoenix.PubSub.subscribe(MyApp.PubSub, "orders")
        {:ok, assign(socket, orders: [])}
      end

  ## Detection

  In a module that uses `Phoenix.LiveView` (or `use MyAppWeb,
  :live_view`), the rule reads each public `mount/3` clause and flags a
  call `<Alias>.subscribe(...)`, nested or piped, that is not inside an
  expression conditioned on the connection state.

  An expression is conditioned on the connection state when it is an
  `if`, `unless` or `case` whose condition or subject mentions it, a
  `cond` with a clause condition that mentions it, or the right-hand
  side of `&&` / `and` whose left-hand side mentions it. A mention is a
  `connected?(...)` call or a variable with `connected` in its name.

  ## Not flagged

  - The connected branch of an `if` / `unless` on the connection state:
    `do` for `if connected?(socket)`, `else` for `unless` or a negated
    condition. The other branch is checked.
  - Any branch of a `case`, `cond` or `&&` on the connection state; the
    rule does not work out which of those runs on the connected socket.
  - A subscription made by a function `mount/3` calls.
  - `mount/1` of a `LiveComponent`, and `subscribe` calls in
    `handle_params/3` and the other callbacks.
  - `subscribe` called on something that is not a module alias.
  """

  use CredenceRules.Rule

  alias CredenceRules.LiveViewModule

  @severity :medium
  @confidence :high

  @hint """
  Wrap the call: `if connected?(socket), do: Phoenix.PubSub.subscribe(...)`.
  """

  @carve_outs [
    "The module also runs outside a browser session, where `mount/3` is called once on a connected socket"
  ]

  @do_not "Do not move the `subscribe` call into a helper that `mount/3` calls unconditionally: the disconnected render still subscribes."

  @impl true
  def priority, do: 452

  @impl true
  def check(ast, opts) do
    LiveViewModule.scan(ast, opts, fn clauses, _loaders ->
      clauses
      |> Enum.filter(&match?(%{kind: :def, name: :mount, arity: 3}, &1))
      |> Enum.flat_map(&unguarded_subscribes(&1.body))
      |> Enum.map(&build_issue/1)
    end)
  end

  defp unguarded_subscribes(body) do
    {_ast, found} =
      Macro.prewalk(body, [], fn node, acc ->
        cond do
          # Wrapped so the walk visits the branch itself, not only its children.
          connection_branch?(node) -> {{:__block__, [], [disconnected_branch(node)]}, acc}
          connection_conditional?(node) -> {nil, acc}
          call = subscribe_call(node) -> {node, [call | acc]}
          true -> {node, acc}
        end
      end)

    Enum.reverse(found)
  end

  # An `if` / `unless` on the connection state.
  defp connection_branch?({kind, _, [subject, blocks]}) when kind in [:if, :unless] and is_list(blocks),
    do: mentions_connection?(subject)

  defp connection_branch?(_node), do: false

  # The branch of such a conditional that runs while the socket is not
  # connected, or `nil` when it has none.
  defp disconnected_branch({kind, _, [subject, blocks]}) do
    connected_key = if kind == :if == negated?(subject), do: :else, else: :do
    Keyword.get(blocks, if(connected_key == :do, do: :else, else: :do))
  end

  defp negated?({operator, _, [_operand]}) when operator in [:!, :not], do: true
  defp negated?(_subject), do: false

  defp connection_conditional?({:case, _, [subject, _blocks]}),
    do: mentions_connection?(subject)

  defp connection_conditional?({:cond, _, [[{:do, clauses}]]}) when is_list(clauses) do
    Enum.any?(clauses, fn
      {:->, _, [[condition], _body]} -> mentions_connection?(condition)
      _ -> false
    end)
  end

  defp connection_conditional?({operator, _, [left, _right]}) when operator in [:&&, :and],
    do: mentions_connection?(left)

  defp connection_conditional?(_node), do: false

  defp mentions_connection?(expression) do
    {_ast, found?} =
      Macro.prewalk(expression, false, fn node, found? ->
        {node, found? or connection_state?(node)}
      end)

    found?
  end

  defp connection_state?({:connected?, _, [_socket]}), do: true
  defp connection_state?({{:., _, [_module, :connected?]}, _, [_socket]}), do: true

  defp connection_state?({name, _, context}) when is_atom(name) and is_atom(context),
    do: name |> Atom.to_string() |> String.contains?("connected")

  defp connection_state?(_node), do: false

  defp subscribe_call({{:., _, [{:__aliases__, _, segments}, :subscribe]}, meta, args})
       when is_list(args),
       do: {Keyword.get(meta, :line), "#{Enum.join(segments, ".")}.subscribe"}

  defp subscribe_call(_node), do: nil

  defp build_issue({line, call}) do
    %Issue{
      rule: :unguarded_subscribe_in_mount,
      message:
        "`#{call}` runs in `mount/3` without a `connected?(socket)` check. " <>
          "`mount/3` runs once for the HTTP render and again on the WebSocket; the " <>
          "first subscription belongs to a process that exits after rendering. " <>
          "Subscribe inside `if connected?(socket)`.",
      meta: %{line: line}
    }
  end
end
