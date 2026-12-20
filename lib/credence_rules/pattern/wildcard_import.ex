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
    `Plug.Test`, `Phoenix.Component`, `Phoenix.ConnTest`,
    `Phoenix.ChannelTest`, `Phoenix.LiveViewTest`, `Mox`, `Mock`,
    `Swoosh.TestAssertions`, and every module under `ExUnit`.
    `import Plug.{Conn, Test}` is exempt when every module it names
    is.
  - An import inside a function body, a `test` block or any other
    nested block: it is scoped to that block. This covers imports
    inside `quote`.
  """

  use CredenceRules.Rule

  @do_not "Do not add `except: []` or a token `:except` list: every other function is still imported unnamed."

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
    [:Phoenix, :ConnTest],
    [:Phoenix, :ChannelTest],
    [:Phoenix, :LiveViewTest],
    [:Mox],
    [:Mock],
    [:Swoosh, :TestAssertions]
  ]
  @dsl_roots [:ExUnit]

  @impl true
  def check(ast, _opts) do
    ast
    |> statements()
    |> Enum.flat_map(&import_issues/1)
  end

  # The statements of the file's top level and of every module body,
  # in source order. Nothing below a statement is visited, except the
  # body of a `defmodule`.
  defp statements({:__block__, _, statements}), do: Enum.flat_map(statements, &statements/1)
  defp statements({:defmodule, _, [_name, [{_do, body} | _]]}), do: statements(body)
  defp statements(statement), do: [statement]

  defp import_issues({:import, meta, [module]}), do: issue_unless_dsl(module, meta, :no_opts)

  defp import_issues({:import, meta, [module, opts]}) when is_list(opts) do
    if has_scope?(opts), do: [], else: issue_unless_dsl(module, meta, :no_scope)
  end

  defp import_issues(_statement), do: []

  defp issue_unless_dsl(module, meta, variant) do
    if module |> modules() |> Enum.all?(&dsl?/1), do: [], else: [build_issue(meta, variant)]
  end

  # The alias segments of each imported module: one for `import Foo.Bar`,
  # one per name for `import Foo.{Bar, Baz}`. A computed module gives `[[]]`.
  defp modules({:__aliases__, _, segments}), do: [segments]

  defp modules({{:., _, [{:__aliases__, _, prefix}, :{}]}, _, names}),
    do: for({:__aliases__, _, segments} <- names, do: prefix ++ segments)

  defp modules(_module), do: [[]]

  defp dsl?([root | _] = segments), do: root in @dsl_roots or segments in @dsl_modules
  defp dsl?([]), do: false

  # `:only` or `:except` makes the import a documented contract.
  defp has_scope?(opts) do
    CredenceRules.AstKeyword.has_key?(opts, :only) or
      CredenceRules.AstKeyword.has_key?(opts, :except)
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
