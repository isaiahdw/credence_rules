defmodule CredenceRules.CrossFile.HubModuleTest do
  use ExUnit.Case, async: true

  alias CredenceRules.CrossFile.HubModule

  defp file(path, source), do: {path, Code.string_to_quoted!(source)}

  describe "check/2 — flagged" do
    test "flags a module with fan-in above threshold" do
      # 6 modules depend on Hub; threshold lowered to 5 so it fires.
      files = [
        file("hub.ex", "defmodule Hub do\n  def shared, do: :ok\nend\n")
        | for n <- ~w(A B C D E F) do
            file(
              "#{String.downcase(n)}.ex",
              "defmodule #{n} do\n  def go, do: Hub.shared()\nend\n"
            )
          end
      ]

      # max_vocab_loc: 0, max_leaf_fan_out: -1 disables the tiny-module exemption so this
      # test isolates fan-in detection.
      assert [issue] = HubModule.check(files, max_fan_in: 5, max_vocab_loc: 0, max_leaf_fan_out: -1)
      assert issue.rule == :hub_module
      assert issue.meta.fan_in == 6
    end

    test "flags multiple hubs when multiple exceed threshold" do
      files =
        [
          file("hub1.ex", "defmodule Hub1 do\n  def x, do: :ok\nend\n"),
          file("hub2.ex", "defmodule Hub2 do\n  def x, do: :ok\nend\n")
        ] ++
          for n <- ~w(A B C D E F) do
            file(
              "#{String.downcase(n)}.ex",
              "defmodule #{n} do\n  def go do\n  Hub1.x()\n  Hub2.x()\n  end\nend\n"
            )
          end

      issues = HubModule.check(files, max_fan_in: 5, max_vocab_loc: 0, max_leaf_fan_out: -1)
      assert [_, _] = issues
    end
  end

  describe "check/2 — not flagged" do
    test "ignores modules below threshold" do
      files = [
        file("hub.ex", "defmodule Hub do\n  def shared, do: :ok\nend\n")
        | for n <- ~w(A B C) do
            file(
              "#{String.downcase(n)}.ex",
              "defmodule #{n} do\n  def go, do: Hub.shared()\nend\n"
            )
          end
      ]

      # fan_in=3, default threshold=15 → no fire.
      assert [] = HubModule.check(files, [])
    end

    test "ignores leaf modules with no dependents" do
      files = [
        file("a.ex", "defmodule A do\n  def go, do: :ok\nend\n")
      ]

      assert [] = HubModule.check(files, [])
    end

    test "honours :exclude_modules opt (atom form)" do
      files = [
        file("hub.ex", "defmodule Hub do\n  def shared, do: :ok\nend\n")
        | for n <- ~w(A B C D E F) do
            file(
              "#{String.downcase(n)}.ex",
              "defmodule #{n} do\n  def go, do: Hub.shared()\nend\n"
            )
          end
      ]

      # Without exclusion: fires (max_vocab_loc: 0, max_leaf_fan_out: -1 isolates exclusion).
      assert [_] = HubModule.check(files, max_fan_in: 5, max_vocab_loc: 0, max_leaf_fan_out: -1)
      # With exclusion: skipped.
      assert [] =
               HubModule.check(files,
                 max_fan_in: 5,
                 max_vocab_loc: 0,
                 max_leaf_fan_out: -1,
                 exclude_modules: [Hub]
               )
    end

    test ":exclude_modules accepts string form too" do
      files = [
        file("hub.ex", "defmodule Hub do\n  def shared, do: :ok\nend\n")
        | for n <- ~w(A B C D E F) do
            file(
              "#{String.downcase(n)}.ex",
              "defmodule #{n} do\n  def go, do: Hub.shared()\nend\n"
            )
          end
      ]

      assert [] =
               HubModule.check(files,
                 max_fan_in: 5,
                 max_vocab_loc: 0,
                 max_leaf_fan_out: -1,
                 exclude_modules: ["Hub"]
               )
    end

    test "ignores a tiny stable-vocabulary module despite high fan-in" do
      # `NodeId` is a small value type — high fan-in by design, no
      # accumulated logic. Auto-exempt under the default vocab-loc gate.
      nodeid =
        file(
          "node_id.ex",
          "defmodule NodeId do\n  defstruct [:value]\n  def parse(s), do: %__MODULE__{value: s}\nend\n"
        )

      deps =
        for n <- ~w(A B C D E F),
            do:
              file("#{String.downcase(n)}.ex", "defmodule #{n} do\n  def go, do: NodeId.parse(\"x\")\nend\n")

      assert [] = HubModule.check([nodeid | deps], max_fan_in: 5)
    end

    test "flags a large hub above :max_vocab_loc" do
      body = Enum.map_join(1..30, "\n", fn i -> "  def f#{i}(x), do: x" end)
      hub = file("hub.ex", "defmodule Hub do\n#{body}\nend\n")

      deps =
        for n <- ~w(A B C D E F),
            do: file("#{String.downcase(n)}.ex", "defmodule #{n} do\n  def go, do: Hub.f1(1)\nend\n")

      files = [hub | deps]

      # ~30 LOC > vocab threshold of 10 → flagged; raise the threshold → exempt.
      assert [_] = HubModule.check(files, max_fan_in: 5, max_vocab_loc: 10, max_leaf_fan_out: -1)
      assert [] = HubModule.check(files, max_fan_in: 5, max_vocab_loc: 200)
    end
  end

  describe "check/2 — exclude_paths" do
    test "excluded dependants stop counting toward fan-in" do
      # Generated modules referencing a shared struct inflate its fan-in
      # without saying anything about the module's design.
      files = [
        file("hub.ex", "defmodule Hub do\n  def shared, do: :ok\nend\n")
        | for n <- ~w(A B C D E F) do
            file(
              "lib/generated/#{String.downcase(n)}.ex",
              "defmodule #{n} do\n  def go, do: Hub.shared()\nend\n"
            )
          end
      ]

      assert [_] = HubModule.check(files, max_fan_in: 5, max_vocab_loc: 0, max_leaf_fan_out: -1)

      assert [] =
               HubModule.check(files,
                 max_fan_in: 5,
                 max_vocab_loc: 0,
                 max_leaf_fan_out: -1,
                 exclude_paths: ["lib/generated/"]
               )
    end
  end

  describe "check/2 — hubs by design" do
    defp hub_with_dependants(path, body) do
      [
        file(path, "defmodule Hub do\n#{body}\n  def shared, do: :ok\nend\n")
        | for n <- ~w(A B C D E F) do
            file("lib/#{String.downcase(n)}.ex", "defmodule #{n} do\n  def go, do: Hub.shared()\nend\n")
          end
      ]
    end

    test "the same module with no such role is flagged at its defmodule line" do
      files = hub_with_dependants("lib/hub.ex", "")

      assert [issue] = HubModule.check(files, max_fan_in: 5, max_vocab_loc: 0, max_leaf_fan_out: -1)
      assert issue.meta.line == 1
    end

    for {label, body} <- [
          {"use Ecto.Schema", "  use Ecto.Schema"},
          {"a schema block under a project macro",
           "  use MyApp.Schema\n  schema \"hubs\" do\n    field :name, :string\n  end"},
          {"an embedded_schema block",
           "  use MyApp.Schema\n  embedded_schema do\n    field :name, :string\n  end"},
          {"use ExUnit.CaseTemplate", "  use ExUnit.CaseTemplate"},
          {"use Phoenix.Endpoint", "  use Phoenix.Endpoint, otp_app: :my_app"},
          {"use Phoenix.Router", "  use Phoenix.Router"}
        ] do
      test "ignores a hub with #{label}" do
        files = hub_with_dependants("lib/hub.ex", unquote(body))

        assert [] = HubModule.check(files, max_fan_in: 5, max_vocab_loc: 0, max_leaf_fan_out: -1)
      end
    end

    test "ignores a schema block in a Sourceror AST" do
      source =
        "defmodule Hub do\n  use MyApp.Schema\n  schema \"hubs\" do\n    field :name, :string\n  end\nend\n"

      [_hub | dependants] = hub_with_dependants("lib/hub.ex", "")
      files = [{"lib/hub.ex", Sourceror.parse_string!(source)} | dependants]

      assert [] = HubModule.check(files, max_fan_in: 5, max_vocab_loc: 0, max_leaf_fan_out: -1)
    end

    test "ignores test support" do
      files = hub_with_dependants("test/support/hub.ex", "")

      assert [] = HubModule.check(files, max_fan_in: 5, max_vocab_loc: 0, max_leaf_fan_out: -1)
    end
  end

  describe "check/2 — modules without application logic" do
    # A hub that calls into the project modules named in `deps`.
    defp hub_calling(deps, body \\ "") do
      calls = Enum.map_join(deps, "\n", fn dep -> "  def call_#{String.downcase(dep)}, do: #{dep}.go()" end)

      [file("lib/hub.ex", "defmodule Hub do\n#{body}\n#{calls}\n  def shared, do: :ok\nend\n")] ++
        for(dep <- deps, do: file("lib/dep_#{dep}.ex", "defmodule #{dep} do\n  def go, do: :ok\nend\n")) ++
        for n <- ~w(A B C D E F) do
          file("lib/#{String.downcase(n)}.ex", "defmodule #{n} do\n  def go, do: Hub.shared()\nend\n")
        end
    end

    @opts [max_fan_in: 5, max_vocab_loc: 0]

    test "flags a hub that calls into two project modules" do
      assert [issue] = HubModule.check(hub_calling(~w(Billing Accounts)), @opts)
      assert issue.message =~ "`Hub`"
    end

    test "ignores a hub that depends on no project module" do
      assert [] = HubModule.check(hub_calling([]), @opts)
    end

    test "ignores a hub that depends on one project module" do
      assert [] = HubModule.check(hub_calling(~w(Billing)), @opts)
    end

    test ":max_leaf_fan_out sets how many dependencies a leaf may have" do
      files = hub_calling(~w(Billing Accounts))

      assert [] = HubModule.check(files, @opts ++ [max_leaf_fan_out: 2])
      assert [_] = HubModule.check(hub_calling(~w(Billing)), @opts ++ [max_leaf_fan_out: 0])
    end

    test "does not count an endpoint or router as a dependency" do
      files =
        hub_calling(~w(Billing), "  def url, do: MyWeb.Router.Helpers.page_url(MyWeb.Endpoint, :index)") ++
          [
            file(
              "lib/endpoint.ex",
              "defmodule MyWeb.Endpoint do\n  use Phoenix.Endpoint, otp_app: :my\nend\n"
            ),
            file("lib/router.ex", "defmodule MyWeb.Router do\n  use Phoenix.Router\nend\n")
          ]

      assert [] = HubModule.check(files, @opts)
    end

    test "ignores a plain struct module" do
      assert [] = HubModule.check(hub_calling(~w(Billing Accounts), "  defstruct [:id, :name]"), @opts)
    end

    test "flags a struct module that is a process owner" do
      body = "  use GenServer\n  defstruct [:id, :name]"

      assert [_] = HubModule.check(hub_calling(~w(Billing Accounts), body), @opts)
    end

    test "ignores a module that defines no functions" do
      hub =
        file(
          "lib/hub.ex",
          "defmodule Hub do\n  alias Billing\n  alias Accounts\n  @type t :: {Billing.t(), Accounts.t()}\nend\n"
        )

      [_hub | rest] = hub_calling(~w(Billing Accounts))

      assert [] = HubModule.check([hub | rest], @opts)
    end

    test "ignores a module whose public functions mostly read the environment" do
      body = """
        def port, do: Application.fetch_env!(:my_app, :port)
        def host, do: System.get_env("HOST")
        def mode, do: Application.get_env(:my_app, :mode, :dev)
        def pool, do: Application.get_env(:my_app, :pool)
        def name, do: System.fetch_env!("NAME")
      """

      assert [] = HubModule.check(hub_calling(~w(Billing Accounts), body), @opts)
    end

    test "flags a module where one function among several reads the environment" do
      body = "  def port, do: Application.fetch_env!(:my_app, :port)"

      assert [_] = HubModule.check(hub_calling(~w(Billing Accounts), body), @opts)
    end
  end
end
