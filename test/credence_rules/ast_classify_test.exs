defmodule CredenceRules.AstClassifyTest do
  use ExUnit.Case, async: true

  alias CredenceRules.AstClassify

  defp q(source), do: Code.string_to_quoted!(source)
  defp s(source), do: Sourceror.parse_string!(source)

  describe "pure_data?/1" do
    test "true for a flat numeric table row" do
      assert AstClassify.pure_data?(q("[0, 1, 2, 3, 4, 5, 6, 7, 8, 9]"))
    end

    test "true for nested tuples and atoms" do
      assert AstClassify.pure_data?(q("{{:context, 1}, {:type, :foo}}"))
    end

    test "true for a keyword list of variable values" do
      assert AstClassify.pure_data?(q("[serial: serial, issuer: dn, not_after: ts]"))
    end

    test "true for signed numeric literals" do
      assert AstClassify.pure_data?(q("[-5, 3.0, -1]"))
    end

    test "true for maps and structs of data" do
      assert AstClassify.pure_data?(q("%{a: 1, b: var, c: :ok}"))
      assert AstClassify.pure_data?(q("%Range{first: a, last: b}"))
    end

    test "true through Sourceror's __block__ literal wrappers" do
      # Sourceror wraps literals and list literals in `__block__` nodes;
      # a data table parsed by Sourceror is a tree of those wrappers.
      assert AstClassify.pure_data?(s("[0, 1, 2, 3, 4, 5, 6, 7]"))
      assert AstClassify.pure_data?(s("[serial: serial, issuer: dn]"))
    end

    test "false when a function call is present" do
      refute AstClassify.pure_data?(q("Tlv.encode(:context, 1)"))
      refute AstClassify.pure_data?(q("[a: compute(x)]"))
    end

    test "false for operators and control-flow" do
      refute AstClassify.pure_data?(q("(flags &&& 1) != 0"))
      refute AstClassify.pure_data?(q("case x do nil -> d; v -> v end"))
    end
  end

  describe "references_module?/2" do
    test "true for an aliased non-stdlib call" do
      assert AstClassify.references_module?(q("MyApp.Store.load(id)"))
      assert AstClassify.references_module?(q("MyApp.Deep.Mod.run(x, y)"))
    end

    test "false for stdlib-only idioms" do
      refute AstClassify.references_module?(q("case Map.get(m, k) do nil -> d; v -> v end"))
      refute AstClassify.references_module?(q(~s|Logger.warning("[M] failed: \#{inspect(r)}")|))
      refute AstClassify.references_module?(q("try do x rescue _ -> :error end"))

      refute AstClassify.references_module?(
               q("x |> Enum.filter(& &1.active) |> Enum.map(& &1.name) |> Enum.sort()")
             )
    end

    test "false for local and bare Kernel calls" do
      refute AstClassify.references_module?(q("decode(x)"))
      refute AstClassify.references_module?(q("inspect(reason)"))
    end

    test "extra_stdlib_modules widens what counts as stdlib" do
      ast = q("MyApp.Store.load(id)")
      assert AstClassify.references_module?(ast)
      refute AstClassify.references_module?(ast, extra_stdlib_modules: [:MyApp])
    end

    test "a custom module shadowing a stdlib name still counts as stdlib by root" do
      # Root-segment matching: `Enum.x` is exempt; we don't try to tell
      # a project's own `Enum` apart from the standard one.
      refute AstClassify.references_module?(q("Enum.each(list, &run/1)"))
    end
  end

  describe "formatting_only?/2" do
    test "true for a Logger call with inspect interpolation" do
      assert AstClassify.formatting_only?(q(~s|Logger.error("open failed: \#{inspect(reason)}")|))
      assert AstClassify.formatting_only?(s(~s|Logger.error("open failed: \#{inspect(reason)}")|))
    end

    test "true for a log line followed by a data return" do
      assert AstClassify.formatting_only?(q(~s|(Logger.warning("[M] failed: \#{inspect(r)}"); {:stop, r})|))
    end

    test "true through a stdlib-only branch (Exception.message)" do
      assert AstClassify.formatting_only?(
               q("try do work() rescue e -> Logger.error(Exception.message(e)) end")
             )
    end

    test "false once the subtree also calls a project module" do
      refute AstClassify.formatting_only?(q(~s|(Audit.record(r); Logger.error("failed: \#{inspect(r)}"))|))
    end

    test "false when there's no formatting call at all" do
      refute AstClassify.formatting_only?(q("case Map.get(m, k) do nil -> parse(k); v -> v end"))
      refute AstClassify.formatting_only?(q("case :os.type() do {:unix, _} -> a(); _ -> b() end"))
    end

    test "true for Mix.shell() CLI output (with and without inspect)" do
      assert AstClassify.formatting_only?(q(~s|Mix.shell().info("done syncing records")|))
      assert AstClassify.formatting_only?(q(~s|Mix.shell().error("failed: \#{inspect(reason)}")|))
      assert AstClassify.formatting_only?(s(~s|Mix.shell().info("done")|))
    end

    test "true for OptionParser.parse CLI scaffolding" do
      assert AstClassify.formatting_only?(q("OptionParser.parse(argv, strict: [foo: :string])"))
      assert AstClassify.formatting_only?(q("OptionParser.parse!(argv, strict: [bar: :integer])"))
    end

    test "true for Integer.to_string hex formatting" do
      assert AstClassify.formatting_only?(q("Integer.to_string(value, 16)"))
    end

    test "false when CLI scaffolding also calls a project module" do
      refute AstClassify.formatting_only?(q("Mix.shell().info(MyApp.Report.render(data))"))
    end
  end

  describe "lookup_table?/1" do
    test "true for clauses mapping patterns to data" do
      assert AstClassify.lookup_table?(q("def code(:low), do: 1\ndef code(:high), do: 2"))
      assert AstClassify.lookup_table?(q("defp label({:ok, _}), do: {:done, \"ok\"}"))
    end

    test "true under a Sourceror parse" do
      assert AstClassify.lookup_table?(
               Sourceror.parse_string!("def code(:low), do: 1\ndef code(:high), do: 2")
             )
    end

    test "false when a clause computes its result" do
      refute AstClassify.lookup_table?(q("def code(:low), do: 1\ndef code(other), do: lookup(other)"))
    end

    test "false for a guarded clause" do
      refute AstClassify.lookup_table?(q("def code(n) when n > 1, do: :many"))
    end

    test "false for a block that is not definitions" do
      refute AstClassify.lookup_table?(q("x = 1\n:ok"))
    end
  end

  describe "boilerplate_duplicate?/2" do
    test "a lookup table drops by default, kept behind the data flag" do
      table = q("def code(:low), do: 1\ndef code(:high), do: 2")

      assert AstClassify.boilerplate_duplicate?(table)
      refute AstClassify.boilerplate_duplicate?(table, flag_pure_data_duplicates: true)
    end

    test "data and logging idioms drop by default, kept behind their flags" do
      data = q("[serial: serial, issuer: dn, subject: dn, not_before: now]")
      log = q(~s|Logger.error("failed: \#{inspect(reason)} ctx=\#{inspect(ctx)}")|)

      assert AstClassify.boilerplate_duplicate?(data)
      refute AstClassify.boilerplate_duplicate?(data, flag_pure_data_duplicates: true)

      assert AstClassify.boilerplate_duplicate?(log)
      refute AstClassify.boilerplate_duplicate?(log, flag_logging_idioms: true)
    end
  end

  describe "plain_call?/1" do
    test "true for a call with data arguments" do
      assert AstClassify.plain_call?(
               q(~S|put_error(errors, company["name"] in [nil, ""], "name", "can't be blank")|)
             )

      assert AstClassify.plain_call?(q(~S|JS.transition({"ease-out", "opacity-0"}, to: "##{id}-container")|))
      assert AstClassify.plain_call?(q("Store.fetch(data.notebook, section.parent_id + 1)"))
    end

    test "true under a match, a with clause and a pipe step" do
      assert AstClassify.plain_call?(q("{:ok, row} = Store.fetch(store, id)"))
      assert AstClassify.plain_call?(q("acc |> put_error(blank?, :name)"))

      {:with, _, [clause | _]} = q("with {:ok, row} <- Store.fetch(store, id), do: row")
      assert AstClassify.plain_call?(clause)
    end

    test "true under a Sourceror parse" do
      assert AstClassify.plain_call?(s(~S|JS.transition({"ease-out", "opacity-0"}, to: "##{id}-container")|))
    end

    test "false when an argument is another call" do
      refute AstClassify.plain_call?(q("put_error(errors, String.trim(name) == \"\", :name)"))
      refute AstClassify.plain_call?(q(~S|Logger.info("#{Repo.count(Person)} people")|))
      refute AstClassify.plain_call?(q("add(:owner_id, references(:owners), null: false)"))
    end

    test "false when an argument is a function, a capture or a block" do
      refute AstClassify.plain_call?(q("Enum.map(items, fn item -> item.id end)"))
      refute AstClassify.plain_call?(q("Enum.map(items, & &1.id)"))
      refute AstClassify.plain_call?(q("transaction(repo) do\n  :ok\nend"))
    end

    test "false for control flow, operators, data and field access" do
      refute AstClassify.plain_call?(q("if ready?, do: a, else: b"))
      refute AstClassify.plain_call?(q("a.total + b.total"))
      refute AstClassify.plain_call?(q("%{id: id, name: name}"))
      refute AstClassify.plain_call?(q("socket.assigns.user"))
      refute AstClassify.plain_call?(q("a |> first(1) |> second(2)"))
    end
  end

  describe "varied_call?/1" do
    test "true for one call with different arguments" do
      assert AstClassify.varied_call?([q("put(acc, :name, name, 1)"), q("put(acc, :city, city, 2)")])

      assert AstClassify.varied_call?([
               q("Store.fetch(store, section_id)"),
               q("Store.fetch(store, parent_id)")
             ])
    end

    test "false when two copies are the same call" do
      refute AstClassify.varied_call?([
               q("put(acc, :name, name, 1)"),
               q("put(acc, :city, city, 2)"),
               q("put(acc,\n  :name, name, 1)")
             ])
    end

    test "false for copies that are more than one call" do
      refute AstClassify.varied_call?([q("put(acc, trim(name), 1)"), q("put(acc, trim(city), 2)")])
    end
  end

  describe "repeated_verbatim?/1" do
    test "compares code without its position" do
      assert AstClassify.repeated_verbatim?([q("f(a, 1)"), q("\n\nf(a, 1)")])
      refute AstClassify.repeated_verbatim?([q("f(a, 1)"), q("f(b, 1)"), q("f(a, 2)")])
    end
  end

  describe "ecto_fragment?/1" do
    test "true for a fragment with SQL text" do
      assert AstClassify.ecto_fragment?(q(~S|fragment("lower(?)", u.email)|))
      assert AstClassify.ecto_fragment?(s(~S|fragment("lower(?)", u.email)|))
    end

    test "false for other calls and for a fragment without SQL text" do
      refute AstClassify.ecto_fragment?(q(~S|lower("x", u.email)|))
      refute AstClassify.ecto_fragment?(q("fragment(sql, u.email)"))
    end
  end
end
