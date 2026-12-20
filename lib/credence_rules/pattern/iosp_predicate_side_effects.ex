defmodule CredenceRules.Pattern.IospPredicateSideEffects do
  @moduledoc """
  IOSP rule: a function whose name ends in `?` is a predicate.
  Predicates should be **deterministic** — pure operations that
  decide yes/no from their arguments. Calling `Repo.*`, an HTTP
  client, the filesystem, a GenServer, or any other side-effecting
  module from inside a predicate breaks the contract callers rely
  on.

  Readers see `if active?(user) do ... end` and assume `active?/1`
  is a cheap, side-effect-free check. If `active?/1` actually queries
  the database every call, the function is mis-named — the work
  belongs in an integration layer that loads the data and passes it
  to a pure predicate.

  ## Bad

      def active?(user) do
        Repo.exists?(from s in Subscription, where: s.user_id == ^user.id)
      end

      def has_pending_jobs?(account) do
        Oban.Job
        |> where(account_id: ^account.id, state: "available")
        |> Repo.exists?()
      end

      def authorised?(token) do
        case Req.get("https://auth.example.com/verify", json: %{token: token}) do
          {:ok, %{status: 200}} -> true
          _ -> false
        end
      end

  Each predicate is making the side effect every time it's called.
  In a `for user <- users, active?(user)` filter, that's N database
  hits.

  ## Good — load once, decide many

      def list_users_with_active_status do
        # Integration: load the data the predicate needs.
        user_ids_with_subs =
          Subscription
          |> select([s], s.user_id)
          |> Repo.all()
          |> MapSet.new()

        for user <- list_users(), do: {user, active?(user, user_ids_with_subs)}
      end

      # Operation: pure predicate, deterministic from its args.
      def active?(user, user_ids_with_subs) do
        MapSet.member?(user_ids_with_subs, user.id)
      end

  ## Detection

  Flags any `def` / `defp` whose function name ends in `?` AND whose
  body contains a call into a configured side-effecting module.
  Default side-effect modules:

  - **Persistence**: `Repo`, `Ecto.Repo` (any `*.Repo` alias too)
  - **HTTP**: `Req`, `HTTPoison`, `Finch`, `Tesla`, `Mint`, `Hackney`
  - **Filesystem**: `File`
  - **OS**: `System`, `IO`
  - **Concurrency**: `GenServer`, `Task`, `Process`
  - **Erlang storage**: `:ets`, `:dets`, `:mnesia`, `:persistent_term`
  - **Async jobs**: `Oban`
  - **PubSub**: `Phoenix.PubSub`

  Override with the `:side_effect_modules` rule option:

      mix credence.check --paths lib
      # or:
      CredenceRules.Pattern.IospPredicateSideEffects.check(ast,
        side_effect_modules: ["Repo", "Req", "MyApp.Mailer"]
      )

  Matches by trailing alias segment, so `MyApp.Repo` matches a
  `Repo` entry and `MyApp.Web.Mailer` matches a `Mailer` entry —
  no need to enumerate every aliased path.

  Elixir standard library entries (`File`, `System`, `IO`, `GenServer`,
  `Task`, `Process`) match only the module itself. `FileSystem.File.dir?/1`
  is a different module, and so is `File.dir?/1` in a file that
  declares `alias MyApp.FileSystem.File`.

  ## defguard exemption

  `defguard foo?(x) when …` is pure by construction (guards can't
  call user-fns or have side effects). Not flagged.

  ## Why advisory

  Some predicate names are conventional for impure work
  (`File.exists?/1`, `Map.has_key?/2`). Treat findings as "is the
  side effect intentional and named accurately, or should the
  predicate be pure and the loading lifted to an integration
  function?" — not a hard cap.

  ## Liveness-predicate exemption

  One well-defined class breaks the "lift the side effect to an
  integration function" recommendation: **liveness predicates**.

      def session_reusable?(%{exchange_mgr: mgr}) when is_pid(mgr),
        do: Process.alive?(mgr)

      def case_session_defunct?(state) do
        case state.exchange_mgr do
          mgr when is_pid(mgr) ->
            if Process.alive?(mgr) do
              peer_silent_too_long?(state, ExchangeManager.last_peer_activity_at(mgr))
            else
              true
            end

          _ -> false
        end
      end

  Both ask "is this thing still alive?" Lifting `Process.alive?(mgr)`
  to the call site doesn't help — by the time the now-pure predicate
  evaluates, the cached `alive?` is stale. The process can die between
  the lift and the check. The reason the inline form is correct is
  precisely that the predicate reads the runtime at the latest
  possible moment. Lifting introduces a TOCTOU window that doesn't
  exist in the current shape.

  `alive?` flips from true to false exactly once, and the predicate
  needs to know which side of the transition it is on at the moment of
  decision.

  The rule exempts these specific calls (treats them as non-side-
  effects) when scanning a body:

  - `Process.alive?/1`
  - `Process.info/1`, `Process.info/2`
  - `Process.whereis/1`
  - `:erlang.is_process_alive/1`
  - `Port.info/1` or `Port.info/2`

  These are the canonical liveness / introspection markers.

  The exemption is **per-call**, not whole-function. A predicate
  whose body composes an introspection call with another side
  effect — e.g. `Process.alive?(pid) and Repo.exists?(...)` —
  still fires on the `Repo.exists?` call, and a composed-liveness
  shape that also calls `GenServer.call(pid, …)` fires on the
  GenServer call. If that's intentional, lift the call into a helper
  or accept the finding.

  ## Filesystem-probe exemption

  The same reasoning covers read-only questions to the filesystem:
  `File.exists?/1`, `File.dir?/1`, `File.regular?/1`, `File.stat/1,2`
  and `File.lstat/1,2`. `writable_dir?(path)` can only be answered by
  asking, and an answer loaded earlier is stale. These calls do not
  count; `File.read/1`, `File.ls/1` and every write still do.

  ## Clock and in-memory table reads

  Two more reads are the predicate's input, not an effect:

  - The clock: `System.os_time/0,1`, `System.system_time/0,1` and
    `System.monotonic_time/0,1`. `expired?(entry)` compares a stored
    deadline with the current time.
  - An in-memory table lookup: `:ets.lookup/2`, `:ets.lookup_element/3,4`,
    `:ets.member/2`, `:ets.info/1,2`, `:ets.whereis/1` and
    `:persistent_term.get/1,2`. `cached?(key)` asks the table, at the
    cost of a local memory read.

  Every other `System` call (`System.cmd/3`, `System.get_env/1`), every
  ETS write (`:ets.insert/2`, `:ets.update_counter/3`, `:ets.delete/2`)
  and every table scan (`:ets.select/2`, `:ets.match/2`,
  `:ets.tab2list/1`) still counts. So do database reads
  (`Repo.exists?/1`, `Repo.aggregate/3`) and `GenServer.call/2`, in a
  public or a private predicate: each is a round trip per call, and the
  rule cannot see whether a `GenServer.call/2` changes the server's
  state.

  ## Mix tasks and test code

  All defs inside `defmodule Mix.Tasks.* do … end` are skipped.
  Mix tasks ARE orchestration + I/O; expecting them to obey IOSP
  separation is the wrong model for CLI entry points.

  Test code is skipped too — a file under a `test` directory or named
  `*_test.exs`. A test helper such as `verified?(email)` reloads a row
  on purpose.
  """

  use CredenceRules.Rule

  alias CredenceRules.{IospExemptions, IospSideEffects, TestPath}

  @hint """
  Two-step fix: lift the side effect into an integration function,
  then call the pure predicate against pre-loaded data.

      # Before — predicate does a DB hit per call
      def active?(user) do
        Repo.exists?(from s in Subscription, where: s.user_id == ^user.id)
      end

      for user <- users, active?(user), do: render(user)
      # N queries in the filter

      # After — load once, decide many
      def list_users_with_status do
        user_ids_with_subs =
          Subscription |> select([s], s.user_id) |> Repo.all() |> MapSet.new()

        Enum.map(list_users(), &{&1, active?(&1, user_ids_with_subs)})
      end

      def active?(user, user_ids_with_subs) do
        MapSet.member?(user_ids_with_subs, user.id)
      end

  The predicate now takes the loaded data as an arg — deterministic,
  cheap, callable in tight loops.
  """

  @carve_outs [
    "Process.alive?/info/whereis, :erlang.is_process_alive, Port.info — per-call exemption (can't be lifted without TOCTOU). The body keeps scanning for other side effects, so predicates that compose introspection with a real side effect still fire on the real one.",
    "Inside Mix.Tasks.* modules — orchestration + I/O IS the point. Rule auto-skips the whole module.",
    "Composed liveness with a GenServer.call on the same pid flags the GenServer.call. If intentional, lift to a helper or accept the finding.",
    "File.exists?/dir?/regular?/stat/lstat — read-only filesystem probes, per-call exemption.",
    "System.os_time/system_time/monotonic_time (clock reads) and :ets.lookup/lookup_element/member/info/whereis, :persistent_term.get (in-memory table lookups) — the predicate's input, per-call exemption. ETS writes and scans still count.",
    "Test code (a `test` directory or `*_test.exs`) is skipped."
  ]

  @do_not "Do not move the call into a helper the predicate calls or reach the module through an alias with another name: the predicate still does I/O on every call."

  @default_side_effect_modules ~w(
    Repo Ecto.Repo
    Req HTTPoison Finch Tesla Mint Hackney
    File System IO
    GenServer Task Process
    Oban
    Phoenix.PubSub
  )

  @filesystem_probes ~w(exists? dir? regular? stat lstat)a

  @clock_reads ~w(os_time system_time monotonic_time)a

  @table_reads [
    {:ets, :lookup},
    {:ets, :lookup_element},
    {:ets, :member},
    {:ets, :info},
    {:ets, :whereis},
    {:persistent_term, :get}
  ]

  # Bare-atom Erlang modules — checked separately, since they're
  # parsed as raw atoms rather than `__aliases__` nodes.
  @default_side_effect_erlang_atoms ~w(ets dets mnesia persistent_term)a

  @impl true
  def priority, do: 460

  @impl true
  def check(ast, opts) do
    modules = Keyword.get(opts, :side_effect_modules, @default_side_effect_modules)
    erlang = Keyword.get(opts, :side_effect_erlang_atoms, @default_side_effect_erlang_atoms)

    if IospExemptions.mix_task_module?(ast) or TestPath.test_file?(opts) do
      []
    else
      ast
      |> IospSideEffects.impure_defs(
        modules |> IospSideEffects.targets(erlang) |> IospSideEffects.exempt_erlang(@table_reads),
        &predicate?/1,
        &read_only_probe?/2
      )
      |> Enum.map(fn {name, line} -> build_issue(name, line) end)
    end
  end

  defp read_only_probe?(segments, fun) when segments in [[:File], [:"Elixir", :File]],
    do: fun in @filesystem_probes

  defp read_only_probe?(segments, fun) when segments in [[:System], [:"Elixir", :System]],
    do: fun in @clock_reads

  defp read_only_probe?(_segments, _fun), do: false

  # A def whose name ends in `?` and whose head has a parameter list.
  # A zero-arity predicate written without parentheses is not judged.
  defp predicate?({name, _meta, params}) do
    is_list(params) and String.ends_with?(Atom.to_string(name), "?")
  end

  defp build_issue(name, line) do
    %Issue{
      rule: :iosp_predicate_side_effects,
      message:
        "`#{name}` looks like a predicate (ends in `?`) but its body calls into a " <>
          "side-effecting module (Repo, HTTP client, GenServer, etc.). Predicates " <>
          "should be deterministic — readers assume `if active?(x)` is cheap and " <>
          "side-effect-free. Lift the side effect into an integration function " <>
          "(load the data once), then pass the result to a pure predicate.",
      meta: %{line: line, function: name}
    }
  end
end
