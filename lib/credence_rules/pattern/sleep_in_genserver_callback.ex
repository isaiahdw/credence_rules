defmodule CredenceRules.Pattern.SleepInGenServerCallback do
  @moduledoc """
  Boundary rule: `Process.sleep/1` / `:timer.sleep/1` inside a GenServer
  callback blocks the *entire* mailbox.

  A GenServer callback runs in the same process that's supposed to be
  draining the mailbox. While `Process.sleep(2_000)` is sitting on the
  clock, no other `handle_call/cast/info/continue` runs for two
  seconds — even the `:DOWN` from a monitored child you'd want to
  react to. The whole point of a process is that it's a serialized
  message loop; sleep is the one operation that breaks that
  serialization while pretending not to.

  This is thread-import thinking: in Java/Python, `Thread.sleep` only
  pauses one thread among many, so retry/backoff loops sprinkle sleeps
  freely. In Elixir, the right "sleep then do work" idiom is to
  schedule a future message and return to the loop:

      Process.send_after(self(), :retry, @backoff_ms)
      {:noreply, state}

      def handle_info(:retry, state), do: do_the_work(state)

  This keeps the mailbox open so other messages (cancellations,
  shutdown signals, monitor :DOWNs) can interleave with the wait.

  ## Bad

      def handle_call(:fetch, _from, state) do
        Process.sleep(@retry_delay)
        do_fetch(state)
      end

  ## Good

      def handle_call(:fetch, from, state) do
        Process.send_after(self(), {:resume_fetch, from}, @retry_delay)
        {:noreply, state}
      end

      def handle_info({:resume_fetch, from}, state) do
        result = do_fetch(state)
        GenServer.reply(from, result)
        {:noreply, state}
      end
  """

  use CredenceRules.Rule

  @do_not "Do not move the sleep into a helper function or spell it `receive do after ms -> :ok end`: the callback still blocks the whole mailbox."

  alias CredenceRules.OtpModule

  @callback_names [
    :handle_call,
    :handle_cast,
    :handle_info,
    :handle_continue,
    :handle_event,
    :init,
    :terminate,
    :code_change,
    :format_status
  ]

  @impl true
  def priority, do: 470

  # Only modules that `use GenServer` (or `GenStage`) have a mailbox
  # that sleeps would block — a plain module with `def handle_info`
  # is just a function happening to be named that.
  @impl true
  def check(ast, _opts), do: OtpModule.scan_callbacks(ast, @callback_names, &scan_for_sleep/1)

  # Returns the issues last call first, so the last sleep on a line is
  # the one reported for it.
  defp scan_for_sleep(body) do
    {_ast, issues} =
      Macro.prewalk(body, [], fn
        # `Process.sleep(_)`
        {{:., _, [{:__aliases__, _, [:Process]}, :sleep]}, meta, [_]} = node, acc ->
          {node, [build_issue(meta, "Process.sleep") | acc]}

        # `:timer.sleep(_)`
        {{:., _, [:timer, :sleep]}, meta, [_]} = node, acc ->
          {node, [build_issue(meta, ":timer.sleep") | acc]}

        node, acc ->
          {node, acc}
      end)

    issues
  end

  defp build_issue(meta, label) do
    %Issue{
      rule: :sleep_in_genserver_callback,
      message:
        "`#{label}/1` inside a GenServer callback blocks the entire mailbox " <>
          "while it waits — no other `handle_call/cast/info/continue` runs " <>
          "for the duration. Use `Process.send_after(self(), msg, ms)` plus " <>
          "a `handle_info/2` clause so the callback returns to the loop and " <>
          "the wait happens between messages.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
