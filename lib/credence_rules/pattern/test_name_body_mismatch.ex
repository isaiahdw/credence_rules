defmodule CredenceRules.Pattern.TestNameBodyMismatch do
  @moduledoc """
  Test-quality rule: the test name promises a behaviour the body has no
  way to observe.

  A test named "raises on a missing key" that contains no `assert_raise`
  checks something else, or nothing. The name reads as coverage for the
  failure path; the body does not provide it.

  ## Bad

      test "raises on a missing key" do
        assert Config.fetch(:missing) == nil
      end

      test "broadcasts the update" do
        assert {:ok, _post} = Posts.update(post, attrs)
      end

      test "logs a warning for stale entries" do
        assert Cache.sweep() == 3
      end

  ## Good

      test "raises on a missing key" do
        assert_raise KeyError, fn -> Config.fetch!(:missing) end
      end

      test "broadcasts the update" do
        Posts.subscribe()
        assert {:ok, post} = Posts.update(post, attrs)
        assert_receive {:post_updated, ^post}
      end

      test "logs a warning for stale entries" do
        assert capture_log(fn -> Cache.sweep() end) =~ "stale"
      end

  ## Detection

  The name is lowercased and split into words. A promise is read when
  the name opens with a trigger: the trigger is the first word, after
  an optional function reference (`fetch!/1`) and an optional `it`,
  `always`, `also` or `then`. A name containing a negation (`not`,
  `no`, `never`, `without`, …) or `or` makes no promise.

  | Promise | Trigger | Evidence in the body |
  |---------|---------|----------------------|
  | raise | `raises`, `should raise`, `must raise`, `will raise` | a call whose name contains `raise` (other than `raise`/`reraise`) or starts with `catch_`, `assert_receive`/`assert_received`, `Process.flag/2`, a `try` with `rescue` or `catch` |
  | message | `broadcasts`; `sends`, `receives` or `notifies` with a message noun in the name (`message`, `pid`, `process`, `parent`, `caller`, `subscriber`, …) | a call whose name contains `receive`, `broadcast`, `push`, `reply`, `expect`, `verify`, `message`, `subscribe`, `mailbox`, `flush`, `stub` or `called` |
  | log | `logs` | a call whose name contains `log` or `capture_io` |

  A test is flagged when its name makes a promise and the body holds no
  evidence for it. The body includes the functions of the same file
  that the test calls, directly or through one another.

  ## Not flagged

  - Negated names: "does not raise", "sends no message", "logs nothing".
  - Names where the trigger is not the opening verb: "returns an error
    when the callback raises", "flags a function that raises".
  - `sends`, `receives` and `notifies` without a message noun: "sends
    back a 404", "sends an email", "receives the params".
  - `logs` followed by `in`, `out` or `into`: "logs the user in".
  - `raises` followed by `a warning`, `an issue`, `a flag`, `the bar`
    and similar non-exception objects.
  - Tests that call a custom assertion helper (any local `assert_*` or
    `refute_*` outside ExUnit's own), and tests that pass a context
    variable to a local helper: the helper may hold the check.
  - Tests that reach the evidence through a function defined in the
    same file: `request_line(fn -> get(conn, "/") end)` where
    `defp request_line/1` wraps `capture_log/1`.
  """

  use CredenceRules.Rule

  alias CredenceRules.{FunctionDef, TestModule}

  @severity :low
  @confidence :low

  @hint """
  Make the body observe what the name promises (`assert_raise`,
  `assert_receive`/`assert_broadcast`, `capture_log`), or rename the
  test after what the body checks.
  """

  @carve_outs [
    "The behaviour is observed through state the name does not mention (a mock's call log, a database row)",
    "The check lives in a helper imported from another file whose name does not start with `assert_`"
  ]

  @do_not "Do not add an unchecked `capture_log/1`, `Process.flag/2` or `try`/`rescue` to supply the evidence call: the body still does not assert what the name promises."

  @exunit_assertions ~w(assert refute flunk assert_raise assert_receive assert_received
                        refute_receive refute_received assert_in_delta refute_in_delta
                        catch_error catch_exit catch_throw)a

  @blockers ~w(not no never without nothing neither nor none doesn't doesnt don't dont cannot
               can't cant won't wont or instead rather)

  # Each promise: the triggers the name opens with, a pattern the name
  # must match, and a pattern it must not match, as regex sources.
  @promises [
    {:raise, "raises|(?:should|must|will) raise", "",
     "\\b(warnings?|issues?|flags?|events?|alerts?|questions?|concerns?|bar)\\b"},
    {:message, "broadcasts", "", "(?!)"},
    {:message, "sends|receives|notifies",
     "\\b(messages?|msgs?|pids?|process(es)?|parent|callers?|self|subscribers?|mailbox|owner|listeners?)\\b",
     "(?!)"},
    {:log, "logs", "", "\\blogs\\b.*\\b(in|out|into)\\b"}
  ]

  @evidence %{
    raise: ~w(raise catch_ assert_receive flag),
    message: ~w(receive broadcast push reply expect verify message subscribe mailbox flush stub called),
    log: ~w(log capture_io)
  }

  @impl true
  def priority, do: 351

  @impl true
  def check(ast, opts) do
    case TestModule.tests(ast, opts) do
      [] -> []
      tests -> mismatches(tests, helper_calls(ast))
    end
  end

  defp mismatches(tests, helpers) do
    for test <- tests,
        {kind, trigger} <- List.wrap(promise(test.name)),
        calls = TestModule.calls(test.body),
        not delegated?(calls, test.context),
        not evidence?(kind, through_helpers(calls, helpers)) do
      build_issue(test, kind, trigger)
    end
  end

  # The calls made by each function defined in the file, by name.
  defp helper_calls(ast) do
    ast
    |> FunctionDef.clauses()
    |> Enum.group_by(& &1.name, &TestModule.calls(Keyword.values(&1.blocks)))
    |> Map.new(fn {name, calls} -> {name, Enum.concat(calls)} end)
  end

  # `calls` plus the calls of every file-local function reachable from
  # them.
  defp through_helpers(calls, helpers), do: through_helpers(calls, helpers, calls, %{})

  defp through_helpers([], _helpers, acc, _seen), do: acc

  defp through_helpers([%{kind: :local, name: name} | rest], helpers, acc, seen)
       when is_map_key(helpers, name) and not is_map_key(seen, name) do
    found = Map.fetch!(helpers, name)
    through_helpers(found ++ rest, helpers, acc ++ found, Map.put(seen, name, true))
  end

  defp through_helpers([_call | rest], helpers, acc, seen),
    do: through_helpers(rest, helpers, acc, seen)

  @doc """
  Returns the promise a test name makes, `{kind, trigger}`, or `nil`.

      iex> CredenceRules.Pattern.TestNameBodyMismatch.promise("raises on a missing key")
      {:raise, "raises"}

      iex> CredenceRules.Pattern.TestNameBodyMismatch.promise("sends back a 404")
      nil
  """
  @spec promise(String.t()) :: {:raise | :message | :log, String.t()} | nil
  def promise(name) do
    name = name |> String.downcase() |> String.replace(~r/\A\S+\/\d+\s+/, "")
    words = String.split(name, ~r/[^[:alnum:]_'?!]+/u, trim: true)

    if Enum.any?(words, &(&1 in @blockers)),
      do: nil,
      else: Enum.find_value(@promises, &read(&1, Enum.join(words, " ")))
  end

  defp read({kind, triggers, requires, excludes}, name) do
    opening = Regex.compile!("\\A(?:(?:it|always|also|then) )?(#{triggers})\\b")

    with [trigger] <- Regex.run(opening, name, capture: :all_but_first),
         true <- name =~ Regex.compile!(requires),
         false <- name =~ Regex.compile!(excludes) do
      {kind, trigger}
    else
      _ -> nil
    end
  end

  defp delegated?(calls, context) do
    context_variables = TestModule.variables(context)

    Enum.any?(calls, fn
      %{kind: :assertion, name: name} ->
        name not in @exunit_assertions

      %{kind: :local, args: args} ->
        Enum.any?(TestModule.variables(args), &(&1 in context_variables))

      _call ->
        false
    end)
  end

  defp evidence?(:raise, calls),
    do: named?(calls -- named(calls, [:raise, :reraise]), :raise) or rescues?(calls)

  defp evidence?(kind, calls), do: named?(calls, kind)

  defp named(calls, names), do: Enum.filter(calls, &(&1.name in names))

  defp named?(calls, kind) do
    stems = Map.fetch!(@evidence, kind)

    Enum.any?(calls, &String.contains?(Atom.to_string(&1.name), stems))
  end

  defp rescues?(calls) do
    Enum.any?(calls, fn
      %{name: :try, args: [blocks]} when is_list(blocks) ->
        Keyword.has_key?(blocks, :rescue) or Keyword.has_key?(blocks, :catch)

      _call ->
        false
    end)
  end

  defp build_issue(test, kind, trigger) do
    %Issue{
      rule: :test_name_body_mismatch,
      message:
        "The name of test #{inspect(test.name)} says `#{trigger}`, but the body has " <>
          "#{missing(kind)}. " <>
          "Add the check the name promises, or rename the test after what it asserts.",
      meta: %{line: test.line}
    }
  end

  defp missing(:raise), do: "no `assert_raise`, `catch_error`/`catch_exit`/`catch_throw` or `rescue`"

  defp missing(:message),
    do: "no `assert_receive`, `assert_broadcast`, `assert_push`, `receive` or mock expectation"

  defp missing(:log), do: "no `capture_log`, `with_log` or `capture_io`"
end
