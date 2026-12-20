defmodule CredenceRules.Pattern.UnguardedSubscribeInMountTest do
  use ExUnit.Case, async: true

  alias CredenceRules.TestSupport.AnalyserFindings
  alias CredenceRules.Pattern.UnguardedSubscribeInMount

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    UnguardedSubscribeInMount.check(ast, [])
  end

  # A LiveView module whose `mount/3` has `body`, which starts on line 5.
  defp live_view(body, use_statement \\ "use Phoenix.LiveView") do
    """
    defmodule MyAppWeb.OrdersLive do
      #{use_statement}

      def mount(_params, _session, socket) do
    #{body}
        {:ok, socket}
      end
    end
    """
  end

  describe "check/2 — flagged" do
    test "flags Phoenix.PubSub.subscribe at the top of mount" do
      source = live_view(~S|    Phoenix.PubSub.subscribe(MyApp.PubSub, "orders")|)

      assert [issue] = analyze(source)
      assert issue.rule == :unguarded_subscribe_in_mount
      assert issue.meta.line == 5
      assert issue.message =~ "Phoenix.PubSub.subscribe"
    end

    test "flags an endpoint subscription and an aliased PubSub" do
      source =
        live_view(~S"""
            MyAppWeb.Endpoint.subscribe("orders")
            PubSub.subscribe(MyApp.PubSub, "users")
        """)

      assert [%{meta: %{line: 5}}, %{meta: %{line: 6}}] = analyze(source)
    end

    test "flags a context module's subscribe" do
      assert [%{message: message}] = analyze(live_view("    Orders.subscribe()"))
      assert message =~ "Orders.subscribe"
    end

    test "flags the piped spelling" do
      source = live_view(~S[    "orders" |> MyAppWeb.Endpoint.subscribe()])

      assert [%{meta: %{line: 5}}] = analyze(source)
    end

    test "flags a subscription under an unrelated condition" do
      source = live_view(~S|    if socket.assigns.live_action == :index, do: Orders.subscribe()|)

      assert [%{meta: %{line: 5}}] = analyze(source)
    end

    test "flags in a web-module LiveView" do
      source = live_view("    Orders.subscribe()", "use MyAppWeb, :live_view")

      assert [_] = analyze(source)
    end

    test "fires through the mix task's analyser" do
      source = """
      defmodule MyAppWeb.OrdersLive do
        @moduledoc "Order list."
        use Phoenix.LiveView

        def mount(_params, _session, socket) do
          Phoenix.PubSub.subscribe(MyApp.PubSub, "orders")
          {:ok, socket}
        end
      end
      """

      assert [%{line: 6, severity: :medium, confidence: :high}] =
               AnalyserFindings.for_rule(source, :unguarded_subscribe_in_mount)
    end

    test "flags a subscribe in the branch that runs while disconnected" do
      else_branch =
        live_view("""
        def mount(_params, _session, socket) do
          if connected?(socket) do
            :ok
          else
            Phoenix.PubSub.subscribe(MyApp.PubSub, "posts")
          end

          {:ok, socket}
        end
        """)

      negated =
        live_view("""
        def mount(_params, _session, socket) do
          unless connected?(socket), do: Phoenix.PubSub.subscribe(MyApp.PubSub, "posts")
          if !connected?(socket), do: MyAppWeb.Endpoint.subscribe("posts")
          {:ok, socket}
        end
        """)

      assert [_] = analyze(else_branch)
      assert [_, _] = analyze(negated)
    end
  end

  describe "check/2 — not flagged" do
    test "ignores a subscription inside if connected?" do
      inline = live_view(~S|    if connected?(socket), do: Orders.subscribe()|)

      block =
        live_view(~S"""
            if connected?(socket) do
              Phoenix.PubSub.subscribe(MyApp.PubSub, "orders")
            end
        """)

      assert analyze(inline) == []
      assert analyze(block) == []
    end

    test "ignores the qualified connected? call" do
      source = live_view(~S|    if Phoenix.LiveView.connected?(socket), do: Orders.subscribe()|)

      assert analyze(source) == []
    end

    test "ignores && and `and` on connected?" do
      source =
        live_view(~S"""
            connected?(socket) && Orders.subscribe()
            connected?(socket) and Users.subscribe()
        """)

      assert analyze(source) == []
    end

    test "ignores a case on connected?" do
      source =
        live_view(~S"""
            case connected?(socket) do
              true -> Orders.subscribe()
              false -> :ok
            end
        """)

      assert analyze(source) == []
    end

    test "ignores a cond clause on connected?" do
      source =
        live_view(~S"""
            cond do
              connected?(socket) -> Orders.subscribe()
              true -> :ok
            end
        """)

      assert analyze(source) == []
    end

    test "ignores unless connected? with an else" do
      source =
        live_view(~S"""
            unless connected?(socket) do
              :ok
            else
              Orders.subscribe()
            end
        """)

      assert analyze(source) == []
    end

    test "ignores a condition on a variable holding the connection state" do
      source =
        live_view(~S"""
            connected = connected?(socket)
            if connected, do: Orders.subscribe()
        """)

      assert analyze(source) == []
    end

    test "ignores a subscription in a helper and in other callbacks" do
      source = """
      defmodule MyAppWeb.OrdersLive do
        use Phoenix.LiveView

        def mount(_params, _session, socket) do
          {:ok, subscribe(socket)}
        end

        def handle_params(_params, _uri, socket) do
          Orders.subscribe()
          {:noreply, socket}
        end

        defp subscribe(socket) do
          Orders.subscribe()
          socket
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores mount/1 of a LiveComponent" do
      source = """
      defmodule MyAppWeb.OrderComponent do
        use Phoenix.LiveComponent

        def mount(socket) do
          Orders.subscribe()
          {:ok, socket}
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores a module that is not a LiveView" do
      source = """
      defmodule MyApp.Worker do
        use GenServer

        def mount(_a, _b, state) do
          Orders.subscribe()
          {:ok, state}
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores subscribe on a variable" do
      assert analyze(live_view("    pubsub.subscribe()")) == []
    end
  end
end
