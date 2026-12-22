defmodule CredenceRules.Pattern.GenServerWithImmutableStateTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.GenServerWithImmutableState

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    GenServerWithImmutableState.check(ast, [])
  end

  describe "check/2 — flagged" do
    test "flags a GenServer whose every callback passes state through" do
      source = ~S"""
      defmodule Cache do
        use GenServer

        def init(_), do: {:ok, %{}}

        def handle_call({:get, k}, _from, state) do
          {:reply, Map.get(state, k), state}
        end

        def handle_cast(:noop, state) do
          {:noreply, state}
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :genserver_with_immutable_state
      assert issue.message =~ "process-as-namespace"
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag a GenServer that puts into state via %{state | …}" do
      source = ~S"""
      defmodule Cache do
        use GenServer

        def init(_), do: {:ok, %{count: 0}}

        def handle_call(:get, _from, state) do
          {:reply, state.count, state}
        end

        def handle_cast(:inc, state) do
          {:noreply, %{state | count: state.count + 1}}
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a GenServer that uses Map.put on state" do
      source = ~S"""
      defmodule Cache do
        use GenServer
        def handle_cast({:put, k, v}, state), do: {:noreply, Map.put(state, k, v)}
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a GenServer that rebinds state" do
      source = ~S"""
      defmodule Cache do
        use GenServer
        def handle_cast({:put, k, v}, state) do
          state = Map.put(state, k, v)
          {:noreply, state}
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a plain module (no `use GenServer`)" do
      source = ~S"""
      defmodule Helpers do
        def passthrough(state), do: {:reply, :ok, state}
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a GenServer that calls put_in on state" do
      source = ~S"""
      defmodule Cache do
        use GenServer
        def handle_cast({:set, k, v}, state) do
          {:noreply, put_in(state.items[k], v)}
        end
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a GenServer that owns an ETS table" do
      # The state map is empty because all the real state lives in the
      # ETS table — the process exists to own the table (the table is
      # destroyed when its owner exits). That's a valid runtime role
      # per the official process anti-pattern doc.
      source = ~S"""
      defmodule AclStore do
        use GenServer

        def init(_) do
          :ets.new(:acl, [:named_table, :public])
          {:ok, %{}}
        end

        def handle_call({:lookup, k}, _from, state) do
          {:reply, :ets.lookup(:acl, k), state}
        end

        def handle_call({:put, k, v}, _from, state) do
          :ets.insert(:acl, {k, v})
          {:reply, :ok, state}
        end
      end
      """

      assert analyze(source) == []
    end
  end

  describe "check/2 — message receivers, aliased state, tests" do
    @calculator ~S"""
    defmodule Calc do
      use GenServer

      def init(_), do: {:ok, %{}}
      def handle_call({:add, a, b}, _from, state), do: {:reply, a + b, state}
    end
    """

    test "does NOT flag a module that handles a specific info message" do
      source = ~S"""
      defmodule Relay do
        use GenServer

        def init(topic), do: {:ok, topic}

        def handle_info({:runtime_broadcast, message}, state) do
          Phoenix.PubSub.broadcast(MyApp.PubSub, state, message)
          {:noreply, state}
        end

        def handle_info(_message, state), do: {:noreply, state}
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag a module that works in handle_continue" do
      source = ~S"""
      defmodule UniqueTask do
        use GenServer

        def init(fun), do: {:ok, fun, {:continue, :run}}

        def handle_continue(:run, fun) do
          fun.()
          {:stop, :shutdown, fun}
        end
      end
      """

      assert [] = analyze(source)
    end

    test "flags a calculator whose only handle_info is a catch-all" do
      source = ~S"""
      defmodule Calc do
        use GenServer

        def init(_), do: {:ok, %{}}
        def handle_call({:add, a, b}, _from, state), do: {:reply, a + b, state}
        def handle_info(_message, state), do: {:noreply, state}
      end
      """

      assert [_] = analyze(source)
    end

    test "does NOT flag state rebound under a `state = prev_state` head" do
      source = ~S"""
      defmodule Recents do
        use GenServer

        def init(_), do: {:ok, %{recent: []}}
        def handle_call(:recent, _from, state), do: {:reply, state.recent, state}

        def handle_cast({:add, file}, state = prev_state) do
          state = %{state | recent: [file | state.recent]}
          broadcast(state, prev_state)
          {:noreply, state}
        end
      end
      """

      assert [] = analyze(source)
    end

    test "flags a pass-through callback whose head binds the state twice" do
      source = ~S"""
      defmodule Calc do
        use GenServer

        def init(_), do: {:ok, %{}}
        def handle_call({:add, a, b}, _from, %{} = state), do: {:reply, a + b, state}
        def handle_cast(:noop, state = same), do: {:noreply, same}
      end
      """

      assert [_] = analyze(source)
    end

    test "does NOT flag a GenServer defined in a test file" do
      {:ok, ast} = Code.string_to_quoted(@calculator)

      assert [_] = GenServerWithImmutableState.check(ast, source_path: "lib/calc.ex")
      assert [] = GenServerWithImmutableState.check(ast, source_path: "test/calc_test.exs")
    end
  end

  describe "check/2 — handle_continue with a variable continue term" do
    test "does NOT flag a module that runs a function handed to handle_continue" do
      source = ~S"""
      defmodule Task do
        use GenServer

        def init(fun), do: {:ok, nil, {:continue, fun}}

        def handle_continue(fun, state) do
          fun.()
          {:stop, :shutdown, state}
        end
      end
      """

      assert [] = analyze(source)
    end
  end
end
