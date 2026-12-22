defmodule CredenceRules.Changed.DiffTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Changed.Diff

  test "an added-only hunk yields the added line range" do
    diff = """
    diff --git a/lib/a.ex b/lib/a.ex
    index 1111111..2222222 100644
    --- a/lib/a.ex
    +++ b/lib/a.ex
    @@ -4,0 +5,3 @@ defmodule A do
    +one
    +two
    +three
    """

    assert Diff.parse(diff) == %{"lib/a.ex" => %{lines: [5..7], from: nil}}
  end

  test "a modified line yields a single-line range" do
    diff = """
    diff --git a/lib/a.ex b/lib/a.ex
    --- a/lib/a.ex
    +++ b/lib/a.ex
    @@ -9 +9 @@
    -old
    +new
    """

    assert Diff.parse(diff) == %{"lib/a.ex" => %{lines: [9..9], from: nil}}
  end

  test "multiple hunks and files keep their ranges in file order" do
    diff = """
    diff --git a/lib/a.ex b/lib/a.ex
    --- a/lib/a.ex
    +++ b/lib/a.ex
    @@ -2 +2,2 @@
    -old
    +new
    +newer
    @@ -20,0 +22 @@
    +tail
    diff --git a/lib/b.ex b/lib/b.ex
    --- a/lib/b.ex
    +++ b/lib/b.ex
    @@ -1 +1 @@
    -x
    +y
    """

    assert Diff.parse(diff) == %{
             "lib/a.ex" => %{lines: [2..3, 22..22], from: nil},
             "lib/b.ex" => %{lines: [1..1], from: nil}
           }
  end

  test "a hunk that only deletes lines marks the file changed with no lines" do
    diff = """
    diff --git a/lib/a.ex b/lib/a.ex
    --- a/lib/a.ex
    +++ b/lib/a.ex
    @@ -3,2 +2,0 @@
    -gone
    -also gone
    """

    assert Diff.parse(diff) == %{"lib/a.ex" => %{lines: [], from: nil}}
  end

  test "a new file covers every line" do
    diff = """
    diff --git a/lib/new.ex b/lib/new.ex
    new file mode 100644
    index 0000000..3333333
    --- /dev/null
    +++ b/lib/new.ex
    @@ -0,0 +1,2 @@
    +defmodule New do
    +end
    """

    assert Diff.parse(diff) == %{"lib/new.ex" => %{lines: [1..2], from: nil}}
  end

  test "a deleted file is absent" do
    diff = """
    diff --git a/lib/gone.ex b/lib/gone.ex
    deleted file mode 100644
    index 3333333..0000000
    --- a/lib/gone.ex
    +++ /dev/null
    @@ -1,2 +0,0 @@
    -defmodule Gone do
    -end
    """

    assert Diff.parse(diff) == %{}
    assert Diff.deleted(diff) == ["lib/gone.ex"]
  end

  test "deleted/1 skips files that are edited, and body lines that look like headers" do
    diff = """
    diff --git a/lib/a.ex b/lib/a.ex
    index 1111111..2222222 100644
    --- a/lib/a.ex
    +++ b/lib/a.ex
    @@ -1,2 +1,1 @@
    -deleted file mode 100644
    ---- a/lib/fake.ex
    +kept
    """

    assert Diff.deleted(diff) == []
  end

  test "a rename without edits is absent" do
    diff = """
    diff --git a/lib/old.ex b/lib/new.ex
    similarity index 100%
    rename from lib/old.ex
    rename to lib/new.ex
    """

    assert Diff.parse(diff) == %{}
  end

  test "a rename with edits yields its hunks and the source path" do
    diff = """
    diff --git a/lib/old.ex b/lib/new.ex
    similarity index 90%
    rename from lib/old.ex
    rename to lib/new.ex
    index 1111111..2222222 100644
    --- a/lib/old.ex
    +++ b/lib/new.ex
    @@ -1 +1 @@
    -defmodule Old do
    +defmodule New do
    """

    assert Diff.parse(diff) == %{"lib/new.ex" => %{lines: [1..1], from: "lib/old.ex"}}
  end

  test "the rename source does not carry over to the next file" do
    diff = """
    diff --git a/lib/old.ex b/lib/new.ex
    rename from lib/old.ex
    rename to lib/new.ex
    diff --git a/lib/b.ex b/lib/b.ex
    --- a/lib/b.ex
    +++ b/lib/b.ex
    @@ -1 +1 @@
    -x
    +y
    """

    assert Diff.parse(diff) == %{"lib/b.ex" => %{lines: [1..1], from: nil}}
  end

  test "a path with spaces is read without git's trailing tab" do
    diff =
      "diff --git a/lib/my file.ex b/lib/my file.ex\n" <>
        "--- a/lib/my file.ex\t\n" <>
        "+++ b/lib/my file.ex\t\n" <>
        "@@ -1 +1 @@\n-x\n+y\n"

    assert Diff.parse(diff) == %{"lib/my file.ex" => %{lines: [1..1], from: nil}}
  end

  test "a C-quoted path is unescaped" do
    diff = """
    diff --git "a/lib/tab\\there.ex" "b/lib/tab\\there.ex"
    --- "a/lib/tab\\there.ex"
    +++ "b/lib/tab\\there.ex"
    @@ -1 +1 @@
    -x
    +y
    diff --git "a/lib/caf\\303\\251.ex" "b/lib/caf\\303\\251.ex"
    --- "a/lib/caf\\303\\251.ex"
    +++ "b/lib/caf\\303\\251.ex"
    @@ -2 +2 @@
    -x
    +y
    """

    assert Diff.parse(diff) == %{
             "lib/tab\there.ex" => %{lines: [1..1], from: nil},
             "lib/café.ex" => %{lines: [2..2], from: nil}
           }
  end

  test "hunk body lines shaped like headers are not read as headers" do
    diff = """
    diff --git a/lib/a.ex b/lib/a.ex
    --- a/lib/a.ex
    +++ b/lib/a.ex
    @@ -1,2 +1,3 @@
    --- a/lib/fake.ex
    -@@ -1 +1 @@
    +++ b/lib/fake.ex
    +@@ -7,0 +8,9 @@
    +diff --git a/x b/x
    @@ -10,0 +12 @@
    +real
    """

    assert Diff.parse(diff) == %{"lib/a.ex" => %{lines: [1..3, 12..12], from: nil}}
  end

  test "the no-newline marker does not consume a hunk line" do
    diff = """
    diff --git a/lib/a.ex b/lib/a.ex
    --- a/lib/a.ex
    +++ b/lib/a.ex
    @@ -3 +3 @@
    -old
    \\ No newline at end of file
    +new
    \\ No newline at end of file
    diff --git a/lib/b.ex b/lib/b.ex
    --- a/lib/b.ex
    +++ b/lib/b.ex
    @@ -1 +1 @@
    -x
    +y
    """

    assert Diff.parse(diff) == %{
             "lib/a.ex" => %{lines: [3..3], from: nil},
             "lib/b.ex" => %{lines: [1..1], from: nil}
           }
  end

  test "an empty diff yields no files" do
    assert Diff.parse("") == %{}
  end
end
