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

        def record_score(user) do
          MyApp.Repo.update(changeset(user, %{score: MyApp.Scoring.score(user)}))
        end

        def can_publish?(user) do
          MyApp.Repo.exists?(MyApp.Role, user_id: user.id)
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :schema_with_business_logic
      assert issue.message =~ "record_score/1 (MyApp.Repo.update)"
      assert issue.message =~ "can_publish?/1 (MyApp.Repo.exists?)"
      assert issue.meta.functions == ["record_score/1", "can_publish?/1"]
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

        def geocode(addr) do
          Req.get!("https://geo.example.com", params: [q: addr.street])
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

        def reload(u), do: MyApp.Repo.reload(u)
        def posts(u), do: MyApp.Repo.all(Ecto.assoc(u, :posts))
        def touch(u), do: MyApp.Repo.update(change(u, seen_at: DateTime.utc_now()))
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
        def enqueue_welcome(user), do: user |> MyApp.WelcomeWorker.new() |> Oban.insert()

        def forget(user) do
          :ok = MyApp.Cache.delete(user.id)
          user
        end
      end
      """

      assert [issue] = analyze_sourceror(source)
      assert issue.meta.functions == ["enqueue_welcome/1", "forget/1"]

      {:ok, ast} = Sourceror.parse_string(source)
      unwrapped = CredenceRules.SourcerorAst.unwrap_literals(ast)
      assert [issue] = SchemaWithBusinessLogic.check(unwrapped, source: source)
      assert issue.meta.functions == ["enqueue_welcome/1", "forget/1"]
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
        def slug(episode), do: MyApp.Slug.from(episode.title)
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.functions == ["publish/1"]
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

    test "flags a struct-matching function that calls an HTTP client" do
      source = ~S"""
      defmodule MyApp.Group do
        use Ecto.Schema

        embedded_schema do
          field :url, :string
        end

        def reachable?(%__MODULE__{url: url}), do: match?({:ok, _}, Finch.request(url, MyApp.Finch))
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

        def save(deployment, dir) when is_binary(dir), do: File.write!(dir, deployment.slug)
        def save(deployment, nil), do: MyApp.Repo.insert!(deployment)
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.functions == ["save/2"]
      assert issue.message =~ "save/2 (File.write!, MyApp.Repo.insert!)"
    end
  end

  describe "check/2 — computations through another module" do
    test "does NOT flag functions whose calls into other modules return the value they use" do
      source = ~S"""
      defmodule MyApp.Reset do
        use Ecto.Schema
        import Ecto.Query

        schema "resets" do
          field :key, :string
          field :inserted_at, :utc_datetime
        end

        def usable?(%__MODULE__{} = reset, key) do
          Plug.Crypto.secure_compare(reset.key, key) and MyApp.Clock.within_last_day?(reset.inserted_at)
        end

        def recent(query \\ __MODULE__) do
          from(r in query, where: r.inserted_at > ^Timex.shift(Timex.now(), days: -1))
        end

        def by_owner(query, owner), do: query |> MyApp.Owner.scope(owner) |> order_by(desc: :inserted_at)
        def token(%__MODULE__{} = reset), do: :pot.totp(reset.key)
        def default_ttl, do: Application.get_env(:my_app, :reset_ttl, 3600)

        def log(multi, reset), do: Ecto.Multi.insert(multi, :log, MyApp.Log.entry(reset))

        def valid_key?(%__MODULE__{key: key}, candidate) do
          Bcrypt.verify_pass(candidate, key)
        end

        def valid_key?(_reset, _candidate) do
          Bcrypt.no_user_verify()
          false
        end
      end
      """

      assert [] = analyze(source)
    end

    test "flags a call into another module whose result is discarded" do
      source = ~S"""
      defmodule MyApp.Hub do
        use Ecto.Schema

        embedded_schema do
          field :name, :string
        end

        def rename(hub, attrs) do
          with {:ok, hub} <- apply_action(changeset(hub, attrs), :update) do
            MyApp.Hubs.save(hub)
            {:ok, hub}
          end
        end

        def set_secret(secret) do
          :ok = Storage.insert(:secrets, secret.name, Map.to_list(secret))
          secret
        end

        def unset_secret(id) do
          id |> String.trim() |> Storage.delete()
          :ok
        end

        def secrets, do: Enum.map(Storage.all(:secrets), &to_secret/1)
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.functions == ["rename/2", "set_secret/1", "unset_secret/1"]
      assert issue.message =~ "rename/2 (MyApp.Hubs.save)"
      assert issue.message =~ "set_secret/1 (Storage.insert)"
    end

    test "flags process, job and pubsub calls and names them" do
      source = ~S"""
      defmodule MyApp.Episode do
        use Ecto.Schema

        schema "episodes" do
          field :title, :string
        end

        def reindex(episode), do: Task.Supervisor.start_child(MyApp.Tasks, fn -> index(episode) end)
        def announce(episode), do: Phoenix.PubSub.broadcast(MyApp.PubSub, "episodes", {:new, episode})
        def cache(episode), do: :ets.insert(:episodes, {episode.id, episode})
        def title(episode), do: String.trim(episode.title)
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.functions == ["reindex/1", "announce/1", "cache/1"]
      assert issue.message =~ "announce/1 (Phoenix.PubSub.broadcast)"
      assert issue.message =~ "cache/1 (:ets.insert)"
    end

    test "does NOT count a module that an alias names after a standard library one" do
      source = ~S"""
      defmodule MyApp.Entry do
        use Ecto.Schema
        alias MyApp.FileSystem.File

        embedded_schema do
          field :path, :string
        end

        def file(entry), do: File.new(entry.path)
      end
      """

      assert [] = analyze(source)
    end
  end
end
