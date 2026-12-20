defmodule CredenceRules.Pattern.UnnamedRegistryOrDynamicSupervisorTest do
  use ExUnit.Case, async: true

  alias CredenceRules.TestSupport.AnalyserFindings
  alias CredenceRules.Pattern.UnnamedRegistryOrDynamicSupervisor

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    UnnamedRegistryOrDynamicSupervisor.check(ast, [])
  end

  describe "check/2 — flagged" do
    test "flags each unnamed child of a children list" do
      source = ~S"""
      def init(_arg) do
        children = [
          {Registry, keys: :unique},
          {DynamicSupervisor, strategy: :one_for_one},
          {Task.Supervisor, []},
          {Phoenix.PubSub, adapter: Phoenix.PubSub.PG2}
        ]

        Supervisor.init(children, strategy: :one_for_one)
      end
      """

      assert [registry, dynamic, task, pubsub] = analyze(source)
      assert registry.rule == :unnamed_registry_or_dynamic_supervisor
      assert registry.meta.line == 3
      assert registry.message =~ "`Registry`"
      assert dynamic.meta.line == 4
      assert dynamic.message =~ "`DynamicSupervisor`"
      assert task.meta.line == 5
      assert task.message =~ "`Task.Supervisor`"
      assert pubsub.meta.line == 6
      assert pubsub.message =~ "`Phoenix.PubSub`"
    end

    test "flags the bare module" do
      source = ~S"""
      children = [
        MyApp.Repo,
        DynamicSupervisor,
        Task.Supervisor
      ]
      """

      assert [%{meta: %{line: 3}}, %{meta: %{line: 4}}] = analyze(source)
    end

    test "flags a list passed to Supervisor.init/2" do
      source = ~S"""
      def init(_arg) do
        Supervisor.init([{Registry, keys: :duplicate}], strategy: :one_for_one)
      end
      """

      assert [%{meta: %{line: 2}}] = analyze(source)
    end

    test "flags a list passed to Supervisor.start_link/2" do
      source = ~S"""
      def start(_type, _args) do
        Supervisor.start_link([{DynamicSupervisor, strategy: :one_for_one}], strategy: :one_for_one)
      end
      """

      assert [%{meta: %{line: 2}}] = analyze(source)
    end

    test "flags a list piped into Supervisor.init/2" do
      source = ~S"""
      def init(_arg) do
        [{Task.Supervisor, max_restarts: 3}]
        |> Supervisor.init(strategy: :one_for_one)
      end
      """

      assert [%{meta: %{line: 2}}] = analyze(source)
    end

    test "reports a child once when the list is assigned and passed" do
      source = ~S"""
      def start(_type, _args) do
        Supervisor.start_link(children = [{Registry, keys: :unique}], strategy: :one_for_one)
      end
      """

      assert [%{meta: %{line: 2}}] = analyze(source)
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.Application do
        @moduledoc "Application supervisor."
        use Application

        @impl true
        def start(_type, _args) do
          children = [
            {Registry, keys: :unique},
            {Task.Supervisor, name: MyApp.TaskSupervisor}
          ]

          Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
        end
      end
      """

      assert [%{line: 8, severity: :high, confidence: :high}] =
               AnalyserFindings.for_rule(source, :unnamed_registry_or_dynamic_supervisor)
    end
  end

  describe "check/2 — not flagged" do
    test "ignores named children" do
      source = ~S"""
      children = [
        {Registry, keys: :unique, name: MyApp.Registry},
        {DynamicSupervisor, name: MyApp.Workers, strategy: :one_for_one},
        {Task.Supervisor, name: MyApp.Tasks},
        {Phoenix.PubSub, name: MyApp.PubSub}
      ]
      """

      assert analyze(source) == []
    end

    test "ignores options that are not a literal keyword list" do
      source = ~S"""
      children = [
        {Registry, registry_opts},
        {DynamicSupervisor, Keyword.put(opts, :strategy, :one_for_one)},
        {Task.Supervisor, [:not, :keywords]}
      ]
      """

      assert analyze(source) == []
    end

    test "ignores other modules without a name" do
      source = ~S"""
      children = [
        MyApp.Repo,
        {MyApp.Worker, interval: 5},
        {Task, fn -> :ok end},
        {Finch, pools: %{}}
      ]
      """

      assert analyze(source) == []
    end

    test "ignores child specs built another way" do
      source = ~S"""
      children = [
        Supervisor.child_spec({Registry, keys: :unique}, id: :a),
        Registry.child_spec(keys: :unique),
        %{id: :sup, start: {DynamicSupervisor, :start_link, [[strategy: :one_for_one]]}},
        {PartitionSupervisor, child_spec: DynamicSupervisor, name: MyApp.Partitions}
      ]
      """

      assert analyze(source) == []
    end

    test "ignores a list bound to another name or built with ++" do
      source = ~S"""
      modules = [Registry, DynamicSupervisor]
      children = base_children() ++ [{Registry, keys: :unique}]
      """

      assert analyze(source) == []
    end

    test "ignores start_link outside a children list" do
      source = ~S"""
      {:ok, pid} = DynamicSupervisor.start_link(strategy: :one_for_one)
      {:ok, _} = Registry.start_link(keys: :unique, name: MyApp.Registry)
      """

      assert analyze(source) == []
    end

    test "ignores Supervisor.init/2 given a variable" do
      assert analyze("Supervisor.init(specs, strategy: :one_for_one)") == []
    end
  end
end
