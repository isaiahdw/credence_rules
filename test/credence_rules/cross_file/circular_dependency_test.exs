defmodule CredenceRules.CrossFile.CircularDependencyTest do
  use ExUnit.Case, async: true

  alias CredenceRules.CrossFile.CircularDependency

  defp file(path, source), do: {path, Code.string_to_quoted!(source)}

  describe "check/2 — flagged" do
    test "flags a 2-module cycle" do
      files = [
        file("a.ex", ~S"""
        defmodule MyApp.Accounts do
          def list_admins, do: Enum.filter([], &MyApp.Users.admin?/1)
        end
        """),
        file("b.ex", ~S"""
        defmodule MyApp.Users do
          def admin?(_), do: MyApp.Accounts.admin_role()
        end
        """)
      ]

      assert [issue] = CircularDependency.check(files, [])
      assert issue.rule == :circular_module_dependency
      assert Enum.sort(issue.meta.cycle) == ["MyApp.Accounts", "MyApp.Users"]
    end

    test "flags a 3-module cycle" do
      files = [
        file("a.ex", "defmodule A do\n  def x, do: B.y()\nend\n"),
        file("b.ex", "defmodule B do\n  def y, do: C.z()\nend\n"),
        file("c.ex", "defmodule C do\n  def z, do: A.x()\nend\n")
      ]

      assert [issue] = CircularDependency.check(files, [])
      assert Enum.sort(issue.meta.cycle) == ["A", "B", "C"]
    end

    test "attaches the finding to the lexicographically-smallest module's file" do
      files = [
        file("zzz.ex", "defmodule ZebraMod do\n  def x, do: AardvarkMod.y()\nend\n"),
        file("aaa.ex", "defmodule AardvarkMod do\n  def y, do: ZebraMod.x()\nend\n")
      ]

      assert [issue] = CircularDependency.check(files, [])
      assert issue.meta.path == "aaa.ex"
    end
  end

  describe "check/2 — not flagged" do
    test "ignores a DAG" do
      files = [
        file("a.ex", "defmodule A do\n  def x, do: B.y()\nend\n"),
        file("b.ex", "defmodule B do\n  def y, do: :ok\nend\n")
      ]

      assert [] = CircularDependency.check(files, [])
    end

    test "ignores self-references" do
      files = [
        file("a.ex", "defmodule A do\n  def x, do: A.y()\n  def y, do: :ok\nend\n")
      ]

      assert [] = CircularDependency.check(files, [])
    end

    test "ignores cycles through stdlib (Enum / Repo etc.)" do
      # `Enum` isn't a project-local module so it can't participate
      # in a project cycle.
      files = [
        file("a.ex", "defmodule A do\n  def x, do: Enum.map([], & &1)\nend\n")
      ]

      assert [] = CircularDependency.check(files, [])
    end

    test "facade + grouped-alias children doesn't fabricate a cycle" do
      # Discovery facade delegates to + supervises its children;
      # children use `alias Discovery.{...}` for sibling access.
      # The grouped-alias prefix `Discovery` is not an edge from each
      # child back to the facade.
      files = [
        file("discovery.ex", ~S"""
        defmodule Discovery do
          defdelegate go, to: Discovery.Manager
          defdelegate stop, to: Discovery.Publisher

          def child_spec(_) do
            %{id: __MODULE__, start: {Discovery.Socket, :start_link, []}}
          end
        end
        """),
        file("manager.ex", ~S"""
        defmodule Discovery.Manager do
          alias Discovery.{Publisher, Socket}
          def go, do: Publisher.publish(Socket.new())
        end
        """),
        file("publisher.ex", ~S"""
        defmodule Discovery.Publisher do
          alias Discovery.{Socket}
          def publish(_sock), do: :ok
        end
        """),
        file("socket.ex", "defmodule Discovery.Socket do\n  def new, do: :sock\nend\n")
      ]

      assert [] = CircularDependency.check(files, [])
    end
  end

  describe "check/2 — message rendering" do
    test "names every module in a small cycle" do
      files = [
        file("a.ex", "defmodule A do\n  def x, do: B.y()\nend\n"),
        file("b.ex", "defmodule B do\n  def y, do: A.x()\nend\n")
      ]

      assert [issue] = CircularDependency.check(files, [])
      assert issue.message =~ "A ↔ B"
      refute issue.message =~ "more)"
    end

    test "truncates a long shortest cycle, leading with the module count" do
      # Ring of 10: M0 → M1 → … → M9 → M0.
      files =
        for i <- 0..9 do
          file("m#{i}.ex", "defmodule M#{i} do\n  def x, do: M#{rem(i + 1, 10)}.x()\nend\n")
        end

      assert [issue] = CircularDependency.check(files, [])
      assert issue.message =~ "10 modules are mutually reachable"
      assert issue.message =~ "M0 → M1 → M2 → M3 → M4 → M5 → … (+4 more) → M0"
      assert String.length(issue.message) < 600
    end

    test "names the shortest cycles of a large component" do
      # Ring of 8 with two chords: M3 → M2 and M6 → M5 close 2-cycles.
      ring =
        for i <- 0..7, into: %{} do
          {i, ["M#{rem(i + 1, 8)}"]}
        end

      edges = ring |> Map.update!(3, &["M2" | &1]) |> Map.update!(6, &["M5" | &1])

      files =
        for {i, targets} <- edges do
          calls = Enum.map_join(targets, "\n", &"  def to_#{String.downcase(&1)}, do: #{&1}.x()")
          file("m#{i}.ex", "defmodule M#{i} do\n  def x, do: :ok\n#{calls}\nend\n")
        end

      assert [issue] = CircularDependency.check(files, [])
      assert issue.meta.shortest_cycles == [["M2", "M3"], ["M5", "M6"], ~w(M0 M1 M2 M3 M4 M5 M6 M7)]
      assert issue.message =~ "8 modules are mutually reachable"
      assert issue.message =~ "Shortest cycles: M2 → M3 → M2; M5 → M6 → M5"
      assert length(issue.meta.cycle) == 8
    end

    test "anchors the finding at the defmodule line" do
      files = [
        file("a.ex", "# header\n\ndefmodule A do\n  def x, do: B.y()\nend\n"),
        file("b.ex", "defmodule B do\n  def y, do: A.x()\nend\n")
      ]

      assert [issue] = CircularDependency.check(files, [])
      assert issue.meta.path == "a.ex"
      assert issue.meta.line == 3
      assert issue.meta.shortest_cycles == []
    end

    test "keeps the complete cycle in meta for machine consumers" do
      files =
        for i <- 0..9 do
          file("m#{i}.ex", "defmodule M#{i} do\n  def x, do: M#{rem(i + 1, 10)}.x()\nend\n")
        end

      assert [issue] = CircularDependency.check(files, [])
      assert length(issue.meta.cycle) == 10
      assert issue.meta.cycle == Enum.sort(issue.meta.cycle)
    end
  end

  describe "check/2 — exclude_paths" do
    test "drops excluded files before graph analysis" do
      # Generated table code cycles by construction and isn't the
      # author's to restructure.
      files = [
        file("lib/generated/a.ex", "defmodule A do\n  def x, do: B.y()\nend\n"),
        file("lib/generated/b.ex", "defmodule B do\n  def y, do: A.x()\nend\n")
      ]

      assert [_] = CircularDependency.check(files, [])
      assert [] = CircularDependency.check(files, exclude_paths: ["lib/generated/"])
    end

    test "leaves non-excluded cycles alone" do
      files = [
        file("lib/generated/a.ex", "defmodule A do\n  def x, do: B.y()\nend\n"),
        file("lib/generated/b.ex", "defmodule B do\n  def y, do: A.x()\nend\n"),
        file("lib/app/c.ex", "defmodule C do\n  def x, do: D.y()\nend\n"),
        file("lib/app/d.ex", "defmodule D do\n  def y, do: C.x()\nend\n")
      ]

      assert [issue] = CircularDependency.check(files, exclude_paths: ["lib/generated/"])
      assert issue.meta.cycle == ["C", "D"]
    end
  end

  describe "check/2 — mentions that are not code dependencies" do
    defp schema(path, module, association, extra \\ "") do
      file(path, """
      defmodule #{module} do
        use Ecto.Schema

        schema "rows" do
          field :name, :string
          #{association}
        end
        #{extra}
      end
      """)
    end

    test "ignores two schemas that associate both ways" do
      files = [
        schema("post.ex", "Blog.Post", "has_many :comments, Blog.Comment"),
        schema("comment.ex", "Blog.Comment", "belongs_to :post, Blog.Post")
      ]

      assert [] = CircularDependency.check(files, [])
    end

    test "ignores associations written through an alias" do
      files = [
        schema("post.ex", "Blog.Post", "has_many :comments, Comment", "alias Blog.Comment"),
        schema(
          "comment.ex",
          "Blog.Comment",
          "many_to_many :posts, Post, join_through: Blog.Link",
          "alias Blog.Post"
        ),
        file("link.ex", "defmodule Blog.Link do\n  def post, do: Blog.Post\nend\n")
      ]

      assert [] = CircularDependency.check(files, [])
    end

    test "flags two schemas whose functions call each other" do
      files = [
        schema(
          "post.ex",
          "Blog.Post",
          "has_many :comments, Blog.Comment",
          "def latest(post), do: Blog.Comment.newest(post)"
        ),
        schema(
          "comment.ex",
          "Blog.Comment",
          "belongs_to :post, Blog.Post",
          "def visible?(comment), do: Blog.Post.published?(comment.post)"
        )
      ]

      assert [issue] = CircularDependency.check(files, [])
      assert issue.meta.cycle == ["Blog.Comment", "Blog.Post"]
    end

    test "flags a schema pair where one side is an association and a call" do
      files = [
        schema(
          "post.ex",
          "Blog.Post",
          "has_many :comments, Comment",
          "alias Blog.Comment\n  def latest(post), do: Comment.newest(post)"
        ),
        schema(
          "comment.ex",
          "Blog.Comment",
          "belongs_to :post, Blog.Post",
          "def empty, do: %Blog.Post{}"
        )
      ]

      assert [_] = CircularDependency.check(files, [])
    end

    test "ignores a cycle closed by an alias the file never uses" do
      files = [
        file("home.ex", "defmodule Web.HomeView do\n  def options, do: Web.FeedView.options()\nend\n"),
        file("feed.ex", "defmodule Web.FeedView do\n  alias Web.{HomeView}\n  def options, do: []\nend\n")
      ]

      assert [] = CircularDependency.check(files, [])
    end

    test "flags a cycle closed through an alias the file uses" do
      files = [
        file("home.ex", "defmodule Web.HomeView do\n  def options, do: Web.FeedView.options()\nend\n"),
        file(
          "feed.ex",
          "defmodule Web.FeedView do\n  alias Web.HomeView, as: Home\n  def options, do: Home.defaults()\nend\n"
        )
      ]

      assert [_] = CircularDependency.check(files, [])
    end

    test "flags a cycle closed by an import" do
      files = [
        file("a.ex", "defmodule A do\n  import B\n  def x, do: y()\nend\n"),
        file("b.ex", "defmodule B do\n  def y, do: A.x()\nend\n")
      ]

      assert [_] = CircularDependency.check(files, [])
    end

    test "recognises associations in a Sourceror AST" do
      sources = [
        {"post.ex",
         "defmodule Blog.Post do\n  use Ecto.Schema\n  schema \"posts\" do\n    has_many :comments, Blog.Comment\n  end\nend\n"},
        {"comment.ex",
         "defmodule Blog.Comment do\n  use Ecto.Schema\n  schema \"comments\" do\n    belongs_to :post, Blog.Post\n  end\nend\n"}
      ]

      files = for {path, source} <- sources, do: {path, Sourceror.parse_string!(source)}

      assert [] = CircularDependency.check(files, [])
    end
  end
end
