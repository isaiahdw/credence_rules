defmodule CredenceRules.CrossFile.DocFalseOnPublicFunctionTest do
  use ExUnit.Case, async: true

  alias CredenceRules.CrossFile.DocFalseOnPublicFunction

  @keys ~S"""
  defmodule MyApp.Keys do
    @doc false
    def sign(payload, key), do: {payload, key}

    @doc false
    def fetch_keys, do: []
  end
  """

  defp file(path, source), do: {path, Sourceror.parse_string!(source)}

  defp check(files, opts \\ []), do: DocFalseOnPublicFunction.check(files, opts)

  defp analyze(source, opts \\ []), do: check([file("lib/subject.ex", source)], opts)

  # Names reported in `lib/my_app/keys.ex` when `other` is scanned with it.
  defp reported_with(other, path \\ "lib/my_app/other.ex") do
    [file("lib/my_app/keys.ex", @keys), file(path, other)]
    |> check()
    |> Enum.map(& &1.meta.name)
  end

  describe "check/2 — flagged" do
    test "flags each hidden function no other file refers to" do
      assert [first, second] = check([file("lib/my_app/keys.ex", @keys)])

      assert first.rule == :doc_false_on_public_function
      assert first.meta == %{path: "lib/my_app/keys.ex", line: 3, name: :sign}
      assert second.meta == %{path: "lib/my_app/keys.ex", line: 6, name: :fetch_keys}
    end

    test "flags three hidden functions" do
      source = ~S"""
      defmodule MyApp.C do
        @doc false
        def a, do: :ok

        @doc false
        def b, do: :ok

        @doc false
        def c, do: :ok
      end
      """

      assert length(analyze(source)) == 3
    end

    test "reports the function name, not :when, for guarded heads" do
      source = ~S"""
      defmodule MyApp.C do
        @doc false
        def index(x) when is_list(x), do: :ok

        @doc false
        def show(x) when is_map(x), do: :ok
      end
      """

      assert [%{meta: %{name: :index}}, %{meta: %{name: :show}}] = analyze(source)
    end

    test "names the function and its arity in the message" do
      assert [issue | _] = check([file("lib/my_app/keys.ex", @keys)])
      assert issue.message =~ "`def sign/2`"
      assert issue.message =~ "no other scanned file"
    end

    test "reads a plain `Code.string_to_quoted/1` tree" do
      assert [_, _] = check([{"lib/my_app/keys.ex", Code.string_to_quoted!(@keys)}])
    end

    test "keeps reporting the functions of a file whose other hidden function is referenced" do
      other = ~S"""
      defmodule MyApp.KeysTest do
        def run, do: MyApp.Keys.sign("payload", :key)
      end
      """

      assert reported_with(other) == [:fetch_keys]
    end
  end

  describe "check/2 — a reference from another file" do
    test "a remote call" do
      other = "defmodule MyApp.Api do\n  def run, do: MyApp.Keys.sign(1, 2)\nend\n"
      assert reported_with(other) == [:fetch_keys]
    end

    test "a remote call through an alias" do
      other = ~S"""
      defmodule MyApp.Api do
        alias MyApp.Keys

        def run, do: Keys.sign(1, 2)
      end
      """

      assert reported_with(other) == [:fetch_keys]
    end

    test "a remote call through `alias … as:` and a grouped alias" do
      renamed = ~S"""
      defmodule MyApp.Api do
        alias MyApp.Keys, as: K

        def run, do: K.sign(1, 2)
      end
      """

      grouped = ~S"""
      defmodule MyApp.Api do
        alias MyApp.{Keys, Repo}

        def run, do: Repo.all(Keys.sign(1, 2))
      end
      """

      assert reported_with(renamed) == [:fetch_keys]
      assert reported_with(grouped) == [:fetch_keys]
    end

    test "a remote call on a trailing part of the module name" do
      other = "defmodule MyApp.Api do\n  use MyApp, :api\n\n  def run, do: Keys.sign(1, 2)\nend\n"
      assert reported_with(other) == [:fetch_keys]
    end

    test "a remote call without parentheses" do
      other = "defmodule MyApp.Api do\n  def run, do: MyApp.Keys.fetch_keys\nend\n"
      assert reported_with(other) == [:sign]
    end

    test "a remote capture" do
      other = "defmodule MyApp.Api do\n  def run(list), do: Enum.map(list, &MyApp.Keys.sign/2)\nend\n"
      assert reported_with(other) == [:fetch_keys]
    end

    test "an MFA tuple" do
      other = "defmodule MyApp.Api do\n  def spec, do: %{start: {MyApp.Keys, :fetch_keys, []}}\nend\n"
      assert reported_with(other) == [:sign]
    end

    test "apply/3" do
      other = "defmodule MyApp.Api do\n  def run(args), do: apply(MyApp.Keys, :sign, args)\nend\n"
      assert reported_with(other) == [:fetch_keys]
    end

    test "the atom in a file that names the module" do
      other = ~S"""
      defmodule MyApp.Api do
        def ready?, do: function_exported?(MyApp.Keys, :sign, 2)
      end
      """

      assert reported_with(other) == [:fetch_keys]
    end

    test "a defdelegate" do
      other = "defmodule MyApp.Api do\n  defdelegate sign(payload, key), to: MyApp.Keys\nend\n"
      assert reported_with(other) == [:fetch_keys]
    end

    test "a defdelegate with `as:`" do
      other = "defmodule MyApp.Api do\n  defdelegate stamp(payload, key), to: MyApp.Keys, as: :sign\nend\n"
      assert reported_with(other) == [:fetch_keys]
    end

    test "a local call under an import of the module" do
      other = ~S"""
      defmodule MyApp.Api do
        import MyApp.Keys

        def run, do: sign(1, 2)
      end
      """

      assert reported_with(other) == [:fetch_keys]
    end

    test "a piped local call and a local capture under an import" do
      other = ~S"""
      defmodule MyApp.Api do
        import MyApp.Keys, only: [sign: 2, fetch_keys: 0]

        def run(payload), do: payload |> sign(:key)
        def loader, do: &fetch_keys/0
      end
      """

      assert reported_with(other) == []
    end

    test "a local call under an import that a used module brings in" do
      case_template = ~S"""
      defmodule MyApp.DataCase do
        use ExUnit.CaseTemplate

        using do
          quote do
            import MyApp.Keys
          end
        end
      end
      """

      test_file = ~S"""
      defmodule MyApp.ApiTest do
        use MyApp.DataCase

        test "signs" do
          assert sign(1, 2)
        end
      end
      """

      files = [
        file("lib/my_app/keys.ex", @keys),
        file("test/support/data_case.ex", case_template),
        file("test/my_app/api_test.exs", test_file)
      ]

      assert [%{meta: %{name: :fetch_keys}}] = check(files)
    end

    test "a test file" do
      other = ~S"""
      defmodule MyApp.KeysTest do
        use ExUnit.Case

        test "signs" do
          assert MyApp.Keys.sign(1, 2)
        end
      end
      """

      assert reported_with(other, "test/my_app/keys_test.exs") == [:fetch_keys]
    end

    test "a function of a nested module" do
      nested = ~S"""
      defmodule MyApp.Outer do
        defmodule Inner do
          @doc false
          def a, do: :ok

          @doc false
          def b, do: :ok
        end
      end
      """

      other = "defmodule MyApp.Api do\n  def run, do: MyApp.Outer.Inner.a()\nend\n"

      assert [%{meta: %{name: :b}}] =
               check([file("lib/my_app/outer.ex", nested), file("lib/my_app/api.ex", other)])
    end
  end

  describe "check/2 — a reference the rule cannot resolve" do
    test "a call on a variable" do
      other = "defmodule MyApp.Api do\n  def run(mod), do: mod.sign(1, 2)\nend\n"
      assert reported_with(other) == [:fetch_keys]
    end

    test "a call on a module attribute" do
      other = ~S"""
      defmodule MyApp.Api do
        @keys Application.compile_env(:my_app, :keys)

        def run, do: @keys.sign(1, 2)
      end
      """

      assert reported_with(other) == [:fetch_keys]
    end

    test "apply/3 and an MFA tuple on a variable" do
      applied = "defmodule MyApp.Api do\n  def run(mod), do: apply(mod, :sign, [1, 2])\nend\n"
      tuple = "defmodule MyApp.Api do\n  def spec(mod), do: {mod, :fetch_keys, []}\nend\n"

      assert reported_with(applied) == [:fetch_keys]
      assert reported_with(tuple) == [:sign]
    end

    test "a local call under an import of a computed module" do
      other = ~S"""
      defmodule MyApp.Api do
        defmacro __using__(opts) do
          quote do
            import unquote(opts[:keys])

            def run, do: sign(1, 2)
          end
        end
      end
      """

      assert reported_with(other) == [:fetch_keys]
    end

    test "a function defined in a defimpl" do
      impl = ~S"""
      defimpl MyApp.Signer, for: MyApp.Key do
        @doc false
        def sign(key, payload), do: {key, payload}

        @doc false
        def verify(key, payload), do: {key, payload}
      end
      """

      other = "defmodule MyApp.Api do\n  def run(key), do: MyApp.Signer.sign(key, 1)\nend\n"

      assert [%{meta: %{name: :verify}}] =
               check([file("lib/my_app/key.ex", impl), file("lib/my_app/api.ex", other)])
    end
  end

  describe "check/2 — not a reference" do
    test "the same function name on another module" do
      other = "defmodule MyApp.Api do\n  def run, do: MyApp.Tokens.sign(1, 2)\nend\n"
      assert reported_with(other) == [:sign, :fetch_keys]
    end

    test "the atom in a file that does not name the module" do
      other = "defmodule MyApp.Api do\n  def kinds, do: [:sign, :fetch_keys]\nend\n"
      assert reported_with(other) == [:sign, :fetch_keys]
    end

    test "a field read on a variable" do
      other = "defmodule MyApp.Api do\n  def run(request), do: request.sign\nend\n"
      assert reported_with(other) == [:sign, :fetch_keys]
    end

    test "a tuple that is not an MFA" do
      other = "defmodule MyApp.Api do\n  def run(ref), do: {ref, :sign, :done}\nend\n"
      assert reported_with(other) == [:sign, :fetch_keys]
    end

    test "a call on another file's own module" do
      other =
        "defmodule MyApp.Api do\n  def run, do: __MODULE__.sign(1, 2)\n  def sign(a, b), do: {a, b}\nend\n"

      assert reported_with(other) == [:sign, :fetch_keys]
    end

    test "a call on an Erlang module" do
      other = "defmodule MyApp.Api do\n  def run(a, b), do: :public_key.sign(a, b)\nend\n"
      assert reported_with(other) == [:sign, :fetch_keys]
    end

    test "a local call in a file that does not import the module" do
      other = ~S"""
      defmodule MyApp.Api do
        import MyApp.Tokens

        def run, do: sign(1, 2)
      end
      """

      assert reported_with(other) == [:sign, :fetch_keys]
    end

    test "a local call of a function the importing file defines" do
      other = ~S"""
      defmodule MyApp.Api do
        import MyApp.Keys, only: [fetch_keys: 0]

        def run, do: sign(fetch_keys(), 2)
        defp sign(a, b), do: {a, b}
      end
      """

      assert reported_with(other) == [:sign]
    end
  end

  describe "check/2 — :min_count" do
    test "does NOT flag a single hidden function" do
      source = ~S"""
      defmodule MyApp.C do
        @doc false
        def internal, do: :ok

        def public, do: :ok
      end
      """

      assert [] = analyze(source)
    end

    test "respects a min_count override" do
      assert [] = check([file("lib/my_app/keys.ex", @keys)], min_count: 3)
      assert [_] = analyze("defmodule MyApp.C do\n  @doc false\n  def a, do: :ok\nend\n", min_count: 1)
    end
  end

  describe "check/2 — functions that have to be public" do
    test "does NOT flag @doc false on @impl true callbacks" do
      source = ~S"""
      defmodule MyApp.Server do
        use GenServer

        @doc false
        @impl true
        def init(state), do: {:ok, state}

        @doc false
        @impl true
        def refresh(state), do: {:ok, state}
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag @doc false on @impl MyBehaviour or @impl :erlang_behaviour callbacks" do
      source = ~S"""
      defmodule MyApp.Callbacks do
        @doc false
        @impl MyApp.Behaviour
        def run(arg), do: arg

        @doc false
        @impl :gen_statem
        def callback_mode, do: :state_functions
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag @doc false regardless of @impl ordering or intervening @spec" do
      source = ~S"""
      defmodule MyApp.Ordered do
        @impl MyApp.Behaviour
        @doc false
        def first(x), do: x

        @impl :erlang_behaviour
        @spec second(term()) :: term()
        @doc false
        def second(x), do: x

        @doc false
        @spec third(term()) :: term()
        @impl MyApp.Behaviour
        def third(x), do: x
      end
      """

      assert [] = analyze(source)
    end

    test "flags @doc false on @impl false functions" do
      source = ~S"""
      defmodule MyApp.NotACallback do
        @doc false
        @impl false
        def helper_a, do: :ok

        @impl false
        @doc false
        def helper_b, do: :ok
      end
      """

      assert [%{meta: %{name: :helper_a}}, %{meta: %{name: :helper_b}}] = analyze(source)
    end

    test "does not leak @impl from an unarmed callback to a following @doc false function" do
      source = ~S"""
      defmodule MyApp.NoLeak do
        @impl MyApp.Behaviour
        def callback(x), do: x

        @doc false
        def helper_a, do: :ok

        @doc false
        def helper_b, do: :ok
      end
      """

      assert [%{meta: %{name: :helper_a}}, %{meta: %{name: :helper_b}}] = analyze(source)
    end

    test "does NOT flag OTP callback names without @impl, guarded or not" do
      source = ~S"""
      defmodule MyApp.Server do
        @doc false
        def init(state), do: {:ok, state}

        @doc false
        def handle_info(msg, s) when is_tuple(msg), do: {:noreply, s}
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag dunder functions" do
      source = ~S"""
      defmodule MyApp.Macros do
        @doc false
        def __using__(_opts), do: nil

        @doc false
        def __before_compile__(_env), do: nil
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag private functions" do
      source = ~S"""
      defmodule MyApp.M do
        @doc false
        defp helper, do: :ok

        @doc false
        defp helper2, do: :ok
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT flag :logger handler callbacks" do
      source = ~S"""
      defmodule MyApp.LogHandler do
        @doc false
        def log(%{meta: meta} = event, %{formatter: formatter}), do: {event, meta, formatter}

        @doc false
        def adding_handler(config), do: {:ok, config}

        @doc false
        def changing_config(_action, _old, new), do: {:ok, new}
      end
      """

      assert analyze(source) == []
    end

    test "flags log with another arity" do
      source = ~S"""
      defmodule MyApp.Audit do
        @doc false
        def log(entry), do: entry

        @doc false
        def flush(entries), do: entries
      end
      """

      assert [%{meta: %{name: :log}}, %{meta: %{name: :flush}}] = analyze(source)
    end

    test "does NOT flag dispatch/3 when the file broadcasts with __MODULE__ as dispatcher" do
      source = ~S"""
      defmodule MyApp.Session do
        @doc false
        def broadcast_event(topic, message) do
          Phoenix.PubSub.broadcast(MyApp.PubSub, topic, message, __MODULE__)
        end

        @doc false
        def dispatch(subscribers, from, message) do
          for {pid, _} <- subscribers, pid != from, do: send(pid, message)
          :ok
        end

        @doc false
        def reset(state), do: state
      end
      """

      assert [%{meta: %{name: :broadcast_event}}, %{meta: %{name: :reset}}] = analyze(source)
    end

    test "flags dispatch/3 when no broadcast names the module as dispatcher" do
      source = ~S"""
      defmodule MyApp.Session do
        @doc false
        def notify(topic, message), do: Phoenix.PubSub.broadcast(MyApp.PubSub, topic, message)

        @doc false
        def dispatch(subscribers, from, message), do: {subscribers, from, message}
      end
      """

      assert [%{meta: %{name: :notify}}, %{meta: %{name: :dispatch}}] = analyze(source)
    end
  end

  describe "check/2 — functions the file itself refers to as public" do
    test "does NOT count a function named in an MFA tuple, a remote capture or apply" do
      source = ~S"""
      defmodule MyApp.Metrics do
        def specs do
          [
            %{start: {__MODULE__, :start_poller, []}},
            %{tag_values: &__MODULE__.type_tags/1},
            %{measure: fn -> apply(__MODULE__, :measure, []) end}
          ]
        end

        @doc false
        def start_poller, do: :ok

        @doc false
        def type_tags(meta), do: meta

        @doc false
        def measure, do: :ok

        @doc false
        def helper, do: :ok
      end
      """

      assert [] = analyze(source)
    end

    test "does NOT count a function another module of the file calls" do
      source = ~S"""
      defmodule MyApp.Git do
        @doc false
        def git_dir(fs), do: fs.id

        @doc false
        def key_path(fs), do: fs.key
      end

      defimpl MyApp.FileSystem, for: MyApp.Git do
        alias MyApp.Git

        def read(fs), do: File.read(Git.git_dir(fs))
      end
      """

      assert [] = analyze(source)
    end

    test "flags the functions that stay unreferenced" do
      source = ~S"""
      defmodule MyApp.Metrics do
        def specs, do: [%{start: {__MODULE__, :start_poller, []}}]

        @doc false
        def start_poller, do: :ok

        @doc false
        def helper, do: :ok

        @doc false
        def other, do: :ok
      end
      """

      assert [%{meta: %{name: :helper}}, %{meta: %{name: :other}}] = analyze(source)
    end
  end

  describe "agent fields" do
    test "declares a hint, carve-outs and a do-not" do
      assert DocFalseOnPublicFunction.hint() =~ "defp"
      assert [_ | _] = DocFalseOnPublicFunction.carve_outs()
      assert DocFalseOnPublicFunction.do_not() =~ "Do not"
    end
  end
end
