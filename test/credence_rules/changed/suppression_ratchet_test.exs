defmodule CredenceRules.Changed.SuppressionRatchetTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Changed
  alias CredenceRules.Changed.SuppressionRatchet

  defmodule FakeGit do
    @behaviour CredenceRules.Changed.Git

    @impl true
    def resolve_base(ref, _opts), do: {:ok, %{ref: ref, merge_base: "abc123"}}

    @impl true
    def diff(_rev, _opts), do: {:ok, ""}

    @impl true
    def untracked(_opts), do: {:ok, []}

    @impl true
    def show("abc123", path, opts), do: Map.fetch(Keyword.fetch!(opts, :previous), path)
  end

  defp every_line, do: fn _line -> true end

  describe "added/3" do
    test "reports a directive that the previous source lacks" do
      previous = "x = 1\n"
      current = "# credence:some_rule — bounded input\nx = 1\n"

      assert [%{scope: :line, line: 1, rules: ["some_rule"], reason: "bounded input"}] =
               SuppressionRatchet.added(current, previous, every_line())
    end

    test "reports file-scope directives" do
      current = "# credence-file:some_rule — generated module\ndefmodule A do\nend\n"

      assert [%{scope: :file, line: 1}] = SuppressionRatchet.added(current, "", every_line())
    end

    test "ignores a directive on a line that is not changed" do
      previous = "# credence:some_rule — bounded input\nx = 1\n"
      current = "# credence:some_rule — bounded input\nx = 1\ny = 2\n"

      assert SuppressionRatchet.added(current, previous, &(&1 == 3)) == []
    end

    test "ignores a directive that moved within the file" do
      previous = "# credence:some_rule — bounded input\nx = 1\n"
      current = "y = 2\n# credence:some_rule — bounded input\nx = 1\n"

      assert SuppressionRatchet.added(current, previous, every_line()) == []
    end

    test "reports only the excess when an identical directive already exists" do
      previous = "# credence:some_rule — bounded input\nx = 1\n"

      current = """
      # credence:some_rule — bounded input
      x = 1
      # credence:some_rule — bounded input
      y = 2
      """

      assert [%{line: 1}] = SuppressionRatchet.added(current, previous, every_line())
    end

    test "reports a directive whose reason differs from the previous one" do
      previous = "# credence:some_rule — bounded input\nx = 1\n"
      current = "# credence:some_rule — it is fine\nx = 1\n"

      assert [%{reason: "it is fine"}] = SuppressionRatchet.added(current, previous, every_line())
    end

    test "reports a directive without a reason" do
      assert [%{reason: nil, rules: ["some_rule"]}] =
               SuppressionRatchet.added("# credence:some_rule\nx = 1\n", "", every_line())
    end

    test "ignores directive text inside a string" do
      current = ~s(x = "# credence:some_rule — not a comment"\n)
      assert SuppressionRatchet.added(current, "", every_line()) == []
    end
  end

  describe "findings/3" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "lib/a.ex")
      File.mkdir_p!(Path.dirname(path))
      %{path: path, key: Path.relative_to_cwd(path)}
    end

    defp changed(files), do: Changed.new("origin/main", "abc123", files)

    test "builds a low-severity finding per added directive", %{path: path, key: key} do
      File.write!(path, "x = 1\n# credence:some_rule — bounded input\ny = 2\n")
      changed = changed(%{key => %{lines: [2..3], from: nil}})

      assert [finding] =
               SuppressionRatchet.findings(changed, [path], git: FakeGit, previous: %{key => "x = 1\n"})

      assert %{
               rule: :credence_suppression_added,
               path: ^path,
               line: 2,
               severity: :low,
               confidence: :high
             } = finding

      assert finding.message =~ "`# credence:some_rule`"
      assert finding.message =~ "origin/main"
      assert finding.message =~ "bounded input"
    end

    test "applies the requested severity", %{path: path, key: key} do
      File.write!(path, "# credence-file:some_rule — generated\n")
      changed = changed(%{key => %{lines: [1..1], from: nil}})

      assert [%{severity: :high, message: message}] =
               SuppressionRatchet.findings(changed, [path],
                 git: FakeGit,
                 previous: %{},
                 severity: :high
               )

      assert message =~ "`# credence-file:some_rule`"
    end

    test "treats a file missing at the base as holding no directives", %{path: path, key: key} do
      File.write!(path, "# credence:some_rule — bounded input\nx = 1\n")
      changed = changed(%{key => %{lines: :all, from: nil}})

      assert [%{line: 1}] = SuppressionRatchet.findings(changed, [path], git: FakeGit, previous: %{})
    end

    test "reads a renamed file's previous source from its old path", %{path: path, key: key} do
      source = "# credence:some_rule — bounded input\nx = 1\n"
      File.write!(path, source <> "y = 2\n")
      changed = changed(%{key => %{lines: [1..3], from: "lib/before.ex"}})

      assert SuppressionRatchet.findings(changed, [path],
               git: FakeGit,
               previous: %{"lib/before.ex" => source}
             ) == []
    end

    test "skips unchanged files and files that are not Elixir source", %{tmp_dir: tmp_dir, path: path} do
      notes = Path.join(tmp_dir, "notes.md")
      File.write!(path, "# credence:some_rule — bounded input\n")
      File.write!(notes, "# credence:some_rule — bounded input\n")
      changed = changed(%{Path.relative_to_cwd(notes) => %{lines: :all, from: nil}})

      assert SuppressionRatchet.findings(changed, [path, notes], git: FakeGit, previous: %{}) == []
    end
  end
end
