defmodule CredenceRules.Pattern.UnaliasedModuleUseTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.UnaliasedModuleUse

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    UnaliasedModuleUse.check(ast, [source: source] ++ opts)
  end

  describe "check/2 — flagged" do
    test "flags a fully-qualified module used 3+ times in one function" do
      source = ~S"""
      defmodule MyApp.Checker do
        def run(source_file) do
          Credo.SourceFile.prewalk(source_file, fn x, acc -> {x, acc} end, [])
          Credo.SourceFile.remove_metadata(pattern)
          Credo.SourceFile.remove_metadata(body)
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :unaliased_module_use
      assert issue.meta.name == "Credo.SourceFile"
      assert issue.meta.count == 3
    end

    test "flags one issue per module per function" do
      source = ~S"""
      defmodule MyApp.M do
        def run(x) do
          Credo.SourceFile.prewalk(x, &id/1, [])
          Credo.SourceFile.remove_metadata(x)
          Credo.SourceFile.remove_metadata(x)
          MyApp.Inner.Mod.a(x)
          MyApp.Inner.Mod.b(x)
          MyApp.Inner.Mod.c(x)
        end
      end
      """

      issues = analyze(source)
      assert [_, _] = issues
      assert Enum.map(issues, & &1.meta.name) |> Enum.sort() == ["Credo.SourceFile", "MyApp.Inner.Mod"]
    end

    test "respects min_count override" do
      source = ~S"""
      defmodule MyApp.M do
        def run(x) do
          Credo.SourceFile.a(x)
          Credo.SourceFile.b(x)
        end
      end
      """

      assert [] = analyze(source, min_count: 3)
      assert [_] = analyze(source, min_count: 2)
    end
  end

  describe "check/2 — not flagged" do
    test "ignores already-aliased modules" do
      source = ~S"""
      defmodule MyApp.Checker do
        alias Credo.SourceFile

        def run(source_file) do
          Credo.SourceFile.prewalk(source_file, &id/1, [])
          Credo.SourceFile.remove_metadata(pattern)
          Credo.SourceFile.remove_metadata(body)
        end
      end
      """

      assert [] = analyze(source)
    end

    test "ignores single-segment modules (Enum, String, …)" do
      source = ~S"""
      defmodule MyApp.M do
        def run(list) do
          Enum.map(list, &String.trim/1)
          Enum.filter(list, &String.contains?(&1, "x"))
          Enum.each(list, &String.upcase/1)
          Enum.count(list)
          Enum.reverse(list)
        end
      end
      """

      assert [] = analyze(source)
    end

    test "ignores modules with fewer uses than the threshold" do
      source = ~S"""
      defmodule MyApp.M do
        def run(x) do
          Credo.SourceFile.a(x)
          Credo.SourceFile.b(x)
        end
      end
      """

      assert [] = analyze(source)
    end

    test "ignores uses spread across multiple functions" do
      source = ~S"""
      defmodule MyApp.M do
        def a(x), do: Credo.SourceFile.a(x)
        def b(x), do: Credo.SourceFile.b(x)
        def c(x), do: Credo.SourceFile.c(x)
      end
      """

      assert [] = analyze(source)
    end
  end

  describe "check/2 — alias __MODULE__" do
    test "accepts `alias __MODULE__.Sub`" do
      source = ~S"""
      defmodule M do
        alias __MODULE__.Sub
        alias __MODULE__.{Other, Third}

        def f, do: Sub.a()
      end
      """

      {:ok, ast} = Code.string_to_quoted(source)
      assert [] = CredenceRules.Pattern.UnaliasedModuleUse.check(ast, source: source)
    end

    test "ignores a module whose last segment is a standard library module" do
      source = ~S"""
      defmodule MyApp.Session do
        def files(path) do
          MyApp.FileSystem.File.local(path)
          MyApp.FileSystem.File.resolve(path, "a")
          MyApp.FileSystem.File.resolve(path, "b")
          MyApp.FileSystem.Mount.find(path)
          MyApp.FileSystem.Mount.find(path)
          MyApp.FileSystem.Mount.find(path)
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.name == "MyApp.FileSystem.Mount"
    end

    test "ignores a module whose last segment another alias already uses" do
      source = ~S"""
      defmodule MyAppWeb.PodcastController do
        alias MyApp.{Episode, Podcast}
        alias MyApp.Accounts.User, as: Account

        def index(conn) do
          Policies.Admin.Podcast.index(conn)
          Policies.Admin.Podcast.show(conn)
          Policies.Admin.Podcast.edit(conn)
          Policies.Admin.Account.index(conn)
          Policies.Admin.Account.show(conn)
          Policies.Admin.Account.edit(conn)
          Policies.Admin.Feed.index(conn)
          Policies.Admin.Feed.show(conn)
          Policies.Admin.Feed.edit(conn)
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.name == "Policies.Admin.Feed"
    end

    test "ignores a module aliased through the multi-alias form" do
      source = ~S"""
      defmodule MyApp.Worker do
        alias MyApp.{Repo, Jobs.Queue}

        def run do
          MyApp.Jobs.Queue.pop()
          MyApp.Jobs.Queue.pop()
          MyApp.Jobs.Queue.pop()
        end
      end
      """

      assert [] = analyze(source)
    end

    test "flags a module whose last segment is Config" do
      source = ~S"""
      defmodule MyApp.Boot do
        def run do
          MyApp.Config.port!()
          MyApp.Config.secret!()
          MyApp.Config.log_level!()
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.name == "MyApp.Config"
    end
  end
end
