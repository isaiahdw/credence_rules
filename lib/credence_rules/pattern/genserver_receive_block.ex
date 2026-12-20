defmodule CredenceRules.Pattern.GenServerReceiveBlock do
  @moduledoc """
  Concurrency rule: a bare `receive do … end` inside a `use GenServer`
  module bypasses the framework's message dispatch.

  GenServer's whole job is to route incoming messages through
  `handle_call/3`, `handle_cast/2`, and `handle_info/2`. When you put
  a `receive` block in a callback (or in a helper called from a
  callback), the messages you match there:

  - never reach `handle_info/2`,
  - block the callback until they arrive (defeating GenServer's
    asynchronous mailbox semantics),
  - leave OTP debugging (`:sys.trace`, `:sys.statistics`,
    `:debug` opts) blind to the matched messages,
  - and can subtly deadlock if the message you're waiting for can only
    be produced by another process that's calling INTO this GenServer.

  The legitimate cases for `receive` outside a GenServer (one-shot
  procs, `:proc_lib` workers) do not apply inside one — you already
  have a mailbox loop running for you.

  ## Detection

  Only code that runs in the GenServer process is checked:

  - the callbacks — `init`, `terminate` and every `handle_*` function,
  - private functions whose every caller is one of those callbacks or
    another such private function.

  Not flagged:

  - a `receive` in a public client-API function (`start_link/1`, a
    function that sends a request and waits for the reply) — it runs
    in the caller's process,
  - a `receive` inside an anonymous function, and any function
    referenced from an anonymous function or a capture
    (`spawn_link(&loop/0)`, `{Task, fn -> watcher_loop(state) end}`)
    — the body of a spawned process or task,
  - the flush of a timer message that is already in the mailbox: a
    `receive` under `if Process.cancel_timer(ref) == false do`, and
    any `receive … after 0 -> … end`, which never blocks.

  ## Bad

      defmodule Worker do
        use GenServer

        def handle_call(:wait_for_reply, _from, state) do
          receive do
            {:reply, x} -> {:reply, x, state}   # blocks the GenServer
          after
            5_000 -> {:reply, :timeout, state}
          end
        end
      end

  ## Good

      defmodule Worker do
        use GenServer

        # Acceptor sends back via the GenServer's own mailbox; this
        # callback returns immediately, and the reply arrives as a
        # normal handle_info message.
        def handle_call(:wait_for_reply, from, state) do
          send(other_pid, {:request, self()})
          {:noreply, %{state | pending: from}}
        end

        def handle_info({:reply, x}, %{pending: from} = state) do
          GenServer.reply(from, x)
          {:noreply, %{state | pending: nil}}
        end
      end
  """

  use CredenceRules.Rule

  @do_not "Do not move the `receive` into a helper in another module: the callback still blocks and the matched messages still bypass `handle_info/2`."

  alias CredenceRules.AstKeyword
  alias CredenceRules.OtpModule

  @impl true
  def priority, do: 450

  @impl true
  def check(ast, _opts), do: OtpModule.scan_genserver_modules(ast, &scan_module/1)

  defp scan_module(body) do
    defs = top_level_defs(body)
    in_process = in_process_names(defs)

    for {_kind, name, def_body} <- defs,
        MapSet.member?(in_process, name),
        meta <- blocking_receives(def_body),
        do: build_issue(meta)
  end

  # `{kind, name, body}` for every top-level `def` / `defp` clause.
  # `body` is the whole block list, so `rescue` / `after` are covered.
  defp top_level_defs({:__block__, _, statements}), do: Enum.flat_map(statements, &def_clause/1)
  defp top_level_defs(statement), do: def_clause(statement)

  defp def_clause({kind, _, [head, body]}) when kind in [:def, :defp] do
    case def_name(head) do
      nil -> []
      name -> [{kind, name, body}]
    end
  end

  defp def_clause(_statement), do: []

  defp def_name({:when, _, [inner | _]}), do: def_name(inner)
  defp def_name({name, _, _args}) when is_atom(name), do: name
  defp def_name(_head), do: nil

  # Names of the functions that run in the GenServer process: the
  # callbacks, plus every private function whose callers are all in
  # the set and that no anonymous function or capture references.
  defp in_process_names(defs) do
    defined = MapSet.new(defs, fn {_kind, name, _body} -> name end)
    public = for {:def, name, _body} <- defs, into: MapSet.new(), do: name
    references = Enum.map(defs, fn {_kind, name, body} -> {name, references(body, defined)} end)

    detached =
      for {_name, refs} <- references, {ref, :detached} <- refs, into: MapSet.new(), do: ref

    callers =
      for {caller, refs} <- references, {callee, :direct} <- refs, callee != caller, reduce: %{} do
        acc -> Map.update(acc, callee, MapSet.new([caller]), &MapSet.put(&1, caller))
      end

    callbacks = defined |> Enum.filter(&callback_name?/1) |> MapSet.new()

    candidates =
      defined
      |> Enum.reject(&(MapSet.member?(public, &1) or MapSet.member?(detached, &1)))
      |> MapSet.new()

    callbacks |> MapSet.union(candidates) |> narrow(callers, callbacks)
  end

  # Drops every non-callback whose callers are not all in the set,
  # until nothing changes.
  defp narrow(names, callers, callbacks) do
    kept =
      names
      |> Enum.filter(fn name ->
        MapSet.member?(callbacks, name) or MapSet.subset?(Map.get(callers, name, MapSet.new()), names)
      end)
      |> MapSet.new()

    if MapSet.equal?(kept, names), do: names, else: narrow(kept, callers, callbacks)
  end

  defp callback_name?(name) do
    name in [:init, :terminate] or String.starts_with?(Atom.to_string(name), "handle_")
  end

  # Every reference to a function of the module in `body`, tagged
  # `:detached` when it sits inside an anonymous function or a capture
  # and `:direct` otherwise.
  defp references(body, defined) do
    body
    |> walk_with_depth([:fn, :&], [], fn
      {name, _, args}, depth, refs when is_atom(name) and (is_list(args) or depth > 0) ->
        if MapSet.member?(defined, name),
          do: [{name, if(depth > 0, do: :detached, else: :direct)} | refs],
          else: refs

      _node, _depth, refs ->
        refs
    end)
    |> Enum.uniq()
  end

  # The meta of every `receive` in `body` that can block and is not
  # inside an anonymous function.
  defp blocking_receives(body) do
    body
    |> drop_timer_flushes()
    |> walk_with_depth([:fn], [], fn
      {:receive, meta, args}, 0, found -> if flush?(args), do: found, else: [meta | found]
      _node, _depth, found -> found
    end)
    |> Enum.reverse()
  end

  # Replaces every `if` / `unless` whose condition calls
  # `cancel_timer` with `nil`: a `receive` in its branches collects a
  # message the timer has already delivered.
  defp drop_timer_flushes(body) do
    Macro.prewalk(body, fn
      {form, _, [condition | _]} = node when form in [:if, :unless] ->
        if cancels_timer?(condition), do: nil, else: node

      node ->
        node
    end)
  end

  defp cancels_timer?(condition) do
    {_ast, found?} =
      Macro.prewalk(condition, false, fn
        {{:., _, [_module, :cancel_timer]}, _, _} = node, _found -> {node, true}
        node, found -> {node, found}
      end)

    found?
  end

  # Folds `fun.(node, depth, acc)` over `ast`, where `depth` is the
  # number of `scopes` forms enclosing the node, the node included.
  defp walk_with_depth(ast, scopes, acc, fun) do
    scope? = &match?({form, _, _} when is_atom(form), &1)
    step = fn node -> if scope?.(node) and elem(node, 0) in scopes, do: 1, else: 0 end

    {_ast, {_depth, acc}} =
      Macro.traverse(
        ast,
        {0, acc},
        fn node, {depth, acc} ->
          depth = depth + step.(node)
          {node, {depth, fun.(node, depth, acc)}}
        end,
        fn node, {depth, acc} -> {node, {depth - step.(node), acc}} end
      )

    acc
  end

  # `receive do … after 0 -> … end`.
  defp flush?([blocks]) when is_list(blocks) do
    match?([{:->, _, [[0], _body]}], AstKeyword.get(blocks, :after))
  end

  defp flush?(_args), do: false

  defp build_issue(meta) do
    %Issue{
      rule: :genserver_receive_block,
      message:
        "`receive do … end` inside a GenServer bypasses the framework: " <>
          "messages matched here never reach `handle_info/2`, the callback " <>
          "blocks while waiting, and OTP tracing goes blind. Send a message " <>
          "out (e.g. via `Task.Supervisor.async_nolink`) and handle the " <>
          "reply in `handle_info/2` / `handle_continue/2` instead.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
