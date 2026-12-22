defmodule CredenceRules.Pattern.FalseSuccessErrorTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.FalseSuccessError
  alias Mix.Tasks.Credence.Check.Analyser

  defp analyze(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    FalseSuccessError.check(ast, [])
  end

  describe "check/2 — flagged" do
    test "flags a check function that turns every error into an empty result" do
      source = ~S"""
      def check_lint(source) do
        case Lint.run(source) do
          {:ok, diagnostics} -> diagnostics
          {:error, _errors} -> []
        end
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :false_success_error
      assert issue.meta.line == 4
      assert issue.message =~ "check_lint"
      assert issue.message =~ "{:error, _errors}"
    end

    test "flags `{:error, reason} -> :ok` in a validate function" do
      source = ~S"""
      defp validate_url(url) do
        case URI.new(url) do
          {:ok, _uri} -> :ok
          {:error, reason} -> :ok
        end
      end
      """

      assert [%{meta: %{line: 4}}] = analyze(source)
    end

    test "flags a predicate that answers true on error" do
      source = ~S"""
      def valid?(input) do
        case parse(input) do
          {:ok, _} -> true
          {:error, _} -> true
        end
      end
      """

      assert [%{meta: %{line: 4}}] = analyze(source)
    end

    test "flags an :ok tuple of literals" do
      source = ~S"""
      def verify_signature(payload, sig) do
        case Crypto.verify(payload, sig) do
          {:ok, claims} -> {:ok, claims}
          {:error, _reason, _detail} -> {:ok, %{}}
        end
      end
      """

      assert [%{meta: %{line: 4}}] = analyze(source)
    end

    test "flags a `with` else clause" do
      source = ~S"""
      def validate_config(path) do
        with {:ok, raw} <- File.read(path),
             {:ok, config} <- decode(raw) do
          validate_keys(config)
        else
          {:error, _} -> :ok
        end
      end
      """

      assert [%{meta: %{line: 6}}] = analyze(source)
    end

    test "flags a case nested in the branch the function returns" do
      source = ~S"""
      def validate_upload(path, strict?) do
        if strict? do
          case File.stat(path) do
            {:ok, _stat} = ok -> ok
            {:error, _reason} -> :ok
          end
        else
          :ok
        end
      end
      """

      assert [%{meta: %{line: 5}}] = analyze(source)
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyApp.Linter do
        @moduledoc "Runs the linter."

        def check_lint(source) do
          case Lint.run(source) do
            {:ok, diagnostics} -> diagnostics
            {:error, _errors} -> []
          end
        end
      end
      """

      assert [%{line: 7, severity: :medium, confidence: :medium}] =
               source
               |> Analyser.analyse_source()
               |> Enum.filter(&(&1.rule == :false_success_error))
    end
  end

  describe "check/2 — not flagged" do
    test "ignores error propagation" do
      source = ~S"""
      def check_lint(source) do
        case Lint.run(source) do
          {:ok, diagnostics} -> diagnostics
          {:error, errors} -> {:error, errors}
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores functions without a validation word in the name" do
      source = ~S"""
      def cleanup(path) do
        case File.rm(path) do
          {:ok, _} -> :ok
          {:error, _} -> :ok
        end
      end

      def checkout(cart) do
        case reserve(cart) do
          {:ok, _} -> :ok
          {:error, _} -> :ok
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores a specific error reason" do
      source = ~S"""
      def validate_file(path) do
        case File.stat(path) do
          {:ok, stat} -> validate_stat(stat)
          {:error, :enoent} -> :ok
          {:error, reason} -> {:error, reason}
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores a guarded error clause" do
      source = ~S"""
      def validate_file(path) do
        case File.stat(path) do
          {:ok, stat} -> validate_stat(stat)
          {:error, reason} when reason in [:enoent, :enotdir] -> :ok
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores bare :error" do
      source = ~S"""
      def validate_optional(opts) do
        case Keyword.fetch(opts, :name) do
          {:ok, name} -> validate_name(name)
          :error -> :ok
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores an inverted check" do
      source = ~S"""
      def validate_unique(name) do
        case Registry.fetch(name) do
          {:ok, _existing} -> {:error, :taken}
          {:error, _} -> :ok
        end
      end

      def valid_new_name?(name) do
        case Registry.fetch(name) do
          {:ok, _existing} -> false
          {:error, _} -> true
        end
      end

      def check_absent!(name) do
        case Registry.fetch(name) do
          {:ok, _existing} -> raise ArgumentError, "taken"
          {:error, _} -> :ok
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores an inverted check that returns another tag" do
      source = ~S"""
      def check_unique(name) do
        case Repo.fetch_by(User, name: name) do
          {:ok, user} -> {:taken, user}
          {:error, _} -> :ok
        end
      end
      """

      assert [] = analyze(source)
    end

    test "ignores a case whose value the function discards" do
      source = ~S"""
      def check_and_cleanup(tmp) do
        result = run_checks(tmp)

        case File.rm(tmp) do
          :ok -> :ok
          {:error, _} -> :ok
        end

        result
      end
      """

      assert [] = analyze(source)
    end

    test "ignores an inverted `with`" do
      source = ~S"""
      def validate_unique(name) do
        with {:ok, _existing} <- Registry.fetch(name) do
          {:error, :taken}
        else
          {:error, _} -> :ok
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores an error branch that does more than return a literal" do
      source = ~S"""
      def check_remote(url) do
        case Client.get(url) do
          {:ok, response} -> inspect_response(response)
          {:error, reason} ->
            Logger.warning("remote check skipped: #{inspect(reason)}")
            :ok
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores a case with no :ok clause" do
      source = ~S"""
      def check_state(state) do
        case transition(state) do
          {:error, _} -> :ok
          other -> other
        end
      end
      """

      assert analyze(source) == []
    end

    test "ignores non-success fallbacks" do
      source = ~S"""
      def validate_input(input) do
        case parse(input) do
          {:ok, value} -> {:ok, value}
          {:error, _} -> nil
        end
      end
      """

      assert analyze(source) == []
    end
  end
end
