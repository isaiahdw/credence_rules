defmodule CredenceRules.Pattern.GenServerReceiveBlockTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.GenServerReceiveBlock

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    GenServerReceiveBlock.check(ast, [])
  end

  describe "check/2 — flagged" do
    test "flags `receive do … end` in a use-GenServer module" do
      source = ~S"""
      defmodule Worker do
        use GenServer

        def handle_call(:wait, _from, state) do
          receive do
            {:reply, x} -> {:reply, x, state}
          after
            5_000 -> {:reply, :timeout, state}
          end
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :genserver_receive_block
    end

    test "flags receive in a helper function inside the module" do
      source = ~S"""
      defmodule Worker do
        use GenServer

        defp wait_for_reply do
          receive do
            x -> x
          end
        end
      end
      """

      assert [_] = analyze(source)
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag receive in a plain module" do
      source = ~S"""
      defmodule OneShot do
        def loop do
          receive do
            x -> handle(x)
          end
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a use-GenServer module without receive" do
      source = ~S"""
      defmodule Cache do
        use GenServer
        def handle_call(:get, _from, state), do: {:reply, state, state}
      end
      """

      assert analyze(source) == []
    end
  end

  describe "check/2 — code that runs in the GenServer process" do
    test "flags receive in a private function called only from callbacks" do
      source = ~S"""
      defmodule Worker do
        use GenServer

        def handle_continue(:boot, state), do: {:noreply, boot(state)}

        defp boot(state), do: await_port(state)

        defp await_port(state) do
          receive do
            {_port, {:data, data}} -> %{state | data: data}
          after
            30_000 -> state
          end
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.line == 9
    end

    test "does NOT flag receive in a public client function" do
      source = ~S"""
      defmodule Worker do
        use GenServer

        def start_link(opts) do
          {:ok, pid} = GenServer.start_link(__MODULE__, {self(), opts})

          receive do
            {:started, ^pid} -> {:ok, pid}
          end
        end

        def init(arg), do: {:ok, arg}
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag a private function that a public client function also calls" do
      source = ~S"""
      defmodule Worker do
        use GenServer

        def fetch(pid), do: await(pid)
        def handle_info(:tick, state), do: {:noreply, await(state)}

        defp await(ref) do
          receive do
            {^ref, reply} -> reply
          end
        end
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag the loop of a spawned process" do
      source = ~S"""
      defmodule Worker do
        use GenServer

        def init(_) do
          sink = spawn_link(&sink_loop/0)
          {:ok, %{sink: sink}, {:continue, :watch}}
        end

        def handle_continue(:watch, state) do
          {:ok, _} = Task.start_link(fn -> watcher_loop(state) end)
          {:noreply, state}
        end

        defp sink_loop do
          receive do
            _ -> sink_loop()
          end
        end

        defp watcher_loop(state) do
          receive do
            :stop -> :ok
            _ -> watcher_loop(state)
          end
        end
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag receive inside an anonymous function in a callback" do
      source = ~S"""
      defmodule Worker do
        use GenServer

        def init(_) do
          spawn_link(fn ->
            receive do
              :go -> :ok
            end
          end)

          {:ok, %{}}
        end
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag a timer flush with `after 0`" do
      source = ~S"""
      defmodule Worker do
        use GenServer

        def handle_cast(:reschedule, state) do
          if Process.cancel_timer(state.timer_ref) == false do
            receive do
              :check -> :ok
            after
              0 -> :ok
            end
          end

          {:noreply, state}
        end
      end
      """

      assert [] = analyze(source)
    end

    test "flags a receive with a positive timeout" do
      source = ~S"""
      defmodule Worker do
        use GenServer

        def terminate(_reason, state) do
          receive do
            :flushed -> :ok
          after
            1 -> :ok
          end

          state
        end
      end
      """

      assert [_] = analyze(source)
    end
  end

  describe "check/2 — timer flush under cancel_timer" do
    test "does NOT flag a receive under `if Process.cancel_timer(ref) == false`" do
      source = ~S"""
      defmodule Worker do
        use GenServer

        def handle_cast(:reschedule, state), do: {:noreply, cancel_check(state)}

        defp cancel_check(state) do
          if Process.cancel_timer(state.timer_ref) == false do
            receive do
              :check -> :ok
            end
          end

          %{state | timer_ref: nil}
        end
      end
      """

      assert [] = analyze(source)
    end

    test "flags a receive under an unrelated condition" do
      source = ~S"""
      defmodule Worker do
        use GenServer

        def handle_cast(:reschedule, state) do
          if state.waiting? do
            receive do
              :check -> :ok
            end
          end

          {:noreply, state}
        end
      end
      """

      assert [_] = analyze(source)
    end
  end
end
