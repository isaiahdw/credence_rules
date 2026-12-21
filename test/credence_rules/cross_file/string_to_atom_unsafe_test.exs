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
  end
end
