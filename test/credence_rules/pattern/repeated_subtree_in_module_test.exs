defmodule CredenceRules.Pattern.RepeatedSubtreeInModuleTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.RepeatedSubtreeInModule

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    RepeatedSubtreeInModule.check(ast, [source: source] ++ opts)
  end

  defp analyze_sourceror(source, opts \\ []) do
    {:ok, ast} = Sourceror.parse_string(source)
    RepeatedSubtreeInModule.check(ast, [source: source] ++ opts)
  end

  describe "check/2 — flagged" do
    test "flags duplicated pipeline across two functions" do
      # Threshold is 16 nodes; atoms are preserved in canonical form,
      # so a divergent atom (`:owner` vs `:admin`) between the two
      # pipelines would prevent the match. Same-shape pipelines that
      # differ only in their input vars.
      source = ~S"""
      defmodule Users do
        def actives(users) do
          users
          |> Enum.filter(& &1.active)
          |> Enum.map(& &1.name)
          |> Enum.uniq()
          |> Enum.sort()
        end

        def pending(users) do
          users
          |> Enum.filter(& &1.active)
          |> Enum.map(& &1.name)
          |> Enum.uniq()
          |> Enum.sort()
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :repeated_subtree_in_module
      assert issue.meta.functions == 2
    end

    test "reports function count when duplicate spans three functions" do
      source = ~S"""
      defmodule M do
        def a(x) do
          x
          |> Enum.filter(&match?({:ok, _}, &1))
          |> Enum.map(&elem(&1, 1))
        end

        def b(x) do
          x
          |> Enum.filter(&match?({:ok, _}, &1))
          |> Enum.map(&elem(&1, 1))
        end

        def c(x) do
          x
          |> Enum.filter(&match?({:ok, _}, &1))
          |> Enum.map(&elem(&1, 1))
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.functions == 3
    end
  end

  describe "check/2 — not flagged" do
    test "ignores duplicates within one function (other rule's domain)" do
      source = ~S"""
      defmodule M do
        def go(a, b) do
          x = a
              |> Enum.filter(&active?/1)
              |> Enum.map(& &1.name)
              |> Enum.sort()

          y = b
              |> Enum.filter(&active?/1)
              |> Enum.map(& &1.name)
              |> Enum.sort()

          {x, y}
        end
      end
      """

      assert [] = analyze(source)
    end

    test "ignores when functions have completely different bodies" do
      source = ~S"""
      defmodule M do
        def go(x), do: Enum.map(x, &to_string/1)
        def stop(_), do: :ok
      end
      """

      assert [] = analyze(source)
    end

    test "ignores duplicates below size threshold" do
      source = ~S"""
      defmodule M do
        def a(x), do: foo(x)
        def b(x), do: foo(x)
      end
      """

      assert [] = analyze(source)
    end

    # The variant calls differ by their tag atom (`:rcac` / `:icac`),
    # so the whole-call subtrees don't cluster — only the structurally
    # identical keyword lists do. Each list assembles the same shape
    # from variant-specific values; the call site is the boundary, not
    # a missing helper. The keyword list is pure data, so it's dropped.
    @builder_calls ~S"""
    defmodule Generator do
      def rcac(serial, dn, now, after_ts, pubkey, exts) do
        build_and_sign(:rcac, [
          serial: serial,
          issuer: dn,
          subject: dn,
          not_before: now,
          not_after: after_ts,
          public_key: pubkey,
          extensions: exts
        ])
      end

      def icac(serial, dn, now, after_ts, pubkey, exts) do
        build_and_sign(:icac, [
          serial: serial,
          issuer: dn,
          subject: dn,
          not_before: now,
          not_after: after_ts,
          public_key: pubkey,
          extensions: exts
        ])
      end
    end
    """

    test "ignores identical keyword-list arg shapes to a builder call" do
      assert [] = analyze_sourceror(@builder_calls)
    end

    test "flag_pure_data_duplicates: true reports the keyword-list shape" do
      assert [_] = analyze_sourceror(@builder_calls, flag_pure_data_duplicates: true)
    end

    # Two socket-failure branches share the log shape but have opposite
    # policies (`{:stop, reason}` aborts startup; `{:noreply,
    # :ipv6_only}` degrades gracefully). The shared part is a log line,
    # not a missing helper.
    @logging_branches ~S"""
    defmodule Transport.Udp do
      def open(opts) do
        case :gen_udp.open(0, opts) do
          {:ok, socket} ->
            {:ok, socket}

          {:error, reason} ->
            Logger.error("[Transport.Udp] socket open failed: #{inspect(reason)} opts=#{inspect(opts)}")
            {:stop, reason}
        end
      end

      def open_v4_fallback(opts) do
        case :gen_udp.open(0, opts) do
          {:ok, socket} ->
            {:ok, socket}

          {:error, reason} ->
            Logger.error("[Transport.Udp] socket open failed: #{inspect(reason)} opts=#{inspect(opts)}")
            {:noreply, :ipv6_only}
        end
      end
    end
    """

    test "ignores a Logger error-log shape shared across failure branches" do
      assert [] = analyze(@logging_branches)
    end

    test "flag_logging_idioms: true reports the log shape" do
      assert [_] = analyze(@logging_branches, flag_logging_idioms: true, min_lines: 1)
    end

    test "still flags the log shape when it also calls a project module" do
      # The shared subtree now includes a non-formatting project call
      # (`Audit.record/1`), so it's a real operation-plus-log, not a
      # pure logging idiom.
      source = ~S"""
      defmodule Transport.Udp do
        def open(opts) do
          reason = compute(opts)
          Audit.record(reason)
          Logger.error("[Transport.Udp] socket open failed: #{inspect(reason)} opts=#{inspect(opts)}")
        end

        def open_v4_fallback(opts) do
          reason = compute(opts)
          Audit.record(reason)
          Logger.error("[Transport.Udp] socket open failed: #{inspect(reason)} opts=#{inspect(opts)}")
        end
      end
      """

      assert [_] = analyze(source)
    end

    test "ignores a repeated Mix.shell() CLI-output shape" do
      source = ~S"""
      defmodule Mix.Tasks.Sync do
        def report_a(result) do
          Mix.shell().info("synced #{inspect(result.count)} records to #{inspect(result.target)}")
        end

        def report_b(result) do
          Mix.shell().info("synced #{inspect(result.count)} records to #{inspect(result.target)}")
        end
      end
      """

      assert [] = analyze(source)
    end
  end

  describe "check/2 — Sourceror-parsed (production path)" do
    test "still flags cross-function duplicates under Sourceror parse" do
      source = ~S"""
      defmodule Users do
        def actives(users) do
          users
          |> Enum.filter(& &1.active)
          |> Enum.map(& &1.name)
          |> Enum.uniq()
          |> Enum.sort()
        end

        def pending(users) do
          users
          |> Enum.filter(& &1.active)
          |> Enum.map(& &1.name)
          |> Enum.uniq()
          |> Enum.sort()
        end
      end
      """

      assert [_] = analyze_sourceror(source)
    end
  end

  describe "multi-clause functions" do
    test "flags two functions made of the same short clauses" do
      source = ~S"""
      defmodule Codes do
        def to_wire(:active), do: encode(:on)
        def to_wire(:paused), do: encode(:hold)
        def to_wire(:closed), do: encode(:off)

        def describe(x), do: inspect(x)

        def to_label(:active), do: encode(:on)
        def to_label(:paused), do: encode(:hold)
        def to_label(:closed), do: encode(:off)
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.line == 2
      assert issue.meta.functions == 2
      assert issue.meta.occurrences == 2
    end

    test "ignores functions whose clauses differ in an atom" do
      source = ~S"""
      defmodule Codes do
        def to_wire(:active), do: encode(:on)
        def to_wire(:paused), do: encode(:hold)
        def to_wire(:closed), do: encode(:off)

        def describe(x), do: inspect(x)

        def to_label(:active), do: encode(:on)
        def to_label(:paused), do: encode(:hold)
        def to_label(:archived), do: encode(:off)
      end
      """

      assert [] = analyze(source)
    end
  end

  describe "lookup tables as clauses" do
    @tables ~S"""
    defmodule Levels do
      def to_int(:debug), do: 0
      def to_int(:info), do: 1
      def to_int(:warning), do: 2
      def to_int(:error), do: 3
      def to_int(:fatal), do: 4

      def describe(x), do: inspect(x)

      def to_text(:debug), do: "dbg"
      def to_text(:info), do: "inf"
      def to_text(:warning), do: "wrn"
      def to_text(:error), do: "err"
      def to_text(:fatal), do: "ftl"
    end
    """

    test "ignores two tables over the same keys" do
      assert [] = analyze(@tables)
    end

    test "flag_pure_data_duplicates: true reports them" do
      assert [_] = analyze(@tables, flag_pure_data_duplicates: true)
    end
  end

  describe "runs of adjacent statements" do
    test "flags a run of short statements shared by two functions" do
      source = ~S"""
      defmodule Sync do
        def push(id) do
          prepare(id)
          user = Accounts.fetch(id)
          plan = Billing.plan_for(user)
          Audit.record(user, plan)
          :pushed
        end

        def pull(id, opts) do
          user = Accounts.fetch(id)
          plan = Billing.plan_for(user)
          Audit.record(user, plan)
          finish(opts)
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.line == 4
      assert issue.meta.functions == 2
    end

    test "ignores the same statements when they are not adjacent" do
      source = ~S"""
      defmodule Sync do
        def push(id) do
          prepare(id)
          user = Accounts.fetch(id)
          plan = Billing.plan_for(user)
          Audit.record(user, plan)
          :pushed
        end

        def pull(id, opts) do
          user = Accounts.fetch(id)
          finish(opts)
          plan = Billing.plan_for(user)
          prepare(id)
          Audit.record(user, plan)
        end
      end
      """

      assert [] = analyze(source)
    end

    test "reports two identical bodies once" do
      source = ~S"""
      defmodule Sync do
        def push(id) do
          user = Accounts.fetch(id)
          plan = Billing.plan_for(user)
          Audit.record(user, plan)
          finish(id)
        end

        def pull(id) do
          user = Accounts.fetch(id)
          plan = Billing.plan_for(user)
          Audit.record(user, plan)
          finish(id)
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.occurrences == 2
    end
  end

  describe "variable reuse" do
    test "ignores bodies that differ in which variable is reused" do
      source = ~S"""
      defmodule Calc do
        def first(a, b) do
          combine(scale(a, b), offset(a, :x), offset(b, :y), offset(a, :z))
        end

        def second(a, b) do
          combine(scale(a, b), offset(b, :x), offset(a, :y), offset(a, :z))
        end
      end
      """

      assert [] = analyze(source)
    end
  end

  describe "check/2 — locating the copies" do
    @two_functions ~S"""
    defmodule Users do
      def actives(users) do
        users
        |> Enum.filter(& &1.active)
        |> Enum.map(& &1.name)
        |> Enum.uniq()
        |> Enum.sort()
      end

      defp pending(users, _opts) do
        users
        |> Enum.filter(& &1.active)
        |> Enum.map(& &1.name)
        |> Enum.uniq()
        |> Enum.sort()
      end
    end
    """

    test "names the functions the copies are in" do
      assert [issue] = analyze(@two_functions, source_path: "lib/users.ex")
      assert issue.message =~ "across 2 functions: `actives/1`, `pending/2`"
    end

    test "lists every copy in meta.locations" do
      assert [issue] = analyze(@two_functions, source_path: "lib/users.ex")
      assert issue.meta.locations == ["lib/users.ex:3-7", "lib/users.ex:11-15"]
    end

    test "the message has no line numbers" do
      assert [issue] = analyze(@two_functions, source_path: "lib/users.ex")
      assert [shifted] = analyze("\n\n\n" <> @two_functions, source_path: "lib/users.ex")

      assert shifted.meta.line == issue.meta.line + 3
      assert shifted.message == issue.message
    end
  end

  describe "check/2 — size floor" do
    @one_liners ~S"""
    defmodule Releases do
      def purge(release) do
        log(release)
        Release.delete(release, force: true) |> Repo.delete!() |> Audit.record(:purge, by: :system)
      end

      def retire(release) do
        notify(release)
        Release.delete(release, force: true) |> Repo.delete!() |> Audit.record(:purge, by: :system)
      end
    end
    """

    test "does not flag a one-line expression under 30 nodes written in two functions" do
      assert [] = analyze(@one_liners)
    end

    test "min_lines: 1 reports it" do
      assert [issue] = analyze(@one_liners, min_lines: 1)
      assert issue.meta.size < 30
    end

    test "flags a one-line expression of 30 nodes or more" do
      source = ~S"""
      defmodule Report do
        def first(a, b, c) do
          log(a)
          Enum.zip([Enum.map(a, &f/1), Enum.map(b, &g/1), Enum.map(c, &h/1)]) |> Enum.map(&Tuple.to_list/1) |> Enum.map(&Enum.sum/1) |> Enum.reject(&(&1 == 0)) |> Enum.sort(:desc) |> Enum.take(10)
        end

        def second(a, b, c) do
          warn(a)
          Enum.zip([Enum.map(a, &f/1), Enum.map(b, &g/1), Enum.map(c, &h/1)]) |> Enum.map(&Tuple.to_list/1) |> Enum.map(&Enum.sum/1) |> Enum.reject(&(&1 == 0)) |> Enum.sort(:desc) |> Enum.take(10)
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.size >= 30
    end
  end

  describe "check/2 — one function called with different arguments" do
    defp modal(hide_classes) do
      """
      defmodule Modal do
        def show(js, id) do
          JS.show(js, to: id)
          |> JS.transition(
            {"ease-out duration-200", "opacity-0", "opacity-100"},
            to: "##{"\#{id}"}-container"
          )
        end

        def hide(js, id) do
          JS.hide(js, to: id)
          |> JS.transition(
            #{hide_classes},
            to: "##{"\#{id}"}-container"
          )
        end
      end
      """
    end

    test "ignores two call sites that pass different data" do
      assert [] = analyze(modal(~S|{"ease-in duration-200", "opacity-100", "opacity-0"}|), min_lines: 1)
    end

    test "flags two call sites that pass the same data" do
      assert [_] = analyze(modal(~S|{"ease-out duration-200", "opacity-0", "opacity-100"}|), min_lines: 1)
    end
  end
end
