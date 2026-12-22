defmodule CredenceRules.ChangedTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Changed

  defmodule FakeGit do
    @behaviour CredenceRules.Changed.Git

    @impl true
    def resolve_base(nil, _opts), do: {:ok, %{ref: "origin/main", merge_base: "abc123"}}
    def resolve_base("missing", _opts), do: {:error, "unknown --base \"missing\""}
    def resolve_base(ref, _opts), do: {:ok, %{ref: ref, merge_base: "abc123"}}

    @impl true
    def diff("abc123", _opts) do
      {:ok,
       """
       diff --git a/lib/a.ex b/lib/a.ex
       --- a/lib/a.ex
       +++ b/lib/a.ex
       @@ -4,0 +5,2 @@
       +one
       +two
       """}
    end

    @impl true
    def untracked(_opts), do: {:ok, ["lib/fresh.ex"]}

    @impl true
    def show(_rev, _path, _opts), do: :error
  end

  defp changed do
    Changed.new(
      "origin/main",
      "abc123",
      %{
        "lib/a.ex" => %{lines: [5..6, 20..20], from: nil},
        "lib/trimmed.ex" => %{lines: [], from: nil},
        "lib/moved.ex" => %{lines: [1..1], from: "lib/before.ex"}
      },
      ["lib/fresh.ex"]
    )
  end

  describe "load/2" do
    test "combines the resolved base, the parsed diff and untracked files" do
      assert {:ok, %Changed{base: "origin/main", merge_base: "abc123", files: files}} =
               Changed.load(nil, git: FakeGit)

      assert files == %{
               "lib/a.ex" => %{lines: [5..6], from: nil},
               "lib/fresh.ex" => %{lines: :all, from: nil}
             }
    end

    test "keeps the ref the caller named" do
      assert {:ok, %Changed{base: "v1.0"}} = Changed.load("v1.0", git: FakeGit)
    end

    test "returns the git error" do
      assert Changed.load("missing", git: FakeGit) == {:error, "unknown --base \"missing\""}
    end
  end

  describe "line_changed?/3" do
    test "is true inside a hunk and false outside it" do
      assert Changed.line_changed?(changed(), "lib/a.ex", 5)
      assert Changed.line_changed?(changed(), "lib/a.ex", 6)
      assert Changed.line_changed?(changed(), "lib/a.ex", 20)
      refute Changed.line_changed?(changed(), "lib/a.ex", 4)
      refute Changed.line_changed?(changed(), "lib/a.ex", 7)
    end

    test "is true for every line of an untracked file" do
      assert Changed.line_changed?(changed(), "lib/fresh.ex", 1)
      assert Changed.line_changed?(changed(), "lib/fresh.ex", 4000)
    end

    test "is false for an unchanged file and for a missing line" do
      refute Changed.line_changed?(changed(), "lib/other.ex", 5)
      refute Changed.line_changed?(changed(), "lib/a.ex", nil)
    end

    test "matches an absolute path against the cwd-relative diff path" do
      assert Changed.line_changed?(changed(), Path.expand("lib/a.ex"), 5)
    end
  end

  describe "file_changed?/2" do
    test "is true for a file whose hunks only delete lines" do
      assert Changed.file_changed?(changed(), "lib/trimmed.ex")
      refute Changed.line_changed?(changed(), "lib/trimmed.ex", 1)
    end

    test "is false for an unchanged file and for a missing path" do
      refute Changed.file_changed?(changed(), "lib/other.ex")
      refute Changed.file_changed?(changed(), nil)
    end
  end

  test "changed_paths/2 keeps the changed files in their given order" do
    paths = ["lib/a.ex", "lib/fresh.ex", "lib/other.ex", "lib/trimmed.ex"]
    assert Changed.changed_paths(changed(), paths) == ["lib/a.ex", "lib/fresh.ex", "lib/trimmed.ex"]
  end

  test "previous_path/2 is the rename source, or the path itself" do
    assert Changed.previous_path(changed(), "lib/moved.ex") == "lib/before.ex"
    assert Changed.previous_path(changed(), "lib/a.ex") == "lib/a.ex"
  end

  describe "keep_per_file/2" do
    test "keeps findings whose line is changed" do
      findings = [
        %{rule: :on_hunk, path: "lib/a.ex", line: 5},
        %{rule: :off_hunk, path: "lib/a.ex", line: 9},
        %{rule: :fresh, path: "lib/fresh.ex", line: 77},
        %{rule: :elsewhere, path: "lib/other.ex", line: 5},
        %{rule: :deletion_only, path: "lib/trimmed.ex", line: 1}
      ]

      assert findings |> then(&Changed.keep_per_file(changed(), &1)) |> Enum.map(& &1.rule) ==
               [:on_hunk, :fresh]
    end

    test "keeps a line-less finding when its file is changed" do
      findings = [
        %{rule: :analyse_crashed, path: "lib/trimmed.ex", line: nil},
        %{rule: :analyse_crashed, path: "lib/other.ex", line: nil}
      ]

      assert [%{path: "lib/trimmed.ex"}] = Changed.keep_per_file(changed(), findings)
    end
  end

  describe "keep_cross_file/2" do
    test "keeps findings attached to a changed file, whatever their line" do
      findings = [
        %{rule: :hub_module, path: "lib/a.ex", line: nil},
        %{rule: :cross_file_duplicate_block, path: "lib/a.ex", line: 300},
        %{rule: :module_cycle, path: "lib/trimmed.ex", line: nil},
        %{rule: :hub_module, path: "lib/other.ex", line: nil},
        %{rule: :hub_module, path: nil, line: nil}
      ]

      assert findings |> then(&Changed.keep_cross_file(changed(), &1)) |> Enum.map(& &1.rule) ==
               [:hub_module, :cross_file_duplicate_block, :module_cycle]
    end

    test "keeps a finding attached to an unchanged file when it involves a changed one" do
      findings = [
        %{
          rule: :cross_file_duplicate_block,
          path: "lib/other.ex",
          meta: %{files: ["lib/other.ex", "lib/a.ex"]}
        },
        %{rule: :circular_module_dependency, path: "lib/other.ex", meta: %{involved_files: ["lib/a.ex"]}},
        %{
          rule: :cross_file_duplicate_block,
          path: "lib/other.ex",
          meta: %{files: ["lib/other.ex", "lib/more.ex"]}
        }
      ]

      assert [%{meta: %{files: [_, "lib/a.ex"]}}, %{rule: :circular_module_dependency}] =
               Changed.keep_cross_file(changed(), findings)
    end

    test "keeps a doc_false_on_public_function finding when its line is changed" do
      findings = [
        %{rule: :doc_false_on_public_function, path: "lib/a.ex", line: 5},
        %{rule: :doc_false_on_public_function, path: "lib/a.ex", line: 9},
        %{rule: :doc_false_on_public_function, path: "lib/fresh.ex", line: 40},
        %{rule: :doc_false_on_public_function, path: "lib/other.ex", line: 5}
      ]

      assert findings |> then(&Changed.keep_cross_file(changed(), &1)) |> Enum.map(&{&1.path, &1.line}) ==
               [{"lib/a.ex", 5}, {"lib/fresh.ex", 40}]
    end

    test "keeps a crashed-rule finding on an unchanged file" do
      findings = [%{rule: :cross_file_rule_crashed, path: "lib/other.ex", line: nil}]
      assert Changed.keep_cross_file(changed(), findings) == findings
    end
  end
end
