defmodule CredenceRules.Pattern.UnsafeAssertiveMatchOnFallibleResult do
  @moduledoc """
  Safety rule: a top-level `{:ok, value} = fallible_call()`
  match crashes with `MatchError` when the call returns
  `{:error, _}`. Sometimes that's intentional ("if this fails
  it's a bug, let it crash"), but more often it's an LLM
  asserting a happy path without considering the error.

  ## Bad

      def import_user(attrs) do
        {:ok, user} = Repo.insert(changeset(attrs))
        {:ok, body} = Jason.decode(file_contents)
        # ...
      end

  Both `Repo.insert/1` and `Jason.decode/1` return `{:ok,
  value}` or `{:error, reason}`. The assertive `=` match
  silently treats the error case as "won't happen" — but
  validation failures, malformed JSON, and disk errors all hit
  these.

  ## Good

      def import_user(attrs) do
        case Repo.insert(changeset(attrs)) do
          {:ok, user} -> handle_user(user)
          {:error, changeset} -> {:error, changeset}
        end
      end

  Or use `with` for chained operations:

      with {:ok, body} <- Jason.decode(file_contents),
           {:ok, user} <- build_user(body) do
        {:ok, user}
      end

  Or, when a crash is the intended outcome, call the bang variant,
  which raises an error that names the cause:

      def load_config!(path) do
        body = File.read!(path)
        # ...
      end

  ## Detection

  Flags `{:ok, _} = <call>` or `{:error, _} = <call>` matches when:

  - The match is a top-level statement in a function body
    (not inside `with`, `case`, or `if`)
  - The right-hand side is a CALL to a known-fallible function
    (`Repo.insert/update/delete`, `Jason.decode`, `File.read/write`,
    `HTTPoison.get`, `Req.get`, etc.)

  The message names the bang variant (`File.read!/1`,
  `Repo.update!/1`) when the call has one.

  Default fallible calls are configurable via the `:fallible_calls`
  opt — a list of `\"Module.function\"` strings.

  ## Not flagged

  - **Test files** — a file under a `test` directory, a `*_test.exs`
    file, or a module that uses `ExUnit.Case`.
    `assert {:ok, user} = create_user(attrs)` is the standard ExUnit
    pattern.
  - **Bang wrappers** — a function whose name ends in `!`:
    `def decode!(json) do {:ok, body} = Jason.decode(json); body end`.
  - **`Repo.transaction/1,2` given a function** —
    `{:ok, result} = Repo.transaction(fn -> ... end)`. The function
    form returns `{:error, _}` only when the function calls
    `Repo.rollback/1`; a failure inside it raises. `Repo.transaction`
    given an `Ecto.Multi` is flagged.

  ## Configuration

      config :credence_rules,
        rule_opts: %{
          unsafe_assertive_match_on_fallible_result: [
            # Add project-specific fallible APIs
            fallible_calls: [
              "MyApp.Client.fetch",
              "MyApp.Storage.persist"
            ]
          ]
        }

  ## Why advisory + medium / medium

  Real safety risk, but intentional-crash sites (startup, config) are
  common enough that strict gating would create noise. Reviewer call.
  """

  use CredenceRules.Rule

  alias CredenceRules.{AstKeyword, TestPath}

  @severity :low
  @confidence :medium

  @hint """
  Replace the assertive `=` match with explicit error handling:

      # Before
      {:ok, user} = Repo.insert(changeset(attrs))

      # After
      case Repo.insert(changeset(attrs)) do
        {:ok, user} -> handle_user(user)
        {:error, changeset} -> {:error, changeset}
      end

  For chained operations:

      with {:ok, body} <- Jason.decode(file_contents),
           {:ok, user} <- build_user(body) do
        {:ok, user}
      end

  If the crash is INTENTIONAL ("if this fails it's a bug"), call
  the bang variant so the error names the cause:

      user = Repo.insert!(changeset(attrs))

  For a call with no bang variant, name the enclosing function with
  a `!` (`decode!/1`) to make the contract explicit to callers.
  """

  @carve_outs [
    "Startup / config code where crashing is the right response — call the bang variant or accept the finding.",
    "A call on a resource the function has just created (a file opened right after its path is generated), where the error branch is unreachable."
  ]

  @do_not "Do not bind the call to a variable before matching, pipe into it, or read the value with `elem/2`: an `{:error, _}` result still crashes unhandled."

  @default_fallible_calls [
    # Ecto
    "Repo.insert",
    "Repo.update",
    "Repo.delete",
    "Repo.insert_or_update",
    "Repo.transaction",
    # JSON
    "Jason.decode",
    "Poison.decode",
    # File
    "File.read",
    "File.write",
    "File.open",
    "File.mkdir",
    "File.mkdir_p",
    "File.rm",
    # HTTP clients
    "Req.get",
    "Req.post",
    "Req.put",
    "Req.delete",
    "Req.request",
    "HTTPoison.get",
    "HTTPoison.post",
    "HTTPoison.put",
    "HTTPoison.delete",
    "Finch.request",
    # System
    "System.cmd",
    # Code
    "Code.eval_string",
    # Map / Keyword fetches (when used as fallible)
    "Map.fetch",
    "Keyword.fetch"
  ]

  # Default fallible calls with no `!` variant.
  @no_bang_variant ["Repo.transaction", "System.cmd", "Code.eval_string"]

  @impl true
  def priority, do: 496

  @impl true
  def check(ast, opts) do
    if TestPath.test_code?(ast, opts) do
      []
    else
      fallible_set = MapSet.new(Keyword.get(opts, :fallible_calls, @default_fallible_calls))
      collect_findings(ast, fallible_set)
    end
  end

  defp collect_findings(ast, fallible_set) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {def_kind, _meta, [head, kw]} = node, acc
        when def_kind in [:def, :defp] and is_list(kw) ->
          name = head_name(head)

          if bang_function?(name) do
            {node, acc}
          else
            body = AstKeyword.get(kw, :do)

            findings =
              body
              |> top_level_statements()
              |> Enum.flat_map(&maybe_flag_statement(&1, fallible_set, name))

            {node, Enum.reverse(findings, acc)}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  defp head_name({:when, _, [inner, _]}), do: head_name(inner)
  defp head_name({name, _, _}) when is_atom(name), do: name
  defp head_name(_), do: nil

  defp bang_function?(name) when is_atom(name) do
    name |> Atom.to_string() |> String.ends_with?("!")
  end

  defp bang_function?(_), do: false

  defp top_level_statements(nil), do: []
  defp top_level_statements({:__block__, _, stmts}) when is_list(stmts), do: stmts
  defp top_level_statements(single), do: [single]

  # Flag `{:ok, _} = <call>` or `{:error, _} = <call>` where call
  # matches the fallible pattern.
  defp maybe_flag_statement({:=, meta, [pattern, rhs]}, fallible_set, fn_name) do
    with {tag, _} when tag in [:ok, :error] <- pattern,
         name when is_binary(name) <- fallible_call(rhs, fallible_set),
         false <- transaction_fun?(name, rhs) do
      [build_issue(meta, tag, name, rhs, fn_name)]
    else
      _ -> []
    end
  end

  defp maybe_flag_statement(_, _, _), do: []

  # The `"Module.function"` name of `rhs` if it is a fallible call.
  defp fallible_call({{:., _, [{:__aliases__, _, segments}, fun]}, _, _args}, fallible_set)
       when is_atom(fun) do
    name = Enum.map_join(segments, ".", &Atom.to_string/1) <> "." <> Atom.to_string(fun)
    if MapSet.member?(fallible_set, name), do: name
  end

  defp fallible_call(_rhs, _fallible_set), do: nil

  # `Repo.transaction(fn -> ... end)` and `Repo.transaction(&fun/0)`.
  defp transaction_fun?("Repo.transaction", {_callee, _, [{form, _, _} | _]}),
    do: form in [:fn, :&]

  defp transaction_fun?(_name, _rhs), do: false

  defp build_issue(meta, tag, name, {_callee, _, args} = rhs, fn_name) do
    other = if tag == :ok, do: :error, else: :ok

    %Issue{
      rule: :unsafe_assertive_match_on_fallible_result,
      message:
        "`{#{inspect(tag)}, _} = #{Macro.to_string(rhs)}` in `#{fn_name}` crashes with a " <>
          "`MatchError` when the call returns `{#{inspect(other)}, _}`. Handle that result " <>
          "with `case` or `with`. " <> intentional_crash(tag, name, length(args), fn_name),
      meta: %{line: Keyword.get(meta, :line), function: fn_name}
    }
  end

  defp intentional_crash(:ok, name, arity, fn_name) do
    if name in @default_fallible_calls and name not in @no_bang_variant,
      do:
        "If a crash is the intended outcome, call `#{name}!/#{arity}`, which raises " <>
          "an error that names the cause.",
      else: intentional_crash(:error, name, arity, fn_name)
  end

  defp intentional_crash(:error, _name, _arity, fn_name),
    do:
      "If a crash is the intended outcome, name the function `#{fn_name}!` so callers " <>
        "see the contract."
end
