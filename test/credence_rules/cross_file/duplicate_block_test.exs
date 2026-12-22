defmodule CredenceRules.CrossFile.DuplicateBlockTest do
  use ExUnit.Case, async: true

  alias CredenceRules.CrossFile.DuplicateBlock

  defp file(path, source), do: {path, Code.string_to_quoted!(source)}

  describe "check/2 — flagged" do
    test "flags a duplicate pipeline in two files" do
      # References MyApp.Source (a non-stdlib module), so it's a real
      # cross-file duplicate, not a stdlib-only language idiom.
      pipeline = """
      MyApp.Source.stream(x)
      |> Enum.filter(& &1.active)
      |> Enum.map(& &1.name)
      |> Enum.uniq()
      |> Enum.sort()
      """

      files = [
        file("a.ex", "defmodule A do\n  def go(x), do: " <> pipeline <> "end\n"),
        file("b.ex", "defmodule B do\n  def go(x), do: " <> pipeline <> "end\n")
      ]

      assert [issue] = DuplicateBlock.check(files, [])
      assert issue.rule == :cross_file_duplicate_block
      assert issue.meta.occurrences == 2
      assert Enum.sort(issue.meta.files) == ["a.ex", "b.ex"]
      assert issue.meta.line == 2
      assert ["a.ex:2-" <> _, "b.ex:2-" <> _] = issue.meta.locations
    end

    test "flags a duplicate across three files" do
      block = """
      with {:ok, a} <- Steps.one(x),
           {:ok, b} <- Steps.two(a),
           {:ok, c} <- Steps.three(b) do
        {:ok, c}
      end
      """

      files = [
        file("a.ex", "defmodule A do\n  def go(x), do: " <> block <> "end\n"),
        file("b.ex", "defmodule B do\n  def go(x), do: " <> block <> "end\n"),
        file("c.ex", "defmodule C do\n  def go(x), do: " <> block <> "end\n")
      ]

      assert [issue] = DuplicateBlock.check(files, [])
      assert issue.meta.occurrences == 3
      assert Enum.sort(issue.meta.files) == ["a.ex", "b.ex", "c.ex"]
    end

    test "attaches finding to lexicographically-smallest path" do
      pipeline = """
      MyApp.Source.stream(x)
      |> Enum.filter(& &1.active)
      |> Enum.map(& &1.name)
      |> Enum.uniq()
      |> Enum.sort()
      """

      files = [
        file("zzz.ex", "defmodule Z do\n  def go(x), do: " <> pipeline <> "end\n"),
        file("aaa.ex", "defmodule A do\n  def go(x), do: " <> pipeline <> "end\n")
      ]

      assert [issue] = DuplicateBlock.check(files, [])
      assert issue.meta.path == "aaa.ex"
    end
  end

  describe "check/2 — not flagged" do
    test "ignores duplicates within one file (other rules handle that)" do
      pipeline = """
      MyApp.Source.stream(x)
      |> Enum.filter(& &1.active)
      |> Enum.map(& &1.name)
      |> Enum.uniq()
      |> Enum.sort()
      """

      files = [
        file(
          "a.ex",
          "defmodule A do\n  def go(x), do: " <>
            pipeline <> "  def go2(x), do: " <> pipeline <> "end\n"
        )
      ]

      assert [] = DuplicateBlock.check(files, [])
    end

    test "ignores small duplicates (below threshold)" do
      files = [
        file("a.ex", "defmodule A do\n  def go(x), do: foo(x)\nend\n"),
        file("b.ex", "defmodule B do\n  def go(x), do: foo(x)\nend\n")
      ]

      assert [] = DuplicateBlock.check(files, [])
    end

    test "ignores when files have no shared structure" do
      files = [
        file("a.ex", "defmodule A do\n  def go, do: :first\nend\n"),
        file("b.ex", "defmodule B do\n  def go, do: :second\nend\n")
      ]

      assert [] = DuplicateBlock.check(files, [])
    end
  end

  describe "language idioms" do
    test "ignores a stdlib-only optional-lookup idiom across files" do
      block = """
      case Map.get(opts, :timeout) do
        nil -> Application.get_env(:app, :default_timeout)
        value -> value
      end
      """

      files = [
        file("a.ex", "defmodule A do\n  def t(opts), do: " <> block <> "end\n"),
        file("b.ex", "defmodule B do\n  def t(opts), do: " <> block <> "end\n")
      ]

      assert [] = DuplicateBlock.check(files, [])
    end

    test "ignores a Logger error-log idiom across files" do
      block = """
      case run(x) do
        :ok -> :ok
        {:error, reason} -> Logger.warning("[M] failed: \#{inspect(reason)}")
      end
      """

      files = [
        file("a.ex", "defmodule A do\n  def t(x), do: " <> block <> "end\n"),
        file("b.ex", "defmodule B do\n  def t(x), do: " <> block <> "end\n")
      ]

      assert [] = DuplicateBlock.check(files, [])
    end

    test "flags the same idiom once it calls a project module" do
      block = """
      case Map.get(opts, :store) do
        nil -> MyApp.Store.default()
        value -> value
      end
      """

      files = [
        file("a.ex", "defmodule A do\n  def t(opts), do: " <> block <> "end\n"),
        file("b.ex", "defmodule B do\n  def t(opts), do: " <> block <> "end\n")
      ]

      assert [_] = DuplicateBlock.check(files, [])
    end

    test "flag_language_idioms: true reports stdlib-only duplicates" do
      block = """
      case Map.get(opts, :timeout) do
        nil -> Application.get_env(:app, :default_timeout)
        value -> value
      end
      """

      files = [
        file("a.ex", "defmodule A do\n  def t(opts), do: " <> block <> "end\n"),
        file("b.ex", "defmodule B do\n  def t(opts), do: " <> block <> "end\n")
      ]

      assert [_] = DuplicateBlock.check(files, flag_language_idioms: true)
    end

    test "extra_stdlib_modules treats a project namespace as stdlib" do
      block = """
      case Map.get(opts, :store) do
        nil -> MyApp.Store.default()
        value -> value
      end
      """

      files = [
        file("a.ex", "defmodule A do\n  def t(opts), do: " <> block <> "end\n"),
        file("b.ex", "defmodule B do\n  def t(opts), do: " <> block <> "end\n")
      ]

      assert [] = DuplicateBlock.check(files, extra_stdlib_modules: [:MyApp])
    end
  end

  describe "facade / behaviour mirrors" do
    # The behaviour's @callback and the facade's @spec share the inner
    # `name(args) :: ret` signature. It references project types, so it
    # survives the language-idiom filter — the mirror filter is what
    # drops it.
    @behaviour_file """
    defmodule MyApp.Thread.Adapter do
      @callback start_link(MyApp.Thread.Config.t()) ::
                  {:ok, MyApp.Thread.Session.t()} | {:error, term()}
    end
    """

    @facade_file """
    defmodule MyApp.Thread do
      @spec start_link(MyApp.Thread.Config.t()) ::
              {:ok, MyApp.Thread.Session.t()} | {:error, term()}
      def start_link(config), do: adapter().start_link(config)

      defp adapter, do: Application.get_env(:my_app, :thread_adapter, Default)
    end
    """

    test "ignores a @callback / @spec signature mirror across files" do
      files = [
        file("lib/my_app/thread/adapter.ex", @behaviour_file),
        file("lib/my_app/thread.ex", @facade_file)
      ]

      assert [] = DuplicateBlock.check(files, [])
    end

    test "flag_interface_mirrors: true reports the mirror" do
      files = [
        file("lib/my_app/thread/adapter.ex", @behaviour_file),
        file("lib/my_app/thread.ex", @facade_file)
      ]

      assert [_] = DuplicateBlock.check(files, flag_interface_mirrors: true, min_lines: 2)
    end

    test "ignores a duplicated @spec referencing project types" do
      spec = """
      @spec encode(MyApp.Tlv.Tag.t(), MyApp.Tlv.Value.t(), keyword()) ::
              {:ok, binary()} | {:error, MyApp.Tlv.Error.t()}
      """

      # Different impls so only the identical @spec clusters (not the
      # whole def), isolating the type-declaration drop.
      files = [
        file("a.ex", "defmodule A do\n  #{spec}  def encode(t, v, o), do: encode_a(t, v, o)\nend\n"),
        file("b.ex", "defmodule B do\n  #{spec}  def encode(t, v, o), do: encode_b(t, v, o)\nend\n")
      ]

      assert [] = DuplicateBlock.check(files, [])
      assert [_] = DuplicateBlock.check(files, flag_interface_mirrors: true)
    end

    test "still flags real shared logic that merely lives near a spec" do
      # Not a mirror: the cluster is a project-logic pipeline, not a
      # type signature or a delegation.
      block = """
      MyApp.Thread.Registry.lookup(id)
      |> MyApp.Thread.Session.touch()
      |> MyApp.Thread.Session.persist()
      |> MyApp.Thread.Telemetry.record(:touched)
      """

      files = [
        file("a.ex", "defmodule A do\n  def go(id), do: #{block}end\n"),
        file("b.ex", "defmodule B do\n  def go(id), do: #{block}end\n")
      ]

      assert [_] = DuplicateBlock.check(files, [])
    end
  end

  describe "subsumption" do
    test "reports only the largest enclosing cluster, not nested sub-clusters" do
      # A big duplicated block contains smaller duplicated sub-blocks
      # at every level. Only the outer one should report.
      block = """
      case MyApp.Source.load(x) do
        {:ok, v} ->
          v
          |> Enum.filter(& &1.active)
          |> Enum.map(& &1.name)
          |> Enum.uniq()
          |> Enum.sort()

        {:error, _} ->
          []
      end
      """

      files = [
        file("a.ex", "defmodule A do\n  def go(x), do: " <> block <> "end\n"),
        file("b.ex", "defmodule B do\n  def go(x), do: " <> block <> "end\n")
      ]

      # Should be exactly one finding even though the inner pipeline
      # also duplicates between the two files.
      assert [_] = DuplicateBlock.check(files, [])
    end
  end

  describe "multi-clause functions" do
    # Each clause is below the node threshold; the function as a whole
    # is above it.
    defp status_module(name, function, last_clause) do
      """
      defmodule #{name} do
        @moduledoc false
        def #{function}(:active), do: MyApp.Status.label(:on)
        def #{function}(:paused), do: MyApp.Status.label(:hold)
        def #{function}(:closed), do: MyApp.Status.label(:off)
        #{last_clause}

        def other_#{name}, do: :#{name}
      end
      """
    end

    test "flags a function whose clauses are each below the threshold" do
      last = "def label(other), do: MyApp.Status.unknown(other)"

      files = [
        file("a.ex", status_module("A", "label", last)),
        file("b.ex", status_module("B", "label", last))
      ]

      assert [issue] = DuplicateBlock.check(files, [])
      assert issue.meta.occurrences == 2
      assert issue.meta.size >= 20
    end

    test "flags the function under another name" do
      files = [
        file("a.ex", status_module("A", "label", "def label(other), do: MyApp.Status.unknown(other)")),
        file("b.ex", status_module("B", "title", "def title(other), do: MyApp.Status.unknown(other)"))
      ]

      assert [_] = DuplicateBlock.check(files, [])
    end

    test "ignores functions sharing only one small clause" do
      a = """
      defmodule A do
        def label(:active), do: MyApp.Status.label(:on)
        def label(other), do: MyApp.Status.unknown(other)
        def other_a, do: :a
      end
      """

      b = """
      defmodule B do
        def label(:archived), do: MyApp.Archive.describe(:gone, :forever)
        def label(other), do: MyApp.Status.unknown(other)
        def other_b, do: :b
      end
      """

      assert [] = DuplicateBlock.check([file("a.ex", a), file("b.ex", b)], [])
    end
  end

  describe "runs of adjacent forms" do
    @run """
        user = MyApp.Accounts.fetch(id)
        plan = MyApp.Billing.plan(user)
        MyApp.Audit.record(user, plan)
    """

    defp function_with(run, before, later) do
      fn name ->
        "defmodule #{name} do\n  def go(id) do\n    #{before}\n#{run}    #{later}\n  end\nend\n"
      end
    end

    test "flags a run of statements that are each below the threshold" do
      files = [
        file("a.ex", function_with(@run, "start_a(id)", ":a").("A")),
        file("b.ex", function_with(@run, "start_b(id, 1)", "{:b, id}").("B"))
      ]

      assert [issue] = DuplicateBlock.check(files, [])
      assert issue.meta.occurrences == 2
    end

    test "flags a run in one file matching a whole body in another" do
      files = [
        file("a.ex", function_with(@run, "start_a(id)", ":a").("A")),
        file("b.ex", "defmodule B do\n  def go(id) do\n#{@run}  end\nend\n")
      ]

      assert [_] = DuplicateBlock.check(files, [])
    end

    test "ignores statements that match only when not adjacent" do
      interleaved = """
          user = MyApp.Accounts.fetch(id)
          Logger.info("fetched")
          plan = MyApp.Billing.plan(user)
          Logger.info("planned")
          MyApp.Audit.record(user, plan)
      """

      files = [
        file("a.ex", function_with(@run, "start_a(id)", ":a").("A")),
        file("b.ex", function_with(interleaved, "start_b(id, 1)", "{:b, id}").("B"))
      ]

      assert [] = DuplicateBlock.check(files, [])
    end

    test "max_window: 1 turns runs off" do
      files = [
        file("a.ex", function_with(@run, "start_a(id)", ":a").("A")),
        file("b.ex", function_with(@run, "start_b(id, 1)", "{:b, id}").("B"))
      ]

      assert [] = DuplicateBlock.check(files, max_window: 1)
    end

    test "reports a run longer than the window once" do
      long_run = """
          user = MyApp.Accounts.fetch(id)
          plan = MyApp.Billing.plan(user)
          MyApp.Audit.record(user, plan)
          quota = MyApp.Billing.quota(plan, user)
          MyApp.Mailer.notify(user, quota)
          MyApp.Metrics.count(:checked, quota)
      """

      files = [
        file("a.ex", function_with(long_run, "start_a(id)", ":a").("A")),
        file("b.ex", function_with(long_run, "start_b(id, 1)", "{:b, id}").("B"))
      ]

      assert [_] = DuplicateBlock.check(files, [])
    end

    test "reports a whole duplicated body once, not its runs" do
      body = "defmodule NAME do\n  def go(id) do\n#{@run}    MyApp.Metrics.count(:done, id)\n  end\nend\n"

      files = [
        file("a.ex", String.replace(body, "NAME", "A")),
        file("b.ex", String.replace(body, "NAME", "B"))
      ]

      assert [issue] = DuplicateBlock.check(files, [])
      assert issue.meta.occurrences == 2
    end

    test "ignores a run of mirrored type declarations" do
      specs = """
        @spec open(MyApp.Tlv.Tag.t()) :: MyApp.Tlv.Handle.t()
        @spec close(MyApp.Tlv.Handle.t()) :: MyApp.Tlv.Result.t()
      """

      files = [
        file("a.ex", "defmodule A do\n#{specs}  def a, do: :a\nend\n"),
        file("b.ex", "defmodule B do\n#{specs}  def b(x), do: x\n  def c, do: 3\nend\n")
      ]

      assert [] = DuplicateBlock.check(files, [])
      assert [_] = DuplicateBlock.check(files, flag_interface_mirrors: true)
    end
  end

  describe "determinism" do
    test "file order does not change the findings" do
      last = "def label(other), do: MyApp.Status.unknown(other)"

      files = [
        file("a.ex", status_module("A", "label", last)),
        file("b.ex", status_module("B", "label", last)),
        file("c.ex", function_with(@run, "start_a(id)", ":a").("C")),
        file("d.ex", function_with(@run, "start_b(id, 1)", "{:b, id}").("D"))
      ]

      assert DuplicateBlock.check(files, []) == DuplicateBlock.check(Enum.reverse(files), [])
    end
  end

  describe "test-only clusters" do
    @small_block """
    conn = MyApp.Conn.build(x)
    assert MyApp.Conn.get(conn, "/a").status == 200
    assert MyApp.Conn.get(conn, "/b").status == 200
    """

    defp test_file(path, name, body) do
      file(path, "defmodule #{name} do\n  def run(x) do\n" <> body <> "  end\nend\n")
    end

    test "ignores a small block whose every copy is in a *_test.exs file" do
      files = [
        test_file("test/a_test.exs", "ATest", @small_block),
        test_file("test/b_test.exs", "BTest", @small_block)
      ]

      assert [] = DuplicateBlock.check(files, [])
      assert [_] = DuplicateBlock.check(files, min_test_nodes: 20)
    end

    test "flags the same block when one copy is in lib" do
      files = [
        test_file("lib/a.ex", "A", @small_block),
        test_file("test/b_test.exs", "BTest", @small_block)
      ]

      assert [_] = DuplicateBlock.check(files, [])
    end

    test "flags the same block when the copies are in test support" do
      files = [
        test_file("test/support/conn_case.ex", "ConnCase", @small_block),
        test_file("test/support/data_case.ex", "DataCase", @small_block)
      ]

      assert [_] = DuplicateBlock.check(files, [])
    end

    test "flags a large block copied between test files" do
      block =
        Enum.map_join(1..8, "\n", fn i ->
          "assert MyApp.Conn.get(MyApp.Conn.build(x), \"/p#{i}\").status == #{200 + i}"
        end) <> "\n"

      files = [
        test_file("test/a_test.exs", "ATest", block),
        test_file("test/b_test.exs", "BTest", block)
      ]

      assert [issue] = DuplicateBlock.check(files, max_window: 8)
      assert issue.meta.size >= 60
    end
  end

  describe "size floor" do
    defp caller(path, name, before, statement) do
      file(path, "defmodule #{name} do\n  def run(a, b) do\n    #{before}\n    #{statement}\n  end\nend\n")
    end

    @call "MyApp.Jobs.enqueue(MyApp.Worker, %{id: a.id, kind: :sync}, queue: :default, at: b)"

    defp callers do
      [caller("lib/a.ex", "A", "prepare(a)", @call), caller("lib/b.ex", "B", "b = a.at || now()", @call)]
    end

    test "ignores a single call statement shared by two files" do
      assert [] = DuplicateBlock.check(callers(), [])
    end

    test "min_lines: 1 reports it" do
      assert [issue] = DuplicateBlock.check(callers(), min_lines: 1)
      assert issue.meta.size < 30
    end

    test "ignores a one-line wrapper followed by a doc attribute" do
      wrapper = fn name, topic, rest ->
        """
        defmodule #{name} do
          def subscribe(id) do
            MyApp.PubSub.subscribe(MyApp.PubSub, "#{topic}:" <> to_string(id), link: true)
          end

          @doc "Unsubscribes."
          #{rest}
        end
        """
      end

      files = [
        file("lib/a.ex", wrapper.("A", "apps", "def unsubscribe(id), do: MyApp.PubSub.drop(id)")),
        file("lib/b.ex", wrapper.("B", "users", "def stop(a, b), do: {a, b}"))
      ]

      assert [] = DuplicateBlock.check(files, [])
      assert [_] = DuplicateBlock.check(files, min_lines: 2)
    end

    test "flags a three-line block under 30 nodes" do
      block = """
      defmodule NAME do
        def run(conn, id) do
          BEFORE
          record = MyApp.Store.fetch!(id)
          conn = assign(conn, :record, record)
          MyApp.Web.render(conn, :show)
        end
      end
      """

      files = [
        file("lib/a.ex", block |> String.replace("NAME", "A") |> String.replace("BEFORE", "check(id)")),
        file("lib/b.ex", block |> String.replace("NAME", "B") |> String.replace("BEFORE", "id = id + 1"))
      ]

      assert [issue] = DuplicateBlock.check(files, [])
      assert issue.meta.size < 30
    end
  end
end
