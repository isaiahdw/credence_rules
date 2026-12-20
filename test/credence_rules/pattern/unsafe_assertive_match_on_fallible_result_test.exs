defmodule CredenceRules.Pattern.UnsafeAssertiveMatchOnFallibleResultTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.UnsafeAssertiveMatchOnFallibleResult

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    UnsafeAssertiveMatchOnFallibleResult.check(ast, [source: source] ++ opts)
  end

  describe "check/2 — flagged" do
    test "{:ok, _} = Repo.insert(_)" do
      source = ~S"""
      defmodule M do
        def import_user(attrs) do
          {:ok, user} = Repo.insert(changeset(attrs))
          user
        end
      end
      """

      assert [_] = analyze(source)
    end

    test "{:ok, _} = Jason.decode(_)" do
      source = ~S"""
      defmodule M do
        def parse(json) do
          {:ok, body} = Jason.decode(json)
          body
        end
      end
      """

      assert [_] = analyze(source)
    end

    test "{:ok, _} = File.read(_)" do
      source = ~S"""
      defmodule M do
        def load(path) do
          {:ok, contents} = File.read(path)
          contents
        end
      end
      """

      assert [_] = analyze(source)
    end

    test "multiple flagged assignments in one function" do
      source = ~S"""
      defmodule M do
        def chain(json, path) do
          {:ok, body} = Jason.decode(json)
          {:ok, file} = File.read(path)
          {body, file}
        end
      end
      """

      assert length(analyze(source)) == 2
    end

    test "{:ok, _} = HTTPoison.get(_)" do
      source = ~S"""
      defmodule M do
        def fetch(url) do
          {:ok, resp} = HTTPoison.get(url)
          resp.body
        end
      end
      """

      assert [_] = analyze(source)
    end

    test "honours :fallible_calls opt" do
      source = ~S"""
      defmodule M do
        def fetch(url) do
          {:ok, resp} = MyApp.Client.fetch(url)
          resp
        end
      end
      """

      # Default list doesn't include MyApp.Client.fetch
      assert [] = analyze(source)

      # Add it → flagged
      assert [_] = analyze(source, fallible_calls: ["MyApp.Client.fetch"])
    end
  end

  describe "check/2 — not flagged" do
    test "bang-suffix function (intentional crash convention)" do
      source = ~S"""
      defmodule M do
        def decode!(json) do
          {:ok, body} = Jason.decode(json)
          body
        end
      end
      """

      assert [] = analyze(source)
    end

    test "ExUnit test file (`assert {:ok, _} = ...` pattern)" do
      source = ~S"""
      defmodule MyTest do
        use ExUnit.Case

        test "creates a user" do
          {:ok, user} = Repo.insert(changeset(attrs))
          assert user.id
        end
      end
      """

      assert [] = analyze(source)
    end

    test "ExUnit.CaseTemplate also skips" do
      source = ~S"""
      defmodule M.Case do
        use ExUnit.CaseTemplate

        def setup_user do
          {:ok, user} = Repo.insert(changeset())
          user
        end
      end
      """

      assert [] = analyze(source)
    end

    test "inside case (not top-level assignment)" do
      source = ~S"""
      defmodule M do
        def go(json) do
          case some_check() do
            true ->
              # This assertive match isn't at the function's top level —
              # the rule only walks function-body statements.
              {:ok, body} = Jason.decode(json)
              body
            false -> :skip
          end
        end
      end
      """

      # Currently the rule walks top-level statements only, so this
      # NESTED match isn't flagged. (Future: extend to flag in
      # arbitrary positions.)
      assert [] = analyze(source)
    end

    test "case branching (correct shape)" do
      source = ~S"""
      defmodule M do
        def parse(json) do
          case Jason.decode(json) do
            {:ok, body} -> body
            {:error, _} -> nil
          end
        end
      end
      """

      assert [] = analyze(source)
    end

    test "with chain (correct shape)" do
      source = ~S"""
      defmodule M do
        def parse(json) do
          with {:ok, body} <- Jason.decode(json),
               {:ok, user} <- build_user(body) do
            {:ok, user}
          end
        end
      end
      """

      assert [] = analyze(source)
    end

    test "unknown call (not in fallible list)" do
      source = ~S"""
      defmodule M do
        def parse(s) do
          {:ok, parts} = MyApp.Parser.parse(s)
          parts
        end
      end
      """

      assert [] = analyze(source)
    end

    test "plain code" do
      assert [] = analyze("x = 1")
    end
  end

  describe "check/2 — Repo.transaction" do
    test "ignores the function form" do
      source = ~S"""
      defmodule M do
        def update_all(rows) do
          {:ok, count} = Repo.transaction(fn -> update(rows) end)
          {:ok, _} = Repo.transaction(&sweep/0, timeout: 5_000)
          count
        end
      end
      """

      assert analyze(source) == []
    end

    test "flags the Ecto.Multi form" do
      source = ~S"""
      defmodule M do
        def update_all(multi) do
          {:ok, changes} = Repo.transaction(multi)
          changes
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.message =~ "name the function `update_all!`"
      refute issue.message =~ "Repo.transaction!"
    end
  end

  describe "check/2 — message" do
    test "names the bang variant with its arity" do
      source = ~S"""
      defmodule M do
        def load(path, changeset) do
          {:ok, data} = File.read(path)
          {:ok, file} = File.open(path, [:write])
          {:ok, person} = Repo.update(changeset)
          {data, file, person}
        end
      end
      """

      assert [read, open, update] = analyze(source)
      assert read.message =~ "call `File.read!/1`"
      assert open.message =~ "call `File.open!/2`"
      assert update.message =~ "call `Repo.update!/1`"
      assert read.message =~ "returns `{:error, _}`"
    end

    test "describes an `{:error, _}` match without a bang variant" do
      source = ~S"""
      defmodule M do
        def reject(changeset) do
          {:error, changeset} = Repo.insert(changeset)
          changeset
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.message =~ "`{:error, _} = Repo.insert(changeset)`"
      assert issue.message =~ "returns `{:ok, _}`"
      refute issue.message =~ "Repo.insert!"
    end

    test "offers no bang variant for a configured call" do
      source = ~S"""
      defmodule M do
        def sync(id) do
          {:ok, body} = MyApp.Client.fetch(id)
          body
        end
      end
      """

      assert [issue] = analyze(source, fallible_calls: ["MyApp.Client.fetch"])
      assert issue.message =~ "name the function `sync!`"
    end
  end

  describe "check/2 — test files" do
    @factory ~S"""
    defmodule MyApp.Factory do
      def insert_user(attrs) do
        {:ok, user} = Repo.insert(changeset(attrs))
        user
      end
    end
    """

    test "ignores a file under test" do
      assert analyze(@factory, source_path: "test/support/factory.ex") == []
    end

    test "flags the same module under lib" do
      assert [_] = analyze(@factory, source_path: "lib/my_app/factory.ex")
    end
  end
end
