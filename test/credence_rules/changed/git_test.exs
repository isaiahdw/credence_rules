defmodule CredenceRules.Changed.GitTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Changed.{Diff, Git}
  alias CredenceRules.TestSupport.GitRepo

  @moduletag :tmp_dir

  defp repo(tmp_dir) do
    GitRepo.init(tmp_dir)
    GitRepo.write(tmp_dir, "lib/a.ex", "one\ntwo\nthree\n")
    GitRepo.commit_all(tmp_dir, "base")
    tmp_dir
  end

  describe "valid_ref?/1" do
    test "accepts branch, tag, remote and commit expressions" do
      for ref <- ["main", "origin/main", "v1.2.3", "HEAD~2", "abc1234", "feature/x@{upstream}"] do
        assert Git.valid_ref?(ref), ref
      end
    end

    test "rejects option-shaped, blank and whitespace-bearing refs" do
      for ref <- ["", "-x", "--output=/tmp/x", "main branch", "main\n", "a\tb", <<0>>, nil] do
        refute Git.valid_ref?(ref), inspect(ref)
      end
    end
  end

  describe "resolve_base/2" do
    test "resolves an explicit ref to its merge base with HEAD", %{tmp_dir: tmp_dir} do
      repo(tmp_dir)
      base_sha = GitRepo.git!(tmp_dir, ["rev-parse", "HEAD"])
      GitRepo.git!(tmp_dir, ["checkout", "--quiet", "-b", "feature"])
      GitRepo.write(tmp_dir, "lib/a.ex", "one\ntwo\nthree\nfour\n")
      GitRepo.commit_all(tmp_dir, "feature work")
      GitRepo.git!(tmp_dir, ["checkout", "--quiet", "main"])
      GitRepo.write(tmp_dir, "lib/b.ex", "main moved on\n")
      GitRepo.commit_all(tmp_dir, "main work")
      GitRepo.git!(tmp_dir, ["checkout", "--quiet", "feature"])

      assert Git.resolve_base("main", cd: tmp_dir) == {:ok, %{ref: "main", merge_base: base_sha}}
    end

    test "defaults to origin/main when it exists", %{tmp_dir: tmp_dir} do
      repo(tmp_dir)
      GitRepo.mark_origin_main(tmp_dir)
      sha = GitRepo.git!(tmp_dir, ["rev-parse", "HEAD"])

      assert Git.resolve_base(nil, cd: tmp_dir) == {:ok, %{ref: "origin/main", merge_base: sha}}
    end

    test "defaults to the branch origin/HEAD points at", %{tmp_dir: tmp_dir} do
      repo(tmp_dir)
      GitRepo.git!(tmp_dir, ["update-ref", "refs/remotes/origin/trunk", "HEAD"])
      GitRepo.git!(tmp_dir, ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk"])

      assert {:ok, %{ref: "origin/trunk"}} = Git.resolve_base(nil, cd: tmp_dir)
    end

    test "errors when no default base exists", %{tmp_dir: tmp_dir} do
      repo(tmp_dir)

      assert {:error, message} = Git.resolve_base(nil, cd: tmp_dir)
      assert message =~ "could not determine a default base"
      assert message =~ "--base <ref>"
    end

    test "errors on a ref git cannot resolve", %{tmp_dir: tmp_dir} do
      repo(tmp_dir)

      assert {:error, message} = Git.resolve_base("no-such-branch", cd: tmp_dir)
      assert message =~ ~s(unknown --base "no-such-branch")
    end

    test "errors on an option-shaped ref without running it", %{tmp_dir: tmp_dir} do
      repo(tmp_dir)

      assert {:error, message} = Git.resolve_base("--output=leak", cd: tmp_dir)
      assert message =~ ~s(invalid --base "--output=leak")
      refute File.exists?(Path.join(tmp_dir, "leak"))
    end

    test "errors when histories share no merge base", %{tmp_dir: tmp_dir} do
      repo(tmp_dir)
      GitRepo.git!(tmp_dir, ["checkout", "--quiet", "--orphan", "island"])
      GitRepo.commit_all(tmp_dir, "unrelated root")

      assert {:error, message} = Git.resolve_base("main", cd: tmp_dir)
      assert message =~ "no merge base between main and HEAD"
    end
  end

  describe "resolve_base/2 outside a repository" do
    # The system temp dir sits outside every repository; ExUnit's tmp_dir
    # is nested in this project's own checkout.
    setup do
      dir = Path.join(System.tmp_dir!(), "credence_rules_no_repo_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir}
    end

    test "errors with the directory name", %{dir: dir} do
      assert {:error, message} = Git.resolve_base("main", cd: dir)
      assert message =~ "needs a git repository"
      assert message =~ dir
    end
  end

  describe "diff/2" do
    test "covers committed, staged and unstaged edits since the revision", %{tmp_dir: tmp_dir} do
      repo(tmp_dir)
      base = GitRepo.git!(tmp_dir, ["rev-parse", "HEAD"])
      GitRepo.write(tmp_dir, "lib/committed.ex", "a\n")
      GitRepo.commit_all(tmp_dir, "more")
      GitRepo.write(tmp_dir, "lib/staged.ex", "b\n")
      GitRepo.git!(tmp_dir, ["add", "lib/staged.ex"])
      GitRepo.write(tmp_dir, "lib/a.ex", "one\nTWO\nthree\n")

      assert {:ok, diff} = Git.diff(base, cd: tmp_dir)

      assert Diff.parse(diff) == %{
               "lib/a.ex" => %{lines: [2..2], from: nil},
               "lib/committed.ex" => %{lines: [1..1], from: nil},
               "lib/staged.ex" => %{lines: [1..1], from: nil}
             }
    end

    test "reports renames, deletions and awkward file names in parseable form", %{tmp_dir: tmp_dir} do
      GitRepo.init(tmp_dir)
      body = Enum.map_join(1..20, "\n", &"line #{&1}") <> "\n"
      GitRepo.write(tmp_dir, "lib/moved_from.ex", body)
      GitRepo.write(tmp_dir, "lib/edited_from.ex", String.replace(body, "line", "row"))
      GitRepo.write(tmp_dir, "lib/gone.ex", "bye\n")
      GitRepo.write(tmp_dir, "lib/my file.ex", "x\n")
      GitRepo.write(tmp_dir, "lib/café.ex", "x\n")
      GitRepo.commit_all(tmp_dir, "base")

      GitRepo.git!(tmp_dir, ["mv", "lib/moved_from.ex", "lib/moved_to.ex"])
      GitRepo.git!(tmp_dir, ["mv", "lib/edited_from.ex", "lib/edited to.ex"])
      GitRepo.write(tmp_dir, "lib/edited to.ex", String.replace(body, "line", "row") <> "extra\n")
      GitRepo.git!(tmp_dir, ["rm", "--quiet", "lib/gone.ex"])
      GitRepo.write(tmp_dir, "lib/my file.ex", "x\ny\n")
      GitRepo.write(tmp_dir, "lib/café.ex", "z\n")
      GitRepo.git!(tmp_dir, ["add", "--all"])

      assert {:ok, diff} = Git.diff("HEAD", cd: tmp_dir)

      assert Diff.parse(diff) == %{
               "lib/edited to.ex" => %{lines: [21..21], from: "lib/edited_from.ex"},
               "lib/my file.ex" => %{lines: [2..2], from: nil},
               "lib/café.ex" => %{lines: [1..1], from: nil}
             }
    end

    test "reports paths relative to the directory it runs in", %{tmp_dir: tmp_dir} do
      GitRepo.init(tmp_dir)
      GitRepo.write(tmp_dir, "app/lib/a.ex", "one\n")
      GitRepo.write(tmp_dir, "other/b.ex", "one\n")
      GitRepo.commit_all(tmp_dir, "base")
      GitRepo.write(tmp_dir, "app/lib/a.ex", "two\n")
      GitRepo.write(tmp_dir, "other/b.ex", "two\n")

      assert {:ok, diff} = Git.diff("HEAD", cd: Path.join(tmp_dir, "app"))
      assert Diff.parse(diff) == %{"lib/a.ex" => %{lines: [1..1], from: nil}}
    end
  end

  describe "untracked/1" do
    test "lists untracked files and leaves out ignored ones", %{tmp_dir: tmp_dir} do
      repo(tmp_dir)
      GitRepo.write(tmp_dir, ".gitignore", "/_build/\n")
      GitRepo.commit_all(tmp_dir, "ignore")
      GitRepo.write(tmp_dir, "lib/new file.ex", "x\n")
      GitRepo.write(tmp_dir, "_build/out.ex", "x\n")

      assert Git.untracked(cd: tmp_dir) == {:ok, ["lib/new file.ex"]}
    end
  end

  describe "show/3" do
    test "returns the file contents at the revision", %{tmp_dir: tmp_dir} do
      repo(tmp_dir)
      GitRepo.write(tmp_dir, "lib/a.ex", "rewritten\n")

      assert Git.show("HEAD", "lib/a.ex", cd: tmp_dir) == {:ok, "one\ntwo\nthree\n"}
    end

    test "is :error for a file absent at the revision", %{tmp_dir: tmp_dir} do
      repo(tmp_dir)
      assert Git.show("HEAD", "lib/absent.ex", cd: tmp_dir) == :error
    end
  end
end
