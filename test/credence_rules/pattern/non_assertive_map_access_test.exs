defmodule CredenceRules.Pattern.NonAssertiveMapAccessTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.NonAssertiveMapAccess

  defp analyze(source, opts \\ []) do
    {:ok, ast} = Code.string_to_quoted(source)
    NonAssertiveMapAccess.check(ast, opts)
  end

  describe "check/2 — flagged" do
    test "flags m[:email]" do
      assert [issue] = analyze(~S"m[:email]")
      assert issue.rule == :non_assertive_map_access
      assert issue.message =~ "m.email"
    end

    test "prints the receiver as written" do
      assert [issue] = analyze("state.user[:email]")
      assert issue.message =~ "`state.user[:email]`"
      assert issue.message =~ "`state.user.email`"
      assert issue.message =~ "Map.get(state.user, :email)"
    end

    test "flags inside a function body" do
      source = ~S"""
      def email(user) do
        user[:email]
      end
      """

      assert [_] = analyze(source)
    end

    test "flags nested map[:k][:k2]" do
      # Two bracket accesses → two findings.
      issues = analyze(~S"m[:outer][:inner]")
      assert [_, _] = issues
    end
  end

  describe "check/2 — not flagged" do
    test "does NOT flag m.atom_key (dot access)" do
      assert analyze(~S"m.email") == []
    end

    test "does NOT flag conventionally keyword-list-named receivers" do
      assert [] = analyze("opts[:timeout]")
      assert [] = analyze("meta[:line]")
      assert [] = analyze("node_meta[:column]")
      assert [] = analyze("node.meta[:line]")
      assert [] = analyze("state.opts[:timeout]")
    end

    test "flags a field read whose name does not mark a keyword list" do
      assert [_] = analyze("state.user[:email]")
    end

    test "does NOT flag m[var] (variable key)" do
      assert analyze(~S"m[key]") == []
    end

    test "does NOT flag m[\"string\"]" do
      assert analyze(~S|m["email"]|) == []
    end

    test "does NOT flag explicit Access.get(m, :k)" do
      assert analyze(~S"Access.get(m, :email)") == []
    end

    test "does NOT flag Map.get/get_lazy" do
      assert analyze(~S"Map.get(m, :email)") == []
    end

    test "does NOT flag a call result" do
      assert [] = analyze("ExUnit.configuration()[:seed]")
      assert [] = analyze("Worker.__opts__()[:queue]")
      assert [] = analyze("fetch_settings()[:port]")
      assert [_] = analyze("settings.server[:port]")
    end

    test "does NOT flag a second bracket under an exempt receiver" do
      assert [] = analyze("config[:hexpm][:secret]")
      assert [] = analyze("params[:package][:organization_id]")
      assert [_, _] = analyze("user[:profile][:name]")
    end

    test "does NOT flag the value under test in an assertion" do
      assert [] = analyze("assert errors_on(changeset)[:name] == \"is invalid\"")
      assert [] = analyze("assert pending[:provider_email] == email")
      assert [] = analyze("refute pending[:provider_email]")
      assert [] = analyze("assert \"taken\" in errors[:name]")
      assert [_] = analyze("email = pending[:provider_email]")
    end

    test "flags the expected side of an asserted equality" do
      assert [issue] = analyze("assert Person.get_by_ueberauth(auth) == context[:person]")
      assert issue.message =~ "`context[:person]`"
    end

    test "does NOT flag a capture that is only the read" do
      assert [] = analyze("Enum.filter(shortcuts, & &1[:basic])")
      assert [issue] = analyze("Enum.find(infos, &(&1[:ref] == ref))")
      assert issue.message =~ "`&1[:ref]`"
    end

    test "does NOT flag ExUnit tags" do
      assert [] = analyze("tags[:async]")
      assert [_] = analyze("context[:person]")
    end

    test "does NOT flag a read tested by if, unless, cond or case" do
      assert [] = analyze("if ctx[:with_ebin_path], do: setup_ebin()")
      assert [] = analyze("if topics = context[:topics], do: subscribe(topics)")
      assert [] = analyze("unless user[:admin] && user[:active], do: halt()")

      assert [] =
               analyze(
                 "case {context[:teams_for], context[:persisted]} do\n  {nil, _} -> :ok\n  _ -> :error\nend"
               )

      assert [] = analyze("cond do\n  user = session[:user] -> user\n  true -> nil\nend")
      assert [_] = analyze("if ready?, do: context[:person]")
      assert [_] = analyze("if user[:role] == :admin, do: :ok")
    end

    test "flags a module attribute receiver" do
      assert [issue] = analyze("@valid_attrs[:email]")
      assert issue.message =~ "`@valid_attrs[:email]`"
    end

    test "does NOT flag assigns" do
      assert [] = analyze("conn.assigns[:current_user]")
      assert [] = analyze("socket.assigns[:page]")
      assert [] = analyze("assigns[:script_src_nonce]")
      assert [_] = analyze("conn.cookies[:current_user]")
    end

    test "does NOT flag private" do
      assert [] = analyze("conn.private[:plug_session]")
      assert [] = analyze("email.private[:type]")
      assert [_] = analyze("email.headers[:type]")
    end

    test "does NOT flag the left side of || and &&" do
      assert [] = analyze("user[:name] || \"anonymous\"")
      assert [] = analyze("a[:x] || b[:y] || default")
      assert [] = analyze("user[:profile] && user.profile.name")
      assert [_] = analyze("default || user[:name]")
    end

    test "does NOT flag the path argument of the *_in macros" do
      assert [] = analyze("put_in(map[:pdict], value)")
      assert [] = analyze("put_in(info.editor[:intellisense_node], nil)")
      assert [] = analyze("update_in(state[:count], &(&1 + 1))")
      assert [] = analyze("pop_in(session[:key])")
      assert [] = analyze("get_in(session[:hub].id)")
      assert [_] = analyze("put_in(map.pdict, other[:pdict])")
    end
  end

  describe "check/2 — receivers the function shows to be a keyword list" do
    test "does NOT flag a variable matched from an Erlang call" do
      source = ~S"""
      def describe(fun) do
        info = :erlang.fun_info(fun)
        {info[:module], info[:name]}
      end
      """

      assert [] = analyze(source)
    end

    test "flags a variable matched from an Elixir call" do
      source = ~S"""
      def describe(id) do
        info = Accounts.fetch_info(id)
        {info[:module], info[:name]}
      end
      """

      assert [_, _] = analyze(source)
    end

    test "does NOT flag a variable matched from Application or Keyword" do
      assert [] = analyze("def port do\n  env = Application.get_env(:my_app, :http)\n  env[:port]\nend")
      assert [] = analyze("def port(a, b) do\n  merged = Keyword.merge(a, b)\n  merged[:port]\nend")
      assert [] = analyze("def port(a, b) do\n  merged = a |> Keyword.merge(b)\n  merged[:port]\nend")
      assert [_] = analyze("def port(a) do\n  found = Keyword.get(a, :http)\n  found[:port]\nend")
    end

    test "does NOT flag the bindings of Code.eval_file" do
      source = ~S"""
      def elixir_version do
        {_, versions} = Code.eval_file("versions")
        versions[:elixir]
      end
      """

      assert [] = analyze(source)
      assert [_] = analyze(String.replace(source, "Code.eval_file", "Versions.load"))
    end

    test "does NOT flag a variable the function passes to Keyword" do
      source = ~S"""
      test "only the endpoint differs" do
        web = read(:web)
        assert Keyword.keys(web) == [:my_app]
        names = Keyword.keys(web[:my_app])
        assert names == [Endpoint]
      end
      """

      assert [] = analyze(source)
      assert [_] = analyze(String.replace(source, "Keyword.keys(web) ==", "Map.keys(other) =="))
    end

    test "what one function shows does not carry to another" do
      source = ~S"""
      defmodule M do
        def a(fun) do
          info = :erlang.fun_info(fun)
          info[:arity]
        end

        def b(info), do: info[:arity]
      end
      """

      assert [issue] = analyze(source)
      assert issue.meta.line == 7
    end
  end

  describe "check/2 — receivers the function also reads assertively" do
    test "does NOT flag a variable also read with a dot" do
      source = ~S"""
      def update(info, state) do
        chunks = info[:chunks]
        if info.reevaluate, do: queue(state, chunks), else: state
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag a variable matched against a map pattern with keys" do
      source = ~S"""
      def start(info) do
        %{source: source, editor: editor} = info
        {source, editor, info[:chunks]}
      end
      """

      assert [] = analyze(source)
      assert [] = analyze("def put(%{url: url} = doc), do: {url, doc[:etag]}")
    end

    test "flags a variable read only by bracket" do
      assert [_, _] = analyze("def start(info), do: {info[:source], info[:chunks]}")
      assert [_] = analyze("def start(%{} = info), do: info[:chunks]")
      assert [_] = analyze("def start(info, other), do: {other.source, info[:chunks]}")
    end
  end

  describe "check/2 — reads whose nil raises" do
    test "does NOT flag a read that is dereferenced or called" do
      assert [] = analyze("form[:repositories].value")
      assert [] = analyze("queries[:recent].(limit, offset)")
      assert [_] = analyze("wrap(queries[:recent])")
    end

    test "does NOT flag an arithmetic or concatenation operand" do
      assert [] = analyze("data[:expires_at] - now")
      assert [] = analyze("div(data[:expires_at], 1_000)")
      assert [] = analyze("\"Hello \" <> user[:name]")
      assert [_] = analyze("max(data[:expires_at], 1_000)")
      assert [_] = analyze(~S("Hello #{user[:name]}"))
    end

    test "does NOT flag the first argument of a String, Integer or Float function" do
      assert [] = analyze("Integer.to_string(data[:limit])")
      assert [] = analyze("data[:limit] |> Integer.to_string()")
      assert [] = analyze("String.split(row[:tags], \",\")")
      assert [_] = analyze("String.replace(text, \"x\", row[:tag])")
      assert [_] = analyze("Kernel.to_string(data[:limit])")
    end
  end

  describe "check/2 — mix.exs" do
    test "does NOT flag mix.exs" do
      assert [] = analyze("def version(app), do: app[:vsn]", source_path: "mix.exs")
      assert [] = analyze("def version(app), do: app[:vsn]", source_path: "apps/web/mix.exs")
      assert [_] = analyze("def version(app), do: app[:vsn]", source_path: "lib/release.ex")
    end
  end
end
