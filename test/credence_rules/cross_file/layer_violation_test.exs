defmodule CredenceRules.CrossFile.LayerViolationTest do
  use ExUnit.Case, async: true

  alias CredenceRules.CrossFile.LayerViolation

  @layers [
    [web: ~r/^AppWeb\./],
    [accounts: ~r/^App\.Accounts(\.|$)/, billing: "^App\\.Billing(\\.|$)"],
    [data: [~r/^App\.Repo$/, ~r/^App\.Schemas\./]]
  ]

  defp file(path, source), do: {path, Code.string_to_quoted!(source)}

  defp check(files, opts \\ []) do
    LayerViolation.check(files, Keyword.merge([layers: @layers, forbidden_edges: []], opts))
  end

  defp downward_files do
    [
      file("web.ex", "defmodule AppWeb.Page do\n  def x, do: App.Accounts.Users.list()\nend\n"),
      file("users.ex", "defmodule App.Accounts.Users do\n  def list, do: App.Repo.all()\nend\n"),
      file("repo.ex", "defmodule App.Repo do\n  def all, do: []\nend\n")
    ]
  end

  describe "check/2 — upward dependency" do
    test "flags a lower layer depending on a higher one" do
      files = [
        file("user.ex", ~S"""
        defmodule App.Schemas.User do
          def changeset(user) do
            AppWeb.Gettext.validate(user)
          end
        end
        """),
        file("gettext.ex", "defmodule AppWeb.Gettext do\n  def validate(u), do: u\nend\n")
      ]

      assert [issue] = check(files)
      assert issue.rule == :layer_violation

      assert %{
               kind: :upward_dependency,
               source: "App.Schemas.User",
               target: "AppWeb.Gettext",
               path: "user.ex",
               line: 3
             } = issue.meta

      assert issue.message =~ "layer `data`"
      assert issue.message =~ "layer `web`"
    end

    test "reports each module pair once" do
      files = [
        file("user.ex", ~S"""
        defmodule App.Schemas.User do
          def a(u), do: AppWeb.Gettext.validate(u)
          def b(u), do: AppWeb.Gettext.validate(u)
        end
        """),
        file("gettext.ex", "defmodule AppWeb.Gettext do\n  def validate(u), do: u\nend\n")
      ]

      assert [%{meta: %{line: 2}}] = check(files)
    end

    test "accepts a flat keyword list as one layer per tier" do
      files = [
        file("repo.ex", "defmodule App.Repo do\n  def x, do: AppWeb.Page.y()\nend\n"),
        file("page.ex", "defmodule AppWeb.Page do\n  def y, do: :ok\nend\n")
      ]

      assert [%{meta: %{kind: :upward_dependency}}] =
               check(files, layers: [web: ~r/^AppWeb\./, data: ~r/^App\.Repo$/])
    end

    test "skips a pair that forbidden_module_dependency reports" do
      files = [
        file("repo.ex", "defmodule App.Repo do\n  def x, do: AppWeb.Page.y()\nend\n"),
        file("page.ex", "defmodule AppWeb.Page do\n  def y, do: :ok\nend\n")
      ]

      assert [_] = check(files)
      assert [] = check(files, forbidden_edges: [{~r/^App\./, ~r/^AppWeb\./}])

      assert [_] =
               check(files, forbidden_edges: [{~r/^App\./, ~r/^AppWeb\./, except: ~r/Repo$/}])
    end
  end

  describe "check/2 — layer cycle" do
    test "flags sibling layers that depend on each other through different modules" do
      files = [
        file("signup.ex", "defmodule App.Accounts.Signup do\n  def x, do: App.Billing.Plans.y()\nend\n"),
        file("plans.ex", "defmodule App.Billing.Plans do\n  def y, do: :ok\nend\n"),
        file("invoices.ex", "defmodule App.Billing.Invoices do\n  def z, do: App.Accounts.Users.w()\nend\n"),
        file("users.ex", "defmodule App.Accounts.Users do\n  def w, do: :ok\nend\n")
      ]

      assert [issue] = check(files)
      assert %{kind: :layer_cycle, cycle: ["accounts", "billing"], line: nil} = issue.meta
      assert issue.meta.path == "signup.ex"
      assert issue.message =~ "`App.Accounts.Signup` → `App.Billing.Plans`"
      assert issue.message =~ "`App.Billing.Invoices` → `App.Accounts.Users`"
    end

    test "leaves a module-level cycle to circular_module_dependency" do
      files = [
        file("users.ex", "defmodule App.Accounts.Users do\n  def x, do: App.Billing.Plans.y()\nend\n"),
        file("plans.ex", "defmodule App.Billing.Plans do\n  def y, do: App.Accounts.Users.x()\nend\n")
      ]

      assert [] = check(files)
    end

    test "allows a one-way dependency between sibling layers" do
      files = [
        file("signup.ex", "defmodule App.Accounts.Signup do\n  def x, do: App.Billing.Plans.y()\nend\n"),
        file("plans.ex", "defmodule App.Billing.Plans do\n  def y, do: :ok\nend\n")
      ]

      assert [] = check(files)
    end
  end

  describe "check/2 — unlayered module" do
    test "flags modules outside every layer when :require_layer is set" do
      files = downward_files() ++ [file("util.ex", "defmodule App.Util do\n  def x, do: :ok\nend\n")]

      assert [] = check(files)
      assert [issue] = check(files, require_layer: true)
      assert %{kind: :unlayered_module, source: "App.Util", path: "util.ex"} = issue.meta
    end

    test "honours :exclude_modules given as atoms or strings" do
      files = downward_files() ++ [file("util.ex", "defmodule App.Util do\n  def x, do: :ok\nend\n")]

      assert [] = check(files, require_layer: true, exclude_modules: [App.Util])
      assert [] = check(files, require_layer: true, exclude_modules: ["App.Util"])
    end

    test "an excluded module belongs to no layer" do
      files = [
        file("repo.ex", "defmodule App.Repo do\n  def x, do: AppWeb.Page.y()\nend\n"),
        file("page.ex", "defmodule AppWeb.Page do\n  def y, do: :ok\nend\n")
      ]

      assert [] = check(files, exclude_modules: [App.Repo])
    end
  end

  describe "check/2 — not flagged" do
    test "reports nothing when no layers are configured" do
      files = [
        file("repo.ex", "defmodule App.Repo do\n  def x, do: AppWeb.Page.y()\nend\n"),
        file("page.ex", "defmodule AppWeb.Page do\n  def y, do: :ok\nend\n")
      ]

      assert [] = LayerViolation.check(files, [])
      assert [] = LayerViolation.check(files, layers: [])
    end

    test "allows dependencies that point down the stack" do
      assert [] = check(downward_files(), require_layer: true)
    end

    test "ignores dependencies inside one layer" do
      files = [
        file("a.ex", "defmodule App.Accounts.A do\n  def x, do: App.Accounts.B.y()\nend\n"),
        file("b.ex", "defmodule App.Accounts.B do\n  def y, do: :ok\nend\n")
      ]

      assert [] = check(files)
    end

    test "drops excluded paths before building the graph" do
      files = [
        file("lib/generated/repo.ex", "defmodule App.Repo do\n  def x, do: AppWeb.Page.y()\nend\n"),
        file("lib/page.ex", "defmodule AppWeb.Page do\n  def y, do: :ok\nend\n")
      ]

      assert [_] = check(files)
      assert [] = check(files, exclude_paths: ["lib/generated/"])
    end
  end

  describe "check/2 — configuration" do
    test "raises on a malformed :layers entry" do
      assert_raise ArgumentError, ~r/layer_violation/, fn ->
        check([], layers: [web: :not_a_pattern])
      end

      assert_raise ArgumentError, ~r/layer_violation/, fn ->
        check([], layers: ["web"])
      end
    end

    test "matches Sourceror-parsed files" do
      source = "defmodule App.Repo do\n  def x, do: AppWeb.Page.y()\nend\n"

      files = [
        {"repo.ex", Sourceror.parse_string!(source)},
        {"page.ex", Sourceror.parse_string!("defmodule AppWeb.Page do\n  def y, do: :ok\nend\n")}
      ]

      assert [%{meta: %{kind: :upward_dependency, line: 2}}] = check(files)
    end
  end
end
