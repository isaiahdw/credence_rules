defmodule CredenceRules.CrossFile.NearDuplicateTest do
  use ExUnit.Case, async: true

  alias CredenceRules.CrossFile.{DuplicateBlock, NearDuplicate}

  defp file(path, source), do: {path, Code.string_to_quoted!(source)}

  defp module(name, function), do: "defmodule #{name} do\n#{function}end\n"

  @orders """
    def export(orders, opts) do
      rows = Enum.map(orders, &Shop.Row.from_order/1)
      header = Shop.Csv.header(:orders, opts)
      path = Shop.Storage.tmp_path("orders")
      limit = Keyword.get(opts, :limit, 100)
      File.write!(path, Shop.Csv.encode([header | Enum.take(rows, limit)]))
      Shop.Audit.record(:export, path)
      {:ok, path}
    end
  """

  # `@orders` with a renamed argument, another row builder, another
  # atom, and one statement removed.
  @invoices """
    def export(invoices, opts) do
      rows = Enum.map(invoices, &Shop.Row.from_invoice/1)
      header = Shop.Csv.header(:invoices, opts)
      path = Shop.Storage.tmp_path("invoices")
      limit = Keyword.get(opts, :limit, 100)
      File.write!(path, Shop.Csv.encode([header | Enum.take(rows, limit)]))
      {:ok, path}
    end
  """

  # Shares the shape of an export without sharing its steps.
  @unrelated """
    def export(shipments, opts) do
      case Shop.Carrier.lookup(Keyword.fetch!(opts, :carrier)) do
        {:ok, carrier} ->
          shipments
          |> Enum.group_by(& &1.region)
          |> Enum.map(fn {region, group} -> Shop.Carrier.manifest(carrier, region, group) end)
          |> Enum.reject(&is_nil/1)

        {:error, reason} ->
          Shop.Audit.record(:export_failed, reason)
          []
      end
    end
  """

  @opts [min_nodes: 30]

  describe "check/2 — flagged" do
    test "flags two functions that differ in a few places" do
      files = [file("a.ex", module("A", @orders)), file("b.ex", module("B", @invoices))]

      assert [issue] = NearDuplicate.check(files, @opts)
      assert issue.rule == :cross_file_near_duplicate
      assert issue.meta.path == "a.ex"
      assert issue.meta.line == 2
      assert ["a.ex:2-" <> _, "b.ex:2-" <> _] = issue.meta.locations
      assert issue.meta.files == ["a.ex", "b.ex"]
      assert issue.meta.functions == ["a.ex#export/2", "b.ex#export/2"]
      assert issue.meta.similarity >= 0.9 and issue.meta.similarity < 1.0
      assert issue.message =~ "`export/2` is a near-duplicate of `export/2` (b.ex)"
    end

    test "groups three near-duplicates into one finding" do
      refunds = String.replace(@invoices, "invoice", "refund")

      files = [
        file("a.ex", module("A", @orders)),
        file("b.ex", module("B", @invoices)),
        file("c.ex", module("C", refunds))
      ]

      assert [issue] = NearDuplicate.check(files, @opts)
      assert issue.meta.functions == ["a.ex#export/2", "b.ex#export/2", "c.ex#export/2"]
    end

    test "flags a multi-clause function with one clause changed" do
      clauses = fn last ->
        """
          def label(:active, user), do: Shop.Status.render(:on, user.name)
          def label(:paused, user), do: Shop.Status.render(:hold, user.name)
          def label(:closed, user), do: Shop.Status.render(:off, user.name)
          def label(:banned, user), do: Shop.Status.render(:gone, user.name)
          def label(:trial, user), do: Shop.Status.render(:new, user.name)
          def label(:legacy, user), do: Shop.Status.render(:old, user.name)
          #{last}
        """
      end

      files = [
        file("a.ex", module("A", clauses.("def label(other, _user), do: Shop.Status.unknown(other)"))),
        file("b.ex", module("B", clauses.("def label(_other, user), do: Shop.Status.missing(user)")))
      ]

      assert [issue] = NearDuplicate.check(files, @opts)
      assert issue.meta.functions == ["a.ex#label/2", "b.ex#label/2"]
    end

    test "same_file: true compares functions of one file" do
      source = module("A", @orders <> String.replace(@invoices, "def export", "def export_invoices"))

      assert [] = NearDuplicate.check([file("a.ex", source)], @opts)

      assert [issue] = NearDuplicate.check([file("a.ex", source)], [same_file: true] ++ @opts)
      assert issue.meta.functions == ["a.ex#export/2", "a.ex#export_invoices/2"]
    end
  end

  describe "check/2 — not flagged" do
    test "ignores an exact duplicate, which cross_file_duplicate_block reports" do
      renamed = String.replace(@orders, "opts", "options")
      files = [file("a.ex", module("A", @orders)), file("b.ex", module("B", renamed))]

      assert [] = NearDuplicate.check(files, @opts)
      assert [_] = DuplicateBlock.check(files, [])
    end

    test "ignores a pair dominated by one identical block" do
      shared = """
          with {:ok, user} <- Shop.Accounts.fetch(id),
               {:ok, plan} <- Shop.Billing.plan(user),
               {:ok, quota} <- Shop.Billing.quota(plan, user),
               :ok <- Shop.Audit.record(user, plan, quota) do
            {:ok, {user, plan, quota}}
          end
      """

      a = "  def load(id) do\n    Shop.Metrics.count(:load_a)\n#{shared}  end\n"
      b = "  def load(id) do\n    Shop.Trace.span(:load_b, id)\n#{shared}  end\n"
      files = [file("a.ex", module("A", a)), file("b.ex", module("B", b))]

      assert [] = NearDuplicate.check(files, @opts)
      assert [_] = DuplicateBlock.check(files, [])
    end

    test "ignores functions with a similar outline and different steps" do
      files = [file("a.ex", module("A", @orders)), file("b.ex", module("B", @unrelated))]

      assert [] = NearDuplicate.check(files, @opts)
    end

    test "ignores lookup tables written as clauses" do
      table = fn last ->
        rows = for n <- 1..12, do: "  def code(:k#{n}), do: #{n}\n"
        Enum.join(rows) <> "  def code(#{last}), do: 0\n"
      end

      files = [file("a.ex", module("A", table.(":other"))), file("b.ex", module("B", table.("_any")))]

      assert [] = NearDuplicate.check(files, @opts)
    end

    test "ignores functions below :min_nodes" do
      files = [file("a.ex", module("A", @orders)), file("b.ex", module("B", @invoices))]

      assert [] = NearDuplicate.check(files, min_nodes: 500)
    end

    test "the default :min_nodes ignores short functions" do
      a = "  def area(shape), do: Shop.Geometry.area(shape, :metric) * 2\n"
      b = "  def area(shape), do: Shop.Geometry.area(shape, :imperial) * 3 + 1\n"
      files = [file("a.ex", module("A", a)), file("b.ex", module("B", b))]

      assert [] = NearDuplicate.check(files, [])
    end

    test "ignores functions above :max_nodes" do
      files = [file("a.ex", module("A", @orders)), file("b.ex", module("B", @invoices))]

      assert [] = NearDuplicate.check(files, [max_nodes: 40] ++ @opts)
    end

    test ":min_similarity raises the bar" do
      files = [file("a.ex", module("A", @orders)), file("b.ex", module("B", @invoices))]

      assert [] = NearDuplicate.check(files, [min_similarity: 0.99] ++ @opts)
    end

    test "exclude_paths removes a file from the comparison" do
      files = [file("a.ex", module("A", @orders)), file("gen/b.ex", module("B", @invoices))]

      assert [_] = NearDuplicate.check(files, @opts)
      assert [] = NearDuplicate.check(files, [exclude_paths: ["gen/"]] ++ @opts)
    end
  end

  describe "check/2 — stability" do
    test "file order does not change the findings" do
      files = [
        file("a.ex", module("A", @orders)),
        file("b.ex", module("B", @invoices)),
        file("c.ex", module("C", @unrelated))
      ]

      assert NearDuplicate.check(files, @opts) == NearDuplicate.check(Enum.reverse(files), @opts)
    end

    test "cluster_id survives an edit inside a member" do
      edited = String.replace(@invoices, ":limit, 100", ":limit, 250")

      [before] =
        NearDuplicate.check([file("a.ex", module("A", @orders)), file("b.ex", module("B", @invoices))], @opts)

      [later] =
        NearDuplicate.check([file("a.ex", module("A", @orders)), file("b.ex", module("B", edited))], @opts)

      assert before.meta.cluster_id == later.meta.cluster_id
      assert before.message == later.message
    end

    test "reads a Sourceror parse" do
      files = [
        {"a.ex", Sourceror.parse_string!(module("A", @orders))},
        {"b.ex", Sourceror.parse_string!(module("B", @invoices))}
      ]

      assert [_] = NearDuplicate.check(files, @opts)
    end
  end

  describe "similarity/2" do
    defp ast(source), do: Code.string_to_quoted!(source)

    test "is 1.0 for trees differing only in names and literals" do
      assert NearDuplicate.similarity(ast("x = foo(a, 1)"), ast("y = foo(b, 2)")) == 1.0
    end

    test "is 0.0 for trees sharing nothing" do
      assert NearDuplicate.similarity(ast("foo(a)"), ast(":ok")) == 0.0
    end

    test "an inserted statement keeps the statements after it aligned" do
      a = ast("one(x)\ntwo(x)\nthree(x)\nfour(x)")
      b = ast("one(x)\nextra(x)\ntwo(x)\nthree(x)\nfour(x)")

      # Every node of `a` lines up; only `extra(x)` is unmatched.
      assert_in_delta NearDuplicate.similarity(a, b), 2 * 9 / (9 + 11), 0.001
    end

    test "is symmetric" do
      a = ast("one(x)\ntwo(x, y)\nthree(x)")
      b = ast("one(x)\nthree(x)\nfive(y)\nsix(1)")

      assert NearDuplicate.similarity(a, b) == NearDuplicate.similarity(b, a)
    end
  end
end
