defmodule CredenceRules.CrossFile.StringToAtomUnsafeTest do
  use ExUnit.Case, async: true

  alias CredenceRules.CrossFile.StringToAtomUnsafe

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    path = Keyword.get(opts, :source_path, "lib/sample.ex")
    StringToAtomUnsafe.check([{path, ast}], opts)
  end

  defp analyze_files(files) do
    parsed =
      Enum.map(files, fn {path, source} ->
        {:ok, ast} = Code.string_to_quoted(source)
        {path, ast}
      end)

    StringToAtomUnsafe.check(parsed, [])
  end

  describe "check/2 — flagged" do
    test "flags String.to_atom/1" do
      assert [issue] = analyze(~S"String.to_atom(payload)")
      assert issue.rule == :string_to_atom_unsafe
      assert issue.message =~ "String.to_existing_atom"
    end

    test "flags :erlang.binary_to_atom/1" do
      assert [_] = analyze(~S":erlang.binary_to_atom(bin)")
    end

    test "flags :erlang.binary_to_atom/2" do
      assert [_] = analyze(~S":erlang.binary_to_atom(bin, :utf8)")
    end

    test "flags :erlang.list_to_atom/1" do
      assert [_] = analyze(~S":erlang.list_to_atom(charlist)")
    end

    test "flags :erlang.binary_to_atom/2 and String.to_atom/1 on Sourceror-parsed ASTs" do
      source = ~S"""
      defmodule MyApp.Parser do
        def a(bin), do: :erlang.binary_to_atom(bin, :utf8)
        def b(str), do: String.to_atom(str)
      end
      """

      ast = Sourceror.parse_string!(source)
      assert [_, _] = StringToAtomUnsafe.check([{"lib/my_app/parser.ex", ast}], [])
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag String.to_existing_atom" do
      assert analyze(~S"String.to_existing_atom(name)") == []
    end

    test "does NOT flag :erlang.binary_to_existing_atom" do
      assert analyze(~S":erlang.binary_to_existing_atom(bin)") == []
    end

    test "does NOT flag String.to_integer / to_float" do
      assert analyze(~S"String.to_integer(s)") == []
    end
  end

  describe "check/2 — atom-literal interpolation belongs to atom_interpolation" do
    # `:"a_#{b}"` lowers to :erlang.binary_to_atom(<<…>>, :utf8), so
    # without the split this rule reports it with advice that has no
    # sugar form. Ownership of the shape lives in AtomInterpolation.

    test "does NOT flag interpolated atom literals" do
      assert analyze(~S|:"meta_#{key}"|) == []
    end

    test "does NOT flag interpolation with a leading interpolated segment" do
      assert analyze(~S|:"#{name}.Registry"|) == []
    end

    test "DOES still flag binary_to_atom on a non-literal argument" do
      assert [_] = analyze(~S|:erlang.binary_to_atom("meta_" <> key, :utf8)|)
    end

    test "DOES still flag String.to_atom on an interpolated string" do
      # Here the advice fits — String.to_existing_atom/1 accepts the
      # same interpolated binary.
      assert [issue] = analyze(~S|String.to_atom("meta_#{key}")|)
      assert issue.message =~ "String.to_existing_atom"
    end
  end

  describe "check/2 — test files" do
    test "does NOT flag a file under test" do
      assert analyze(~S"String.to_atom(name)", source_path: "test/my_app/pool_test.exs") == []
      assert analyze(~S"String.to_atom(name)", source_path: "test/support/rpc.ex") == []
    end

    test "flags the same call under lib" do
      assert [_] = analyze(~S"String.to_atom(name)", source_path: "lib/my_app/pool.ex")
    end
  end

  describe "check/2 — allowlisted values" do
    test "does NOT flag a variable guarded with `in` on the function head" do
      source = ~S"""
      def language(name) when name in ["elixir", "erlang"], do: String.to_atom(name)
      def format(name) when name in @formats, do: String.to_atom(name)
      """

      assert analyze(source) == []
    end

    test "does NOT flag a variable guarded with `in` on a clause" do
      source = ~S"""
      def attrs(metadata) do
        Enum.reduce(metadata, %{}, fn
          {"output_size", size}, attrs when size in ["full", "wide"] ->
            Map.put(attrs, :output_size, String.to_atom(size))

          _entry, attrs ->
            attrs
        end)
      end
      """

      assert analyze(source) == []
    end

    test "does NOT flag a variable checked by the surrounding if" do
      source = ~S"""
      def safe_to_atom(binary, allowed) do
        if binary in allowed, do: String.to_atom(binary)
      end

      def level(level, levels) do
        if level in levels do
          String.to_atom(level)
        else
          abort!()
        end
      end
      """

      assert analyze(source) == []
    end

    test "flags the else branch of the check, and another variable" do
      source = ~S"""
      def level(level, other, levels) do
        if level in levels do
          String.to_atom(other)
        else
          String.to_atom(level)
        end
      end
      """

      assert [%{meta: %{line: 3}}, %{meta: %{line: 5}}] = analyze(source)
    end

    test "flags a variable guarded by something other than `in`" do
      assert [_] = analyze("def language(name) when is_binary(name), do: String.to_atom(name)")
    end

    test "does NOT flag a variable iterating a literal list" do
      assert analyze("for mode <- ~w(optional pilot), do: String.to_atom(mode)") == []
    end
  end

  describe "check/2 — internal names" do
    test "does NOT flag literal text around a parameter of a private function" do
      source = ~S"""
      defp unset_flag(multi, user, flag) do
        Multi.update(multi, String.to_atom("old_#{flag}"), toggle(user, flag))
      end
      """

      assert analyze(source) == []
    end

    test "flags the same shape in a public function" do
      source = ~S"""
      def unset_flag(multi, user, flag) do
        Multi.update(multi, String.to_atom("old_#{flag}"), toggle(user, flag))
      end
      """

      assert [_] = analyze(source)
    end

    test "flags an interpolated call and a bare parameter in a private function" do
      source = ~S"""
      defp template(issue), do: String.to_atom("show_#{layout(issue)}")
      defp atomize(value), do: String.to_atom(value)
      defp wrap(value), do: String.to_atom("#{value}")
      """

      assert [%{meta: %{line: 1}}, %{meta: %{line: 2}}, %{meta: %{line: 3}}] = analyze(source)
    end
  end

  describe "check/2 — node names and cookies" do
    test "does NOT flag an argument named for a node or a cookie" do
      source = ~S"""
      def cookie!(env) do
        if cookie = System.get_env(env), do: String.to_atom(cookie)
      end

      def child, do: String.to_atom(MyApp.NodePool.get_name())
      def flame, do: String.to_atom(System.fetch_env!("RELEASE_COOKIE"))
      def attached(data), do: String.to_atom(data.node_name)
      """

      assert analyze(source) == []
    end

    test "does NOT flag a result matched into a node or cookie variable" do
      source = ~S"""
      def connect(data) do
        node = String.to_atom(data.name)
        cookie = String.to_atom(data.secret)
        {node, cookie}
      end
      """

      assert analyze(source) == []
    end

    test "flags a field read from a variable called node" do
      assert [_] = analyze("def tag(node), do: String.to_atom(node.tag)")
    end

    test "flags a name with no node or cookie in it" do
      assert [_] = analyze("def type(payload), do: String.to_atom(payload.anode)")
    end
  end

  describe "check/2 — atom names read back" do
    test "does NOT flag a value matched from Atom.to_string/1" do
      source = ~S"""
      def lookup(binding, vars) do
        names = for {var, nil} <- vars, name = Atom.to_string(var), String.starts_with?(name, "py"), do: name

        for name <- names, value = Keyword.get(binding, String.to_atom(name)), do: {name, value}
      end
      """

      assert analyze(source) == []
      assert analyze("def same(atom), do: String.to_atom(Atom.to_string(atom))") == []
    end

    test "flags a list whose elements are not atom names" do
      source = ~S"""
      def lookup(binding, vars) do
        names = for {var, nil} <- vars, name = inspect(var), do: name

        for name <- names, value = Keyword.get(binding, String.to_atom(name)), do: {name, value}
      end
      """

      assert [_] = analyze(source)
    end
  end

  describe "check/2 — environment variables" do
    test "does NOT flag a value read from the environment" do
      source = ~S"""
      def metadata_keys(env) do
        if keys = System.get_env(env) do
          for item <- String.split(keys, ","), key = String.trim(item), do: String.to_atom(key)
        end
      end
      """

      assert analyze(source) == []
      assert analyze(~S|def adapter, do: String.to_atom(System.fetch_env!("ADAPTER"))|) == []
    end

    test "flags the same shape fed from a request" do
      source = ~S"""
      def metadata_keys(params) do
        if keys = Map.get(params, "keys") do
          for item <- String.split(keys, ","), key = String.trim(item), do: String.to_atom(key)
        end
      end
      """

      assert [_] = analyze(source)
    end

    test "flags an environment value mixed with other input" do
      source = ~S"""
      def key(suffix) do
        prefix = System.get_env("PREFIX")
        String.to_atom(prefix <> suffix)
      end
      """

      assert [_] = analyze(source)
    end
  end

  describe "check/2 — cross-file literal-string functions and defp Atom.to_string params" do
    test "does NOT flag interpolation calling a project function that only returns string literals" do
      files = [
        {"lib/controller.ex",
         ~S"""
         defmodule MyAppWeb.IssueController do
           alias MyApp.NewsIssue

           defp template_for_issue(issue) do
             String.to_atom("show_#{NewsIssue.layout(issue)}")
           end
         end
         """},
        {"lib/news_issue.ex",
         ~S"""
         defmodule MyApp.NewsIssue do
           def layout(%{slug: slug}) do
             if slug <= 267, do: "v1", else: "v2"
           end
         end
         """}
      ]

      assert analyze_files(files) == []
    end

    test "flags interpolation calling a project function that may return non-literal strings" do
      files = [
        {"lib/controller.ex",
         ~S"""
         defmodule MyAppWeb.IssueController do
           alias MyApp.NewsIssue

           defp template_for_issue(issue) do
             String.to_atom("show_#{NewsIssue.layout(issue)}")
           end
         end
         """},
        {"lib/news_issue.ex",
         ~S"""
         defmodule MyApp.NewsIssue do
           def layout(%{slug: slug}), do: slug
         end
         """}
      ]

      assert [issue] = analyze_files(files)
      assert issue.meta.path == "lib/controller.ex"
    end

    test "does NOT flag String.to_atom on a defp parameter always passed Atom.to_string/1" do
      source = ~S"""
      defmodule Matcher do
        def exports(list) do
          for {fun, arity} <- list, do: function_or_macro(Atom.to_string(fun), fun, arity)
        end

        defp function_or_macro("MACRO-" <> name, _, arity),
          do: {String.to_atom(name), arity - 1, :macro}

        defp function_or_macro(_, fun, arity), do: {fun, arity, :function}
      end
      """

      assert analyze(source) == []
    end

    test "flags String.to_atom on a defp parameter when not all callers pass Atom.to_string/1" do
      source = ~S"""
      defmodule Matcher do
        def exports(list, raw) do
          [function_or_macro(Atom.to_string(:foo), :foo, 1), function_or_macro(raw, :bar, 1)]
        end

        defp function_or_macro("MACRO-" <> name, _, arity),
          do: {String.to_atom(name), arity - 1, :macro}
      end
      """

      assert [_] = analyze(source)
    end

    test "does not leak defp Atom.to_string/1 parameter exemption across different defps" do
      source = ~S"""
      defmodule Matcher do
        def run(atom, untrusted) do
          {safe_helper(Atom.to_string(atom)), unsafe_helper(untrusted)}
        end

        defp safe_helper(name), do: String.to_atom(name)
        defp unsafe_helper(name), do: String.to_atom(name)
      end
      """

      ast = Sourceror.parse_string!(source)
      assert [%{meta: %{line: 7}}] = StringToAtomUnsafe.check([{"lib/matcher.ex", ast}], [])
    end

    test "flags defp when a piped caller or local capture can pass untrusted input" do
      piped = ~S"""
      defmodule Piped do
        def run(atom, untrusted) do
          {helper(Atom.to_string(atom)), untrusted |> helper()}
        end

        defp helper(name), do: String.to_atom(name)
      end
      """

      captured = ~S"""
      defmodule Captured do
        def run(atom, list) do
          {helper(Atom.to_string(atom)), Enum.map(list, &helper/1)}
        end

        defp helper(name), do: String.to_atom(name)
      end
      """

      assert [_] = StringToAtomUnsafe.check([{"lib/piped.ex", Sourceror.parse_string!(piped)}], [])
      assert [_] = StringToAtomUnsafe.check([{"lib/captured.ex", Sourceror.parse_string!(captured)}], [])
    end

    test "flags call to function whose rescue clause returns a non-literal" do
      source = ~S"""
      defmodule Fallback do
        def name(:a), do: "a"

        def name(raw) do
          "ok"
        rescue
          _ -> raw
        end

        def convert(x), do: String.to_atom(name(x))
      end
      """

      ast = Sourceror.parse_string!(source)
      assert [%{meta: %{line: 10}}] = StringToAtomUnsafe.check([{"lib/fallback.ex", ast}], [])
    end

    test "reports nested defmodule unsafe calls once without leaking outer defp exemptions" do
      source = ~S"""
      defmodule Outer do
        def run(atom), do: helper(Atom.to_string(atom))
        defp helper(name), do: String.to_atom(name)

        defmodule Inner do
          def run(raw), do: helper(raw)
          defp helper(name), do: String.to_atom(name)
        end
      end
      """

      ast = Sourceror.parse_string!(source)
      assert [%{meta: %{line: 7}}] = StringToAtomUnsafe.check([{"lib/outer.ex", ast}], [])
    end

    test "handles default arguments on defp across callable arities (inline and bodyless heads)" do
      inline_unsafe = ~S"""
      defmodule InlineDefault do
        def run(atom, raw), do: {helper(Atom.to_string(atom), "y"), helper(raw)}
        defp helper(name, _opt \\ "x"), do: String.to_atom(name)
      end
      """

      bodyless_unsafe = ~S"""
      defmodule BodylessDefault do
        def run(atom, raw), do: {helper(Atom.to_string(atom), "y"), helper(raw)}
        defp helper(name, opt \\ "x")
        defp helper(name, _opt), do: String.to_atom(name)
      end
      """

      omitted_default_unsafe = ~S"""
      defmodule OmittedDefault do
        def run(atom), do: {helper(Atom.to_string(atom)), helper()}
        defp helper(name \\ get_raw()), do: String.to_atom(name)
      end
      """

      safe_default = ~S"""
      defmodule SafeDefault do
        def run(a, b), do: {helper(Atom.to_string(a)), helper(Atom.to_string(b), :other)}
        defp helper(name, _opt \\ :default), do: String.to_atom(name)
      end
      """

      assert [_] =
               StringToAtomUnsafe.check(
                 [{"lib/inline_default.ex", Sourceror.parse_string!(inline_unsafe)}],
                 []
               )

      assert [_] =
               StringToAtomUnsafe.check(
                 [{"lib/bodyless_default.ex", Sourceror.parse_string!(bodyless_unsafe)}],
                 []
               )

      assert [_] =
               StringToAtomUnsafe.check(
                 [{"lib/omitted_default.ex", Sourceror.parse_string!(omitted_default_unsafe)}],
                 []
               )

      assert [] ==
               StringToAtomUnsafe.check(
                 [{"lib/safe_default.ex", Sourceror.parse_string!(safe_default)}],
                 []
               )
    end

    test "flags multi-clause defp when a parameter name is bound at an unsafe index in another clause" do
      source = ~S"""
      defmodule MultiClause do
        def run(atom, raw), do: helper(Atom.to_string(atom), raw)

        defp helper(name, _), do: String.to_atom(name)
        defp helper(_, name), do: String.to_atom(name)
      end
      """

      ast = Sourceror.parse_string!(source)
      assert [_, _] = StringToAtomUnsafe.check([{"lib/multi_clause.ex", ast}], [])
    end

    test "flags defp called via short-form capture, apply, or inside a macro body" do
      short_capture = ~S"""
      defmodule ShortCapture do
        def run(atom, list), do: {helper(Atom.to_string(atom)), Enum.map(list, &helper(&1))}
        defp helper(name), do: String.to_atom(name)
      end
      """

      piped_capture = ~S"""
      defmodule PipedCapture do
        def run(atom, list), do: {helper(Atom.to_string(atom)), Enum.map(list, &(&1 |> helper()))}
        defp helper(name), do: String.to_atom(name)
      end
      """

      kernel_apply = ~S"""
      defmodule KernelApply do
        def run(atom, raw), do: {helper(Atom.to_string(atom)), Kernel.apply(__MODULE__, :helper, [raw])}
        defp helper(name), do: String.to_atom(name)
      end
      """

      bare_apply = ~S"""
      defmodule BareApply do
        def run(atom, raw), do: {helper(Atom.to_string(atom)), apply(:helper, [raw])}
        defp helper(name), do: String.to_atom(name)
      end
      """

      macro_caller = ~S"""
      defmodule MacroCaller do
        def run(atom), do: helper(Atom.to_string(atom))

        defmacro helper(raw) do
          quote do: helper(unquote(raw))
        end

        defp helper(name), do: String.to_atom(name)
      end
      """

      for {path, src} <- [
            {"lib/short_capture.ex", short_capture},
            {"lib/piped_capture.ex", piped_capture},
            {"lib/kernel_apply.ex", kernel_apply},
            {"lib/bare_apply.ex", bare_apply},
            {"lib/macro_caller.ex", macro_caller}
          ] do
        assert [_] = StringToAtomUnsafe.check([{path, Sourceror.parse_string!(src)}], [])
      end
    end

    test "flags rebound or shadowed defp parameters and preserves pinned or safe rebindings" do
      rebound = ~S"""
      defmodule Rebound do
        def run(atom, raw) do
          {
            reassigned(Atom.to_string(atom), raw),
            destructured(Atom.to_string(atom), raw),
            in_case(Atom.to_string(atom), raw),
            in_with(Atom.to_string(atom), raw),
            interpolated(Atom.to_string(atom), raw)
          }
        end

        defp reassigned(name, raw) do
          name = raw
          String.to_atom(name)
        end

        defp destructured(name, raw) do
          {name, _} = raw
          String.to_atom(name)
        end

        defp in_case(name, raw) do
          case raw do
            name -> String.to_atom(name)
          end
        end

        defp in_with(name, raw) do
          with {:ok, name} <- parse(raw), do: String.to_atom(name)
        end

        defp interpolated(name, raw) do
          name = raw
          String.to_atom("prefix_#{name}")
        end
      end
      """

      safe = ~S"""
      defmodule SafePinAndCond do
        def run(atom, other) do
          {pinned(Atom.to_string(atom), other), rebound_safe(Atom.to_string(atom), other),
           in_cond(Atom.to_string(atom))}
        end

        defp pinned(name, other) do
          ^name = other
          String.to_atom(name)
        end

        defp rebound_safe(name, other) do
          name = Atom.to_string(other)
          String.to_atom(name)
        end

        defp in_cond(name) do
          cond do
            is_binary(name) -> String.to_atom(name)
          end
        end
      end
      """

      rebound_issues = StringToAtomUnsafe.check([{"lib/rebound.ex", Sourceror.parse_string!(rebound)}], [])
      assert Enum.map(rebound_issues, & &1.meta.line) == [14, 19, 24, 29, 34]

      assert [] == StringToAtomUnsafe.check([{"lib/safe_pin.ex", Sourceror.parse_string!(safe)}], [])
    end

    test "does not let test-file stubs exempt production calls to literal-returning functions" do
      controller = ~S"""
      defmodule MyApp.Controller do
        def render(issue), do: String.to_atom(MyApp.NewsIssue.layout(issue))
      end
      """

      stub = ~S"""
      defmodule MyApp.NewsIssue do
        def layout(_issue), do: "v1"
      end
      """

      exunit_stub = ~S"""
      defmodule MyApp.NewsIssue do
        use ExUnit.Case
        def layout(_issue), do: "v1"
      end
      """

      assert [%{meta: %{path: "lib/controller.ex"}}] =
               StringToAtomUnsafe.check(
                 [
                   {"lib/controller.ex", Sourceror.parse_string!(controller)},
                   {"test/support/news_issue_stub.ex", Sourceror.parse_string!(stub)}
                 ],
                 []
               )

      assert [%{meta: %{path: "lib/controller.ex"}}] =
               StringToAtomUnsafe.check(
                 [
                   {"lib/controller.ex", Sourceror.parse_string!(controller)},
                   {"lib/news_issue_stub.ex", Sourceror.parse_string!(exunit_stub)}
                 ],
                 []
               )
    end

    test "enforces def vs defp visibility on remote calls to literal-returning functions" do
      caller = ~S"""
      defmodule Caller do
        def remote_private(x), do: String.to_atom(OtherMod.layout(x))
        def piped_private(x), do: String.to_atom(x |> OtherMod.layout())
        def remote_public(x), do: String.to_atom(OtherMod.public_layout(x))
        def local_private(x), do: String.to_atom(local_layout(x))

        defp local_layout(_), do: "v1"
      end
      """

      other = ~S"""
      defmodule OtherMod do
        def public_layout(_), do: "v1"
        defp layout(_), do: "v1"
      end
      """

      issues =
        StringToAtomUnsafe.check(
          [
            {"lib/caller.ex", Sourceror.parse_string!(caller)},
            {"lib/other_mod.ex", Sourceror.parse_string!(other)}
          ],
          []
        )

      assert Enum.map(issues, & &1.meta.line) == [2, 3]
    end

    test "flags parameters rebound in a cond condition while keeping non-rebinding cond checks safe" do
      source = ~S"""
      defmodule CondRebind do
        @allowed ~w(a b)

        def run(atom, params), do: {helper(Atom.to_string(atom), params), guarded("a", params)}

        defp helper(name, params) do
          cond do
            name = params["type"] -> String.to_atom(name)
            is_binary(name) -> String.to_atom(name)
            true -> nil
          end
        end

        defp guarded(name, params) when name in @allowed do
          cond do
            name = params["type"] -> String.to_atom(name)
            is_binary(name) -> String.to_atom(name)
            true -> nil
          end
        end
      end
      """

      issues = StringToAtomUnsafe.check([{"lib/cond_rebind.ex", Sourceror.parse_string!(source)}], [])
      assert Enum.map(issues, & &1.meta.line) == [8, 16]
    end

    test "counts parenless pipes into private helpers as calls and disqualifying captures" do
      source = ~S"""
      defmodule ParenlessPipe do
        def direct(atom, raw) do
          Atom.to_string(atom) |> helper
          raw |> helper
        end

        def captured(atom, list) do
          Atom.to_string(atom) |> helper_cap()
          Enum.map(list, &(&1 |> helper_cap))
        end

        defp helper(name), do: String.to_atom(name)
        defp helper_cap(name), do: String.to_atom(name)
      end
      """

      issues = StringToAtomUnsafe.check([{"lib/parenless_pipe.ex", Sourceror.parse_string!(source)}], [])
      assert Enum.map(issues, & &1.meta.line) == [12, 13]
    end
  end
end
