defmodule CredenceRules.Pattern.SchemaWithBusinessLogicTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.SchemaWithBusinessLogic

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    SchemaWithBusinessLogic.check(ast, source: source)
  end

  defp analyze_sourceror(source) do
    {:ok, ast} = Sourceror.parse_string(source)
    SchemaWithBusinessLogic.check(ast, source: source)
  end

  describe "check/2 — flagged" do
    test "flags schema with business-logic functions" do
      source = ~S"""
      defmodule MyApp.User do
        use Ecto.Schema

        schema "users" do
          field :name, :string
        end

        def changeset(user, attrs), do: cast(user, attrs, [:name])

        def calculate_score(user) do
          MyApp.Scoring.score(user)
        end

        def can_publish?(user) do
          MyApp.Repo.exists?(MyApp.Role, user_id: user.id)
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :schema_with_business_logic
      assert issue.message =~ "calculate_score/1"
      assert issue.message =~ "can_publish?/1"
    end

    test "flags embedded_schema with business logic" do
      source = ~S"""
      defmodule MyApp.Address do
        use Ecto.Schema

        embedded_schema do
          field :street, :string
          field :city, :string
        end

        def changeset(addr, attrs), do: cast(addr, attrs, [:street, :city])

        def distance_to(addr, other) do
          MyApp.Geo.haversine(addr, other)
        end
      end
      """

      assert [_] = analyze(source)
    end

    test "lists multiple offending function names" do
      source = ~S"""
      defmodule MyApp.User do
        use Ecto.Schema

        schema "users" do
          field :name, :string
        end

        def calculate(u), do: MyApp.Scoring.calculate(u)
        def score(u), do: MyApp.Scoring.score(u)
        def can?(u), do: MyApp.Policy.can?(u)
        def send_welcome(u), do: MyApp.Mailer.welcome(u)
        def send_password_reset(u), do: MyApp.Mailer.password_reset(u)
      end
      """

      assert [issue] = analyze(source)
      assert issue.message =~ "+2 more"
    end
  end

  describe "check/2 — not flagged" do
    test "ignores schema with only changeset functions" do
      source = ~S"""
      defmodule MyApp.User do
        use Ecto.Schema

        schema "users" do
          field :name, :string
          field :email, :string
        end

        def changeset(user, attrs) do
          user
          |> Ecto.Changeset.cast(attrs, [:name, :email])
          |> Ecto.Changeset.validate_required([:name, :email])
        end
      end
      """

      assert [] = analyze(source)
    end

    test "ignores schema with multiple *_changeset functions" do
      source = ~S"""
      defmodule MyApp.User do
        use Ecto.Schema

        schema "users" do
          field :email, :string
          field :password_hash, :string
        end

        def registration_changeset(user, attrs), do: ...
        def password_changeset(user, attrs), do: ...
        def profile_changeset(user, attrs), do: ...
      end
      """

      assert [] = analyze(source)
    end

    test "ignores schema with only private helpers" do
      source = ~S"""
      defmodule MyApp.User do
        use Ecto.Schema

        schema "users" do
          field :email, :string
        end

        def changeset(user, attrs) do
          user |> cast(attrs, [:email]) |> hash_password()
        end

        defp hash_password(changeset) do
          # private helper — allowed
          changeset
        end
      end
      """

      assert [] = analyze(source)
    end

    test "ignores non-schema modules (no use Ecto.Schema)" do
      source = ~S"""
      defmodule MyApp.Accounts do
        def calculate_score(user), do: ...
        def can_publish?(user), do: ...
      end
      """

      assert [] = analyze(source)
    end

    test "ignores module that uses Ecto.Schema but has no schema block" do
      # Schema-using behaviour helpers / Pow extensions; not a schema
      # module per the recognition heuristic.
      source = ~S"""
      defmodule MyApp.SchemaMixin do
        use Ecto.Schema

        def __using__(_), do: nil
      end
      """

      assert [] = analyze(source)
    end
  end

  describe "check/2 — Sourceror-parsed (production path)" do
    test "still flags schemas with business logic under Sourceror parse" do
      source = ~S"""
      defmodule MyApp.User do
        use Ecto.Schema

        schema "users" do
          field :name, :string
        end

        def changeset(user, attrs), do: cast(user, attrs, [:name])
        def calculate_score(user), do: MyApp.Scoring.score(user)
      end
      """

      assert [_] = analyze_sourceror(source)
    end
  end

  describe "check/2 — schema recognition" do
    test "flags a schema that reaches Ecto through a project macro" do
      source = ~S"""
      defmodule MyApp.Episode do
        use MyApp.Schema

        schema "episodes" do
          field :title, :string
        end

        def publish(episode), do: MyApp.Repo.update(change(episode, published: true))
        def notify(episode), do: MyApp.Notifier.notify(episode)
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.functions == ["notify/1"]
    end

    test "does NOT flag a module with `use Ecto.Schema` and no schema block" do
      source = ~S"""
      defmodule MyApp.Types do
        use Ecto.Schema

        def calculate(u), do: MyApp.Score.of(u)
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT read a call named schema without a do block as a schema" do
      source = ~S"""
      defmodule MyApp.Spec do
        schema(:users)

        def calculate(u), do: MyApp.Score.of(u)
      end
      """

      assert [] = analyze(source)
    end
  end

  describe "check/2 — changeset wrappers and trivial accessors" do
    test "does NOT flag changeset wrappers under other names" do
      source = ~S"""
      defmodule MyApp.Settings do
        use Ecto.Schema
        import Ecto.Changeset

        embedded_schema do
          field :slug, :string
        end

        def change(%__MODULE__{} = settings, attrs \\ %{}), do: changeset(settings, attrs)

        def update(%__MODULE__{} = settings, attrs) do
          changeset = changeset(settings, attrs)
          apply_action(changeset, :update)
        end

        def valid?(settings), do: change(settings).valid?

        def build(attrs), do: Ecto.Changeset.cast(%__MODULE__{}, attrs, [:slug])

        defp changeset(settings, attrs), do: cast(settings, attrs, [:slug])
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag a derived getter over the struct matched in the head" do
      source = ~S"""
      defmodule MyApp.Group do
        use Ecto.Schema

        embedded_schema do
          field :url, :string
        end

        @modes [:online, :offline]

        def modes(), do: @modes

        def url_without_scheme(%__MODULE__{url: url} = _group) do
          case url do
            "http://" <> rest -> rest
            "https://" <> rest -> rest
            url -> String.trim(url)
          end
        end
      end
      """

      assert [] = analyze(source)
    end

    test "flags a struct-matching function that calls application code" do
      source = ~S"""
      defmodule MyApp.Group do
        use Ecto.Schema

        embedded_schema do
          field :url, :string
        end

        def reachable?(%__MODULE__{url: url}), do: MyApp.Http.head(url) == :ok
        def key(%__MODULE__{}), do: generate_key()
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.functions == ["reachable?/1"]
    end

    test "does not flag functions that compute from their arguments or build a query" do
      source = ~S"""
      defmodule MyApp.Post do
        use Ecto.Schema
        import Ecto.Query

        schema "posts" do
          field :title, :string
        end

        def published(query \\ __MODULE__), do: from(p in query, where: p.published)
        def newest_first(query), do: Ecto.Query.order_by(query, desc: :inserted_at)
        def slug(post), do: post.title |> String.downcase() |> String.replace(" ", "-")
        def label(level), do: describe(level)
      end
      """

      assert [] = analyze(source)
    end

    test "does not flag interpolation, Base or :crypto in a schema function" do
      source = ~S"""
      defmodule MyApp.RecoveryCode do
        use Ecto.Schema

        embedded_schema do
          field :code, :string
        end

        def label(%__MODULE__{code: code}), do: "code #{code}"
        def generate, do: :crypto.strong_rand_bytes(10) |> Base.hex_encode32(case: :lower)
      end
      """

      assert [] = analyze(source)

      {:ok, ast} = Sourceror.parse_string(source)
      unwrapped = CredenceRules.SourcerorAst.unwrap_literals(ast)
      assert [] = SchemaWithBusinessLogic.check(unwrapped, source: source)
    end

    test "flags a schema function that calls another Erlang module" do
      source = ~S"""
      defmodule MyApp.Counter do
        use Ecto.Schema

        embedded_schema do
          field :name, :string
        end

        def bump(counter), do: :ets.update_counter(:counters, counter.name, 1)
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.functions == ["bump/1"]
    end

    test "lists a multi-clause function once" do
      source = ~S"""
      defmodule MyApp.Deployment do
        use Ecto.Schema

        embedded_schema do
          field :slug, :string
        end

        def new(notebook, files_dir) when is_binary(files_dir), do: MyApp.Pack.pack(notebook, files_dir)
        def new(notebook, nil), do: MyApp.Pack.pack(notebook)
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.functions == ["new/2"]
      refute issue.message =~ "new/2, new/2"
    end
  end
end
