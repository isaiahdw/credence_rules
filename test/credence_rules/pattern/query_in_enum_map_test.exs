defmodule CredenceRules.Pattern.QueryInEnumMapTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.QueryInEnumMap

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    QueryInEnumMap.check(ast, [])
  end

  describe "check/2 — flagged" do
    test "flags Enum.map with anonymous fn calling Repo.get" do
      source = ~S"""
      Enum.map(user_ids, fn id -> Repo.get(User, id) end)
      """

      assert [issue] = analyze(source)
      assert issue.rule == :query_in_enum_map
      assert issue.message =~ "N+1"
    end

    test "flags Enum.each with Repo.update" do
      source = ~S"""
      Enum.each(orders, fn o ->
        Repo.update(Order.changeset(o, %{status: :paid}))
      end)
      """

      assert [_] = analyze(source)
    end

    test "flags pipe form Enum.map" do
      source = ~S"""
      user_ids |> Enum.map(fn id -> Repo.get(User, id) end)
      """

      assert [_] = analyze(source)
    end

    test "flags Enum.flat_map" do
      source = ~S"""
      Enum.flat_map(parents, fn p -> Repo.all(Child, parent_id: p.id) end)
      """

      assert [_] = analyze(source)
    end

    test "flags namespaced Repo (MyApp.Repo.get)" do
      assert [_] =
               analyze(~S|Enum.map(ids, fn id -> MyApp.Repo.get(User, id) end)|)
    end

    test "flags captured-form (&Repo.get(User, &1))" do
      assert [_] = analyze(~S|Enum.map(ids, &Repo.get(User, &1))|)
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag Enum.map without Repo call" do
      assert analyze(~S|Enum.map(users, & &1.email)|) == []
    end

    test "does NOT flag Repo.all (single batched query, no Enum)" do
      assert analyze(~S|Repo.all(from u in User, where: u.id in ^ids)|) == []
    end

    test "does NOT flag a function unrelated to Enum" do
      assert analyze(~S|MyMod.process(ids, fn id -> Repo.get(User, id) end)|) == []
    end
  end

  describe "check/2 — for comprehensions" do
    test "flags a Repo call in a comprehension body" do
      source = ~S"""
      for feed <- feeds do
        {:ok, feed} = feed |> Feed.changeset(%{active: false}) |> Repo.update()
        feed
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :query_in_enum_map
      assert issue.meta.line == 1
      assert issue.message =~ "`for` comprehension body"
    end

    test "flags the keyword form with a filter" do
      assert [_] = analyze("for person <- people, person.spam?, do: MyApp.Repo.delete!(person)")
    end

    test "does NOT flag a Repo call in the generator" do
      assert [] = analyze("for user <- Repo.all(User), do: user.name")
    end

    test "does NOT flag a comprehension without a Repo call" do
      assert [] = analyze("for user <- users, do: String.upcase(user.name)")
    end
  end

  describe "check/2 — test files" do
    test "does NOT flag a loop in a test file" do
      {:ok, ast} = Code.string_to_quoted("Enum.each(users, fn u -> Repo.insert!(u) end)")

      assert [_] = QueryInEnumMap.check(ast, source_path: "lib/my_app/seeds.ex")
      assert [] = QueryInEnumMap.check(ast, source_path: "test/my_app/users_test.exs")
    end
  end

  describe "check/2 — the collection expression" do
    test "does NOT flag a Repo call that only produces the collection" do
      assert [] = analyze("Enum.map(Repo.all(User), & &1.name)")
      assert [] = analyze("User |> Repo.all() |> Enum.map(& &1.name)")
    end

    test "flags a query per element when the collection also comes from Repo" do
      assert [_] = analyze("User |> Repo.all() |> Enum.map(&Repo.preload(&1, :posts))")
      assert [_] = analyze("Enum.each(Repo.all(User), fn u -> Repo.delete!(u) end)")
    end
  end

  describe "check/2 — migrations" do
    @backfill """
    defmodule MyApp.Repo.Migrations.BackfillSlugs do
      def up do
        for post <- Repo.all(Post) do
          Repo.update_all(from(p in "posts", where: p.id == ^post.id), set: [slug: post.title])
        end
      end
    end
    """

    test "does NOT flag a backfill under priv/repo/migrations" do
      {:ok, ast} = Code.string_to_quoted(@backfill)

      assert [] =
               QueryInEnumMap.check(ast,
                 source_path: "priv/repo/migrations/20240101000000_backfill_slugs.exs"
               )

      assert [_] = QueryInEnumMap.check(ast, source_path: "lib/my_app/release_tasks.ex")
    end

    test "does NOT flag a module that uses Ecto.Migration" do
      source = String.replace(@backfill, "def up do", "use Ecto.Migration\n  def up do")

      assert [] = analyze(source)
    end
  end

  describe "check/2 — literal lists" do
    test "does NOT flag a loop over a list written in the source" do
      assert [] = analyze("Enum.each([:daily, :weekly], fn period -> Repo.delete_all(stale(period)) end)")
      assert [] = analyze("[primary, fallback] |> Enum.find(fn key -> Repo.get_by(Key, hash: key) end)")
      assert [] = analyze("for table <- ~w(posts comments), do: Repo.delete_all(table)")
    end

    test "flags a loop over a variable and a comprehension with a second, data generator" do
      assert [_] = analyze("Enum.each(periods, fn period -> Repo.delete_all(stale(period)) end)")
      assert [_] = analyze("for kind <- [:a, :b], user <- users, do: Repo.insert!(build(kind, user))")
    end
  end

  describe "check/2 — one transaction per element" do
    test "does NOT flag a loop whose Repo calls are inside a per-element transaction" do
      source = ~S"""
      Enum.each(accounts, fn account ->
        Repo.transaction(fn ->
          account = Repo.one!(lock_query(account))
          Repo.update!(Account.expire(account))
        end)
      end)
      """

      assert [] = analyze(source)
      assert [] = analyze("for job <- jobs, do: job |> cancel_multi() |> Repo.transaction()")
    end

    test "flags a Repo call beside the transaction" do
      source = ~S"""
      Enum.each(accounts, fn account ->
        owner = Repo.get!(User, account.owner_id)
        Repo.transaction(fn -> Repo.update!(Account.expire(account, owner)) end)
      end)
      """

      assert [_] = analyze(source)
    end
  end

  describe "check/2 — one bulk write per batch" do
    test "does NOT flag insert_all per chunk or update_all per group" do
      assert [] = analyze("rows |> Enum.chunk_every(500) |> Enum.each(&Repo.insert_all(Event, &1))")

      source = ~S"""
      updates
      |> Enum.group_by(& &1.plan)
      |> Enum.each(fn {plan, group} ->
        ids = Enum.map(group, & &1.id)
        Repo.update_all(from(a in Account, where: a.id in ^ids), set: [plan: plan])
      end)
      """

      assert [] = analyze(source)
      assert [] = analyze("for chunk <- Stream.chunk_every(rows, 100), do: Repo.insert_all(Event, chunk)")
    end

    test "flags update_all per element and a single-row write per group" do
      assert [_] = analyze("Enum.each(ids, fn id -> Repo.update_all(by_id(id), set: [seen: true]) end)")

      assert [_] =
               analyze(
                 "rows |> Enum.group_by(& &1.kind) |> Enum.each(fn {_kind, rows} -> Repo.insert!(summary(rows)) end)"
               )
    end
  end

  describe "check/2 — a list of queries" do
    test "does NOT flag running each query of a list" do
      assert [] = analyze("Enum.flat_map(queries, &Repo.all/1)")
      assert [] = analyze("queries |> Enum.flat_map(&(&1 |> Repo.all()))")
      assert [] = analyze("Enum.find(queries, fn query -> query |> Repo.one() end)")
      assert [] = analyze("Enum.any?(queries, fn query -> Repo.exists?(query) end)")
    end

    test "flags a read whose query is built from the element, and a write of the element" do
      assert [_] = analyze("Enum.flat_map(users, &Repo.all(posts_query(&1)))")
      assert [_] = analyze("Enum.map(ids, fn id -> Repo.one(by_id(id)) end)")
      assert [_] = analyze("Enum.map(users, fn user -> user |> assoc(:posts) |> Repo.all() end)")
      assert [_] = analyze("Enum.each(owners, &Repo.delete!/1)")
      assert [_] = analyze("Enum.map(users, fn user -> user |> Repo.preload(:posts) end)")
    end

    test "does NOT flag a loop over a local function whose every clause returns a literal list" do
      source = ~S"""
      defmodule Identities do
        def find(repo, pkg, name, provider) do
          repo
          |> package_queries(pkg, name)
          |> Enum.flat_map(&(&1 |> for_provider(provider) |> Repo.all()))
        end

        defp package_queries(_repo, nil, _name), do: []
        defp package_queries(repo, pkg, _name), do: [q1(repo), q2(pkg)]
      end
      """

      assert analyze(source) == []
    end

    test "flags a loop over a local function when a clause does not return a literal list" do
      source = ~S"""
      defmodule Identities do
        def find(repo, pkg, provider) do
          repo
          |> package_queries(pkg)
          |> Enum.flat_map(&(&1 |> for_provider(provider) |> Repo.all()))
        end

        defp package_queries(_repo, nil), do: []
        defp package_queries(repo, pkg), do: fetch_queries(repo, pkg)
      end
      """

      assert [_] = analyze(source)
    end
  end
end
