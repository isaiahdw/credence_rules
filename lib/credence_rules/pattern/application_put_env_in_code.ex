defmodule CredenceRules.Pattern.ApplicationPutEnvInCode do
  @moduledoc """
  Correctness rule: `Application.put_env/2,3,4` belongs in config files
  (`config/*.exs`, `config/runtime.exs`) and test setup, not in `lib/`
  source code.

  `Application.put_env` mutates global, node-wide application
  configuration. In `lib/` code, every call to it is a hidden
  cross-module side effect: another module reading via `get_env` will
  see different values depending on whether your function has run yet.
  Worse, two callers can race on the same key and silently overwrite
  each other.

  Legitimate uses:

  - `config/config.exs` / `config/runtime.exs` — declarative startup
  - Test setup — `setup do Application.put_env(...) end` (often paired
    with `on_exit` to restore)
  - A mix task that exists *to* mutate config

  In application code, the right pattern is one of:

  - **Function arg** — pass the value through, not via global env
  - **GenServer state** — own the value, not the env table
  - **Config file** — set it at startup, never reach for it again

  ## Bad

      def configure_adapter(mod) do
        Application.put_env(:my_app, :adapter, mod)   # global side effect
        :ok
      end

  ## Good

      # In config/runtime.exs:
      config :my_app, :adapter, MyApp.Adapter.HTTP

      # In application code, just read it:
      def adapter, do: Application.get_env(:my_app, :adapter)

  ## Not flagged

  - **Test files**: a file under a `test` directory (test modules,
    `test/support`, `test/test_helper.exs`) or named `*_test.exs`.
    Tests override config in `setup` and restore it in `on_exit/1`.
  - **Scripts**: any other `.exs` file (`config/*.exs`, release boot
    scripts). A script runs once, before the code that reads the env.
  - Modules declared as `use Mix.Task`, `use ExUnit.Case`, or
    `use ExUnit.CaseTemplate`. Mix tasks exist to perform one-shot
    operations including config mutation (e.g. `mix interop.commission`
    setting up adapter config before running the harness).
  - **The application callback module**: a module declared as
    `use Application`. `start/2` and its helpers normalise config at
    boot, before the supervision tree and its readers start.
  - **A function that starts the application**: a `def` / `defp` clause
    that also calls `Application.ensure_all_started`,
    `Application.ensure_started`, `Application.start` or
    `Mix.Task.run("app.start")`. Release tasks and CLI commands
    configure the application and then start it.
  - **An escript entry point**: the body of `main/1`.
  - **A call with `persistent: true`**: the option keeps the value
    across the application's load, so the call configures an
    application ahead of its start.

  The rule's correctness concern — *hidden* cross-module config
  mutation in long-lived application code — does not apply when the
  operation is an explicit, user-invoked CLI step, a boot step or a
  scoped test override.
  """

  use CredenceRules.Rule

  @confidence :medium

  @do_not "Do not swap to `:application.set_env/3` or call through an alias of `Application`: global config is still mutated at runtime."

  @carve_outs [
    "A `use Application` module — boot-time config normalisation",
    "A function that also starts the application (`Application.ensure_all_started`, `Application.start`, `Mix.Task.run(\"app.start\")`)",
    "An escript `main/1`",
    "A call with `persistent: true` — config set ahead of the application's start"
  ]

  alias CredenceRules.{AstKeyword, SourcerorAst, TestPath}

  @impl true
  def priority, do: 450

  @exempt_uses [[:Mix, :Task], [:ExUnit, :Case], [:ExUnit, :CaseTemplate], [:Application]]
  @env_writers [:put_env, :put_all_env, :delete_env]
  @app_starters [:ensure_all_started, :ensure_started, :start]

  @impl true
  def check(ast, opts) do
    if TestPath.test_file?(opts) or script?(opts),
      do: [],
      else: ast |> SourcerorAst.unwrap_literals() |> find_calls()
  end

  defp script?(opts) do
    case Keyword.get(opts, :source_path) do
      path when is_binary(path) -> String.ends_with?(path, ".exs")
      _ -> false
    end
  end

  # Returning `[]` for a node stops the walk from descending into it.
  defp find_calls(ast) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _meta, [_alias, kw]} = node, acc when is_list(kw) ->
          if exempt_module?(AstKeyword.get(kw, :do)), do: {[], acc}, else: {node, acc}

        {kind, _meta, [head, kw]} = node, acc when kind in [:def, :defp] and is_list(kw) ->
          if main_head?(head) or starts_application?(kw), do: {[], acc}, else: {node, acc}

        # `config |> Application.put_all_env(opts)`: the piped value is
        # the first argument. The walk continues into the arguments only.
        {:|>, _, [piped, {{:., _, [{:__aliases__, _, [:Application]}, fun]}, meta, args}]}, acc
        when fun in @env_writers and is_list(args) ->
          args = [piped | args]
          {{:__block__, [], args}, add_issue(acc, meta, fun, args)}

        {{:., _, [{:__aliases__, _, [:Application]}, fun]}, meta, args} = node, acc
        when fun in @env_writers and is_list(args) ->
          {node, add_issue(acc, meta, fun, args)}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  defp add_issue(issues, meta, fun, args) do
    if persistent?(fun, args), do: issues, else: [build_issue(meta, fun, length(args)) | issues]
  end

  defp exempt_module?(nil), do: false

  defp exempt_module?(body) do
    stmts =
      case body do
        {:__block__, _, list} -> list
        single -> [single]
      end

    Enum.any?(stmts, &exempt_use?/1)
  end

  # Module-level `use` declarations that exempt the module from the rule.
  defp exempt_use?({:use, _, [{:__aliases__, _, segments} | _]}), do: segments in @exempt_uses
  defp exempt_use?(_), do: false

  # `main/1`, the function an escript runs.
  defp main_head?({:when, _, [head, _guard]}), do: main_head?(head)
  defp main_head?({:main, _, [_args]}), do: true
  defp main_head?(_head), do: false

  # True if the function body starts an application.
  defp starts_application?(body) do
    {_ast, found?} =
      Macro.prewalk(body, false, fn
        _node, true ->
          {[], true}

        {{:., _, [{:__aliases__, _, [:Application]}, fun]}, _, args} = node, false
        when fun in @app_starters and is_list(args) ->
          {node, true}

        {{:., _, [{:__aliases__, _, [:Mix, :Task]}, :run]}, _, ["app.start" | _]} = node, false ->
          {node, true}

        node, false ->
          {node, false}
      end)

    found?
  end

  # `persistent: true` in the options argument of the call.
  defp persistent?(:put_env, [_app, _key, _value, opts]), do: persistent_opt?(opts)
  defp persistent?(:put_all_env, [_config, opts]), do: persistent_opt?(opts)
  defp persistent?(:delete_env, [_app, _key, opts]), do: persistent_opt?(opts)
  defp persistent?(_fun, _args), do: false

  defp persistent_opt?(opts), do: is_list(opts) and Enum.any?(opts, &match?({:persistent, true}, &1))

  defp build_issue(meta, fun, arity) do
    %Issue{
      rule: :application_put_env_in_code,
      message:
        "`Application.#{fun}/#{arity}` mutates global app config from " <>
          "library code — a hidden cross-module side effect that races " <>
          "between callers. Move to `config/*.exs` (declarative), test " <>
          "setup blocks, or pass the value through function args / state.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
