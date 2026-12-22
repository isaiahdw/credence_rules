defmodule CredenceRules.Pattern.ManagerServiceModuleName do
  @moduledoc """
  Convention rule: discourages OOP-style "service / manager / helper /
  utility / common / shared" module-name suffixes.

  Idiomatic Elixir modules are **nouns describing what they produce or
  represent** (`User`, `Cache`, `Repo`, `Auction.Bid`), or **verbs
  describing what they do** (`Encode`, `Render`, `Resize`). Suffixes
  like `Manager`, `Service`, `Helper(s)`, `Util(s)`, `Handler`,
  `Common`, `Shared`, and generic `Controller` (outside Phoenix's
  `MyAppWeb.FooController` convention) usually mean "I had behavior
  to put somewhere, so I invented a class to hold it" — the OOP
  service-layer mental model leaking into Elixir.

  `Common` and `Shared` are particularly suspect: they're the
  default landing spot for "code two things use" that should
  usually have its own concept name (`Encoder`, `Tokenizer`,
  `Policy`) — naming the abstraction by what it is, not by who
  uses it.

  **Behaviour modules are exempt.** A module that declares
  `@callback` / `@macrocallback` is a behaviour — a named seam other
  modules implement (`MyApp.Interaction.CommandHandler`,
  `MyApp.EventHandler`). The `Handler` suffix there names a real
  contract, not a service object, so the rule skips it.

  **Phoenix helper modules are exempt.** A `*Helpers` module under a
  `*Web` namespace (`MyAppWeb.ViewHelpers`,
  `MyAppWeb.Helpers.AdminHelpers`) follows Phoenix's own naming for
  functions imported into views and templates, and `ErrorHelpers` is
  the name the Phoenix generator gives its module.

  **Test code is exempt.** `test/support/*_helpers.ex` modules hold
  functions imported into test cases; the suffix says exactly that.

  **`:logger` handlers are exempt.** A `*Handler` module that defines
  `log/2` implements the `:logger` handler callback; `Handler` is the
  OTP term for it.

  **Process managers are exempt.** A `*Manager` module that owns the
  lifetime of other processes is a process, and `Manager` names its
  role: a `use Supervisor` / `use DynamicSupervisor` module, or a
  `use GenServer` / `use GenStage` module with a `handle_info` clause
  for `{:DOWN, ...}` or `{:EXIT, ...}`. A GenServer that only holds
  state is still reported.

  This rule fires on *new* code, not existing modules. Configure
  `allowed_modules:` with the current names you want grandfathered:

      CredenceRules.Pattern.ManagerServiceModuleName.check(ast,
        allowed_modules: [
          MyApp.Legacy.Manager,
          MyApp.Discovery.Manager,
          # ...
        ])

  Or relax the suffix list:

      CredenceRules.Pattern.ManagerServiceModuleName.check(ast,
        forbidden_suffixes: ["Helpers", "Utils"])

  ## Bad

      defmodule MyApp.UserManager do
        def create_user(attrs), do: ...
      end

  ## Good

      defmodule MyApp.Accounts do            # context module
        def create_user(attrs), do: ...
      end

      defmodule MyApp.User do                # struct module
        defstruct [:id, :email]
      end
  """

  use CredenceRules.Rule

  @do_not "Do not swap the suffix for a synonym (`Coordinator`, `Processor`, `Support`) or add a token `@callback`: the module is still named for a role instead of what it owns."

  @carve_outs [
    "A `*Manager` process that monitors or supervises other processes (`use Supervisor`, or a GenServer handling `:DOWN` / `:EXIT`)"
  ]

  alias CredenceRules.{AstKeyword, OtpModule, SourcerorAst, TestPath}

  @default_forbidden_suffixes ~w(Manager Service Helper Helpers Util Utils Handler Common Shared)

  @impl true
  def priority, do: 280

  @impl true
  def check(ast, opts) do
    if TestPath.test_file?(opts), do: [], else: check_modules(ast, opts)
  end

  defp check_modules(ast, opts) do
    forbidden =
      opts
      |> Keyword.get(:forbidden_suffixes, @default_forbidden_suffixes)
      |> MapSet.new()

    allowed =
      opts
      |> Keyword.get(:allowed_modules, [])
      |> Enum.map(&Module.split/1)
      |> Enum.map(&Enum.join(&1, "."))
      |> MapSet.new()

    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {:defmodule, meta, [{:__aliases__, _, parts}, do_block]} = node, acc
        when is_list(parts) ->
          full = Enum.map_join(parts, ".", &Atom.to_string/1)
          last = parts |> List.last() |> Atom.to_string()

          matched_suffix =
            Enum.find(forbidden, fn s -> String.ends_with?(last, s) end)

          cond do
            MapSet.member?(allowed, full) -> {node, acc}
            behaviour_module?(do_block) -> {node, acc}
            phoenix_helpers?(parts) -> {node, acc}
            matched_suffix == "Handler" and logger_handler?(do_block) -> {node, acc}
            matched_suffix == "Manager" and process_manager?(do_block) -> {node, acc}
            matched_suffix -> {node, [build_issue(meta, full, matched_suffix) | acc]}
            true -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  # A module that declares `@callback` / `@macrocallback` IS a behaviour
  # — a named seam other modules implement (`CommandHandler`,
  # `EventHandler`), not OOP service-layer naming. The suffix is doing
  # legitimate work, so it's exempt.
  defp behaviour_module?(do_block) when is_list(do_block) do
    case AstKeyword.get(do_block, :do) do
      nil -> false
      body -> defines_callback?(body)
    end
  end

  defp behaviour_module?(_), do: false

  defp defines_callback?(body) do
    {_ast, found?} =
      Macro.prewalk(body, false, fn
        _node, true -> {[], true}
        {:@, _, [{attr, _, _}]} = node, false when attr in [:callback, :macrocallback] -> {node, true}
        node, false -> {node, false}
      end)

    found?
  end

  # `MyAppWeb.ViewHelpers`, `MyAppWeb.Helpers.AdminHelpers`, and the
  # generated `ErrorHelpers`.
  defp phoenix_helpers?(parts) do
    names = Enum.map(parts, &Atom.to_string/1)
    last = List.last(names)

    last == "ErrorHelpers" or
      (String.ends_with?(last, "Helpers") and Enum.any?(names, &String.ends_with?(&1, "Web")))
  end

  # A module defining `log/2`, the `:logger` handler callback.
  defp logger_handler?(do_block) when is_list(do_block) do
    {_ast, found?} =
      Macro.prewalk(AstKeyword.get(do_block, :do), false, fn
        {:def, _, [{:log, _, [_event, _config]} | _]} = node, _acc -> {node, true}
        {:def, _, [{:when, _, [{:log, _, [_event, _config]} | _]} | _]} = node, _acc -> {node, true}
        node, acc -> {node, acc}
      end)

    found?
  end

  defp logger_handler?(_), do: false

  # A module that owns the lifetime of other processes: a supervisor,
  # or a process module that handles the exit of a process it monitors
  # or is linked to.
  defp process_manager?(do_block) when is_list(do_block) do
    case AstKeyword.get(do_block, :do) do
      nil ->
        false

      body ->
        body = SourcerorAst.unwrap_literals(body)
        supervisor?(body) or (OtpModule.uses_genserver?(body) and handles_exit?(body))
    end
  end

  defp process_manager?(_), do: false

  defp supervisor?(body) do
    body
    |> statements()
    |> Enum.any?(
      &match?({:use, _, [{:__aliases__, _, [name]} | _]} when name in [:Supervisor, :DynamicSupervisor], &1)
    )
  end

  defp handles_exit?(body) do
    body
    |> statements()
    |> Enum.any?(fn
      {:def, _, [{:when, _, [{:handle_info, _, [message, _state]}, _guard]} | _]} -> exit_message?(message)
      {:def, _, [{:handle_info, _, [message, _state]} | _]} -> exit_message?(message)
      _statement -> false
    end)
  end

  defp exit_message?({:=, _, [left, right]}), do: exit_message?(left) or exit_message?(right)
  defp exit_message?({:{}, _, [tag | _]}), do: tag in [:DOWN, :EXIT]
  defp exit_message?(_pattern), do: false

  defp statements({:__block__, _, list}) when is_list(list), do: list
  defp statements(single), do: [single]

  defp build_issue(meta, full, suffix) do
    %Issue{
      rule: :manager_service_module_name,
      message:
        "Module `#{full}` ends in `#{suffix}` — OOP service-layer naming. " <>
          "Idiomatic Elixir module names describe what they *are* (a noun: " <>
          "`User`, `Cache`) or *do* (a verb: `Encode`, `Render`), not " <>
          "what they manage. Consider renaming or, if intentional, add to " <>
          "the rule's `allowed_modules:` list.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
