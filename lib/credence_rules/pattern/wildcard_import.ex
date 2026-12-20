defmodule CredenceRules.Pattern.WildcardImport do
  @moduledoc """
  DRY rule: `import Foo` without `:only` brings every public function
  from `Foo` into local scope. Readers can no longer tell whether
  `bar(x)` is a local call, a Kernel call, or a call into `Foo` —
  every name has to be checked against the imported module's surface.

  Force the author to enumerate what they're bringing in. `:only`
  makes the import a documented contract (these names belong to Foo);
  any later code that uses a different `Foo` function has to add it
  to `:only` explicitly, which puts the name in a place reviewers can
  see.

  ## Bad

      import Logger
      # Is `debug(...)` here `Logger.debug` or a local? Reader can't tell.

      import MyAppWeb.SessionHelpers
      # Every public function of the helper module, whatever it grows to.

  ## Good

      import Logger, only: [debug: 1, info: 1, warning: 1]
      import MyAppWeb.SessionHelpers, only: [current_user: 1]

  ## Detection

  `import Foo` with no `:only` and no `:except`, written as a statement
  of a module body or at the top level of a file.

  ## Not flagged

  - `import Foo, only: [...]`, `only: :functions`, `only: :macros`.
  - `import Foo, except: [...]`.
  - Modules that are a DSL, written to be imported whole: `Config`,
    `Bitwise`, `Record`, `Ecto.Query`, `Ecto.Changeset`, `Plug.Conn`,
    `Plug.Test`, `Phoenix.Component`, `Phoenix.Controller`,
    `Phoenix.HTML`, `Phoenix.LiveView`, `Phoenix.LiveView.Router`,
    `Phoenix.LiveDashboard.Router`, `Phoenix.ConnTest`,
    `Phoenix.ChannelTest`, `Phoenix.LiveViewTest`, `Oban.Web.Router`,
    `Swoosh.Email`, `Telemetry.Metrics`, `Nx.Defn`,
    `Pgvector.Ecto.Query`, `Mox`, `Mock`, `Swoosh.TestAssertions`, and
    every module under `ExUnit`. `import Plug.{Conn, Test}` is exempt
    when every module it names is.
  - A function-component module imported into a module that renders
    HEEx, so templates can call `<.name>`. The imported module has a
    `Components` segment (`MyAppWeb.Components.Buttons`) or a name
    ending in `Components` or `Component` (`MyAppWeb.CoreComponents`).
    The importing module has `use Phoenix.Component`,
    `use Phoenix.LiveView`, `use Phoenix.LiveComponent`, or
    `use MyAppWeb, :kind`.
  - In a test file (under a `test` directory or named `*_test.exs`):
    - a test-support module named `*Helpers`, `*Fixtures` or
      `*Factory`;
    - the module under test: `MyApp.FooTest` importing `MyApp.Foo`.
  - An import inside a function body, a `test` block or any other
    nested block: it is scoped to that block. This covers imports
    inside `quote`.
  """

  use CredenceRules.Rule

  @do_not "Do not add `except: []` or a token `:except` list: every other function is still imported unnamed."

  @carve_outs [
    "DSL modules written to be imported whole (`Ecto.Query`, `Plug.Conn`, `Phoenix.Controller`, `Swoosh.Email`, …)",
    "A function-component module (`*Components`) imported into a module that renders HEEx",
    "In a test file: `*Helpers` / `*Fixtures` / `*Factory` modules and the module under test"
  ]

  alias CredenceRules.{AstKeyword, TestPath}

  @impl true
  def priority, do: 350

  @dsl_modules [
    [:Config],
    [:Bitwise],
    [:Record],
    [:Ecto, :Query],
    [:Ecto, :Changeset],
    [:Plug, :Conn],
    [:Plug, :Test],
    [:Phoenix, :Component],
    [:Phoenix, :Controller],
    [:Phoenix, :HTML],
    [:Phoenix, :LiveView],
    [:Phoenix, :LiveView, :Router],
    [:Phoenix, :LiveDashboard, :Router],
    [:Phoenix, :ConnTest],
    [:Phoenix, :ChannelTest],
    [:Phoenix, :LiveViewTest],
    [:Oban, :Web, :Router],
    [:Swoosh, :Email],
    [:Telemetry, :Metrics],
    [:Nx, :Defn],
    [:Pgvector, :Ecto, :Query],
    [:Mox],
    [:Mock],
    [:Swoosh, :TestAssertions]
  ]
  @dsl_roots [:ExUnit]

  @heex_uses [:Component, :LiveView, :LiveComponent]
  @test_support_suffixes ["Helpers", "Fixtures", "Factory"]

  @impl true
  def check(ast, opts) do
    test_file? = TestPath.test_file?(opts)

    ast
    |> scopes(nil)
    |> Enum.flat_map(fn {module, statements} ->
      scope = %{
        module: module,
        test_file?: test_file?,
        renders_heex?: Enum.any?(statements, &heex_use?/1)
      }

      Enum.flat_map(statements, &import_issues(&1, scope))
    end)
  end

  # The file's top level and every module body as `{name, statements}`,
  # in source order. `name` is the alias segments of the module, `nil`
  # for the top level and for a module with a computed name. Nothing
  # below a statement is visited, except the body of a `defmodule`.
  defp scopes(body, module) do
    statements = statements(body)
    [{module, statements} | Enum.flat_map(statements, &nested_scopes(&1, module))]
  end

  defp nested_scopes({:defmodule, _, [name, kw]}, parent) when is_list(kw) do
    case AstKeyword.get(kw, :do) do
      nil -> []
      body -> scopes(body, module_name(name, parent))
    end
  end

  defp nested_scopes(_statement, _parent), do: []

  defp module_name({:__aliases__, _, segments}, parent) do
    if Enum.all?(segments, &is_atom/1), do: (parent || []) ++ segments
  end

  defp module_name(_name, _parent), do: nil

  defp statements({:__block__, _, statements}) when is_list(statements), do: statements
  defp statements(statement), do: [statement]

  # `use Phoenix.Component`, `use Phoenix.LiveView`, `use MyAppWeb, :live_view`.
  defp heex_use?({:use, _, [{:__aliases__, _, segments} | args]}) do
    last = List.last(segments)
    last in @heex_uses or (web_module?(last) and web_kind?(args))
  end

  defp heex_use?(_statement), do: false

  defp web_module?(last), do: is_atom(last) and last |> Atom.to_string() |> String.ends_with?("Web")

  defp web_kind?([{:__block__, _, [kind]} | _]), do: is_atom(kind)
  defp web_kind?([kind | _]), do: is_atom(kind)
  defp web_kind?([]), do: false

  defp import_issues({:import, meta, [module]}, scope),
    do: issue_unless_exempt(module, meta, :no_opts, scope)

  defp import_issues({:import, meta, [module, opts]}, scope) when is_list(opts) do
    if has_scope?(opts), do: [], else: issue_unless_exempt(module, meta, :no_scope, scope)
  end

  defp import_issues(_statement, _scope), do: []

  defp issue_unless_exempt(module, meta, variant, scope) do
    if module |> modules() |> Enum.all?(&exempt?(&1, scope)),
      do: [],
      else: [build_issue(meta, variant)]
  end

  # The alias segments of each imported module: one for `import Foo.Bar`,
  # one per name for `import Foo.{Bar, Baz}`. A computed module gives `[[]]`.
  defp modules({:__aliases__, _, segments}), do: [segments]

  defp modules({{:., _, [{:__aliases__, _, prefix}, :{}]}, _, names}),
    do: for({:__aliases__, _, segments} <- names, do: prefix ++ segments)

  defp modules(_module), do: [[]]

  defp dsl?([root | _] = segments), do: root in @dsl_roots or segments in @dsl_modules

  defp exempt?([], _scope), do: false

  defp exempt?(segments, scope) do
    dsl?(segments) or
      (scope.renders_heex? and component_module?(segments)) or
      (scope.test_file? and (test_support?(segments) or module_under_test?(segments, scope.module)))
  end

  defp component_module?(segments) do
    :Components in segments or last_ends_with?(segments, ["Components", "Component"])
  end

  defp test_support?(segments), do: last_ends_with?(segments, @test_support_suffixes)

  defp last_ends_with?(segments, suffixes) do
    case List.last(segments) do
      last when is_atom(last) -> last |> Atom.to_string() |> String.ends_with?(suffixes)
      _ -> false
    end
  end

  # `MyApp.FooTest` importing `MyApp.Foo`.
  defp module_under_test?(_segments, nil), do: false

  defp module_under_test?(segments, test_module) do
    {parents, [last]} = Enum.split(test_module, -1)
    last = Atom.to_string(last)

    String.ends_with?(last, "Test") and
      Enum.map(segments, &to_string/1) ==
        Enum.map(parents, &to_string/1) ++ [String.replace_suffix(last, "Test", "")]
  end

  # `:only` or `:except` makes the import a documented contract.
  defp has_scope?(opts) do
    AstKeyword.has_key?(opts, :only) or AstKeyword.has_key?(opts, :except)
  end

  defp build_issue(meta, variant) do
    detail =
      case variant do
        :no_opts -> "no options"
        :no_scope -> "no `:only` / `:except`"
      end

    %Issue{
      rule: :wildcard_import,
      message:
        "Wildcard `import` (#{detail}) brings every public function from the module " <>
          "into local scope. Readers can't tell whether `name(...)` is local, Kernel, " <>
          "or imported. Use `import Foo, only: [name: 1, other: 2]` so the surface is " <>
          "documented and reviewable.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
