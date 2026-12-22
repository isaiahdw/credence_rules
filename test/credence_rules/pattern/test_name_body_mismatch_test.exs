defmodule CredenceRules.Pattern.TestNameBodyMismatchTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.TestNameBodyMismatch
  alias CredenceRules.TestSupport.AnalyserFindings

  doctest TestNameBodyMismatch

  @path "test/my_app/config_test.exs"

  defp analyze(source) do
    source |> Code.string_to_quoted!() |> TestNameBodyMismatch.check(source_path: @path)
  end

  defp named(name, body), do: analyze("test #{inspect(name)} do\n#{body}\nend")

  describe "promise/1" do
    test "reads a raise promise from an opening trigger" do
      for name <- [
            "raises on a missing key",
            "Raises ArgumentError",
            "it raises for nil",
            "always raises",
            "fetch!/1 raises on a missing key",
            "should raise on nil",
            "must raise KeyError",
            "will raise for a bad path"
          ] do
        assert {:raise, _trigger} = TestNameBodyMismatch.promise(name)
      end
    end

    test "reads a message promise" do
      for name <- [
            "broadcasts the update",
            "sends a message to the parent",
            "sends the result to the caller pid",
            "receives a :done message",
            "notifies subscribers",
            "notifies the owner process"
          ] do
        assert {:message, _trigger} = TestNameBodyMismatch.promise(name)
      end
    end

    test "reads a log promise" do
      assert TestNameBodyMismatch.promise("logs a warning for stale entries") == {:log, "logs"}
      assert TestNameBodyMismatch.promise("also logs the reason") == {:log, "logs"}
    end

    test "reads nothing from a negated name" do
      for name <- [
            "raises no error for an empty list",
            "raises nothing",
            "sends no message to the parent",
            "logs nothing",
            "broadcasts or enqueues the update"
          ] do
        assert TestNameBodyMismatch.promise(name) == nil
      end
    end

    test "reads nothing when the trigger is not the opening verb" do
      for name <- [
            "returns an error when the callback raises",
            "flags a function that raises",
            "does not raise",
            ":min_similarity raises the bar",
            "the handler logs",
            "raise without a module",
            "raising in init stops the supervisor"
          ] do
        assert TestNameBodyMismatch.promise(name) == nil
      end
    end

    test "reads nothing from send, receive and notify without a message noun" do
      for name <- [
            "sends back a 404",
            "sends an email",
            "sends the file",
            "receives the params",
            "notifies the user by email"
          ] do
        assert TestNameBodyMismatch.promise(name) == nil
      end
    end

    test "reads nothing from logging in and from raising non-exceptions" do
      for name <- [
            "logs the user in",
            "logs in with a valid password",
            "logs out",
            "logs the user into the admin area",
            "raises a warning",
            "raises the bar",
            "raises an issue for each finding"
          ] do
        assert TestNameBodyMismatch.promise(name) == nil
      end
    end
  end

  describe "check/2 — flagged" do
    test "flags a raise promise with no way to observe a raise" do
      source = ~S"""
      test "raises on a missing key" do
        assert Config.fetch(:missing) == nil
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :test_name_body_mismatch
      assert issue.meta.line == 1
      assert issue.message =~ ~s(The name of test "raises on a missing key" says `raises`)
      assert issue.message =~ "no `assert_raise`"
    end

    test "does not count a raise inside the body as evidence" do
      body = ~S"""
      callback = fn -> raise ArgumentError, "boom" end
      assert Runner.run(callback) == {:error, :crashed}
      """

      assert [_issue] = named("raises when the callback fails", body)
    end

    test "flags a broadcast promise with no receive" do
      assert [issue] = named("broadcasts the update", "assert {:ok, _post} = Posts.update(post, attrs)")
      assert issue.message =~ "says `broadcasts`"
      assert issue.message =~ "no `assert_receive`"
    end

    test "flags a send promise with a message noun and no receive" do
      assert [_issue] = named("sends a message to the parent", "assert Worker.run(self()) == :ok")
    end

    test "flags a log promise with no capture" do
      assert [issue] = named("logs a warning for stale entries", "assert Cache.sweep() == 3")
      assert issue.message =~ "no `capture_log`"
    end

    test "flags a context test whose helpers do not take the context" do
      source = ~S"""
      test "raises on a missing key", %{config: config} do
        assert Config.fetch(config, build_key()) == nil
      end
      """

      assert [%{meta: %{line: 1}}] = analyze(source)
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.ConfigTest do
        use ExUnit.Case, async: true

        test "raises on a missing key" do
          assert Config.fetch(:missing) == nil
        end
      end
      """

      assert [%{line: 4, severity: :low, confidence: :low}] =
               AnalyserFindings.for_rule(source, :test_name_body_mismatch, source_path: @path)
    end
  end

  describe "check/2 — not flagged" do
    test "ignores a raise promise the body can observe" do
      for body <- [
            "assert_raise KeyError, fn -> Config.fetch!(:missing) end",
            "assert catch_error(Config.fetch!(:missing))",
            "assert catch_exit(Config.fetch!(:missing)) == :shutdown",
            "assert catch_throw(Config.fetch!(:missing)) == :missing",
            "try do\n  Config.fetch!(:missing)\n  flunk(\"no raise\")\nrescue\n  e in KeyError -> assert e.key == :missing\nend",
            "Process.flag(:trap_exit, true)\npid = Config.start_link()\nassert_receive {:EXIT, ^pid, _}",
            "assert raises?(fn -> Config.fetch!(:missing) end)"
          ] do
        assert named("raises on a missing key", body) == []
      end
    end

    test "ignores a message promise the body can observe" do
      for body <- [
            "Posts.update(post, attrs)\nassert_receive {:post_updated, _}",
            "Posts.update(post, attrs)\nassert_received {:post_updated, _}",
            "Posts.update(post, attrs)\nrefute_receive {:post_deleted, _}, 50",
            "Posts.update(post, attrs)\nassert_broadcast \"updated\", %{id: 1}",
            "ref = push(socket, \"update\", attrs)\nassert_reply ref, :ok",
            "expect(PubSubMock, :broadcast, fn _, _, _ -> :ok end)\nassert Posts.update(post, attrs)",
            "Posts.update(post, attrs)\nMox.verify!()\nassert Posts.count() == 1",
            "Posts.update(post, attrs)\nreceive do\n  {:post_updated, post} -> assert post.id == 1\nend"
          ] do
        assert named("broadcasts the update", body) == []
      end
    end

    test "ignores a log promise the body can observe" do
      for body <- [
            "assert capture_log(fn -> Cache.sweep() end) =~ \"stale\"",
            "{_result, log} = with_log(fn -> Cache.sweep() end)\nassert log =~ \"stale\"",
            "assert ExUnit.CaptureIO.capture_io(:stderr, fn -> Cache.sweep() end) =~ \"stale\"",
            "Cache.sweep()\nassert_logged(:warning, \"stale\")"
          ] do
        assert named("logs a warning for stale entries", body) == []
      end
    end

    test "ignores a name that makes no promise" do
      for name <- ["sends back a 404", "does not raise", "logs the user in", "returns the user"] do
        assert named(name, "assert Config.fetch(:missing) == nil") == []
      end
    end

    test "ignores a test that calls a custom assertion helper" do
      assert named("raises on a missing key", "assert_config_error(:missing)") == []
      assert named("broadcasts the update", "Posts.update(post)\nrefute_stale(post)") == []
    end

    test "ignores a test that passes a context variable to a local helper" do
      source = ~S"""
      test "raises on a missing key", %{config: config} do
        check_missing(config)
        assert Config.keys(config) == []
      end

      test "broadcasts the update", context do
        assert update_post(context) == :ok
      end
      """

      assert analyze(source) == []
    end

    test "ignores files that are not test code" do
      ast =
        Code.string_to_quoted!("test \"raises on a missing key\" do\n  assert fetch(:missing) == nil\nend")

      assert TestNameBodyMismatch.check(ast, source_path: "lib/my_dsl/examples.ex") == []
    end
  end

  describe "check/2 — evidence behind a function of the same file" do
    test "ignores a capture wrapped by a private helper" do
      source = ~S"""
      test "logs the content type of a request" do
        line = request_line(fn -> get(build_conn(), "/") end)
        assert line.content_type == "text/html"
      end

      defp request_line(fun) do
        assert [line] = only_requests(fun)
        line
      end

      defp only_requests(fun), do: capture_log_lines(fun)
      """

      assert analyze(source) == []
    end

    test "flags a test whose helper holds no evidence" do
      source = ~S"""
      test "logs the content type of a request" do
        line = request_line(fn -> get(build_conn(), "/") end)
        assert line.content_type == "text/html"
      end

      defp request_line(fun), do: fun.()
      """

      assert [%{meta: %{line: 1}}] = analyze(source)
    end

    test "terminates on helpers that call each other" do
      source = ~S"""
      test "logs the retry" do
        assert ping(3) == :ok
      end

      defp ping(n), do: pong(n)
      defp pong(n), do: ping(n - 1)
      """

      assert [_] = analyze(source)
    end
  end
end
