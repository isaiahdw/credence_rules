defmodule CredenceRules.Pattern.ProcessDictInGenServer do
  @moduledoc """
  Idiomatic rule: `Process.put/2` and `Process.get/1,2` inside a module
  that `use GenServer` is state-management-by-side-channel.

  GenServer state is the *first-class* mechanism for persistent
  per-process data — it's the second argument to every callback, it's
  trivially threaded through `{:reply, _, state}`, and it's visible at
  the boundary (`:sys.get_state`, tracing, hot-code-loading). The
  process dictionary is none of those things:

  - **Invisible to debuggers.** `:sys.get_state` won't show it; `:erlang.process_info(pid, :dictionary)` will, but no Elixir tooling routes through there by default.
  - **Bypasses pattern matching.** State usually pattern-matches at the
    head of every callback (`def handle_call(_, _, %{x: x} = state)`). Process-dict reads happen at call sites and silently return `nil`.
  - **Carries over `handle_continue` boundaries unpredictably** if the
    process restarts mid-supervision.

  LLMs reach for the process dictionary because it looks like a Python
  thread-local or a Ruby `Thread.current[…]` — globally available
  state with no plumbing. In Elixir, plumbing state through `state` IS
  the idiom.

  ## Bad

      defmodule Publisher do
        use GenServer

        def handle_call(:get_hostname, _from, state) do
          {:reply, Process.get(:hostname), state}    # invisible to debugger
        end

        def handle_cast({:set_hostname, h}, state) do
          Process.put(:hostname, h)                  # state not threaded
          {:noreply, state}
        end
      end

  ## Good

      defmodule Publisher do
        use GenServer

        def handle_call(:get_hostname, _from, %{hostname: h} = state) do
          {:reply, h, state}
        end

        def handle_cast({:set_hostname, h}, state) do
          {:noreply, %{state | hostname: h}}
        end
      end

  ## Exemptions

  Process dictionary use that ISN'T state — e.g. setting `Logger.metadata`
  via its own API, or `:proc_lib`'s ancestor tracking — is not detected
  here because it doesn't go through `Process.put/get`.

  A `Process.put/2` or `Process.delete/1` on a literal key that the
  module never reads with `Process.get` is not flagged: the entry is a
  tag for other processes to find through `Process.info/2`, not state
  the server keeps for itself.

      def init(arg) do
        Process.put(:io_proxy, true)
        {:ok, arg}
      end
  """

  use CredenceRules.Rule

  @do_not "Do not swap to `:erlang.put/2` and `:erlang.get/1` or move the calls into a helper module: the state still lives in the process dictionary."

  alias CredenceRules.OtpModule

  @impl true
  def priority, do: 430

  @impl true
  def check(ast, _opts), do: OtpModule.scan_genserver_modules(ast, &scan_for_proc_dict/1)

  defp scan_for_proc_dict(body) do
    {_ast, calls} =
      Macro.prewalk(body, [], fn
        {{:., _, [{:__aliases__, _, [:Process]}, fun]}, meta, args} = node, acc
        when fun in [:put, :get, :delete] and is_list(args) ->
          {node, [{fun, meta, List.first(args)} | acc]}

        node, acc ->
          {node, acc}
      end)

    read_keys = for {:get, _meta, key} <- calls, do: key

    for {fun, meta, key} <- Enum.reverse(calls), fun == :get or read?(key, read_keys) do
      build_issue(meta, fun)
    end
  end

  # A written key is read back when a `Process.get` names the same
  # literal, names a computed key, or takes no key. A computed key is
  # read back by any `Process.get`.
  defp read?(key, read_keys) do
    if literal?(key),
      do: Enum.any?(read_keys, &(&1 == key or not literal?(&1))),
      else: read_keys != []
  end

  defp literal?(nil), do: false
  defp literal?(key), do: is_atom(key) or is_binary(key) or is_number(key)

  defp build_issue(meta, fun) do
    %Issue{
      rule: :process_dict_in_genserver,
      message:
        "`Process.#{fun}/_` inside a GenServer module manages state via the " <>
          "process dictionary — invisible to `:sys.get_state`, bypasses " <>
          "pattern matching at callback heads, and unpredictable across " <>
          "supervisor restarts. Thread the value through the `state` map / " <>
          "struct instead.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
