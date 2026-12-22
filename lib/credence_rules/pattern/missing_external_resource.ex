defmodule CredenceRules.Pattern.MissingExternalResource do
  @moduledoc """
  Build-correctness rule: a module that reads a file while it compiles
  must declare the file with `@external_resource`.

  A file read in a module attribute or directly in the module body runs
  once, at compile time, and its result is frozen into the `.beam`. Mix
  recompiles a module when its source or one of its declared external
  resources changes. Without the declaration, an edit to the file leaves
  the stale contents in the build until something else forces the module
  to recompile.

  ## Bad

      defmodule MyApp.Schema do
        @schema File.read!("priv/schema.json")

        def schema, do: @schema
      end

  ## Good

      defmodule MyApp.Schema do
        @external_resource "priv/schema.json"
        @schema File.read!("priv/schema.json")

        def schema, do: @schema
      end

  ## Detection

  For each `defmodule`, the rule collects the calls to `File.read/1`,
  `File.read!/1`, `File.stream!/1,2,3`, `:file.read_file/1` and
  `:file.consult/1` that run while the module compiles: those in a
  module attribute or elsewhere in the module body, including the piped
  form (`path |> File.read!()`). A read is flagged when either holds:

  - the module declares no `@external_resource` at all;
  - the read path and every declared resource are string literals, and
    no declaration equals the read path.

  An attribute read (`@path`) is replaced before comparing by the value
  the attribute holds at that line: its latest definition above the
  read. So `@external_resource @path` covers `File.read!(@path)`, and a
  read after `@path` is set again is compared with the new value.
  `Elixir.File` is read as `File`.

  ## Not flagged

  - Reads inside `def`, `defp`, `defmacro`, `defmacrop` and `quote`:
    they run when the function or the generated code runs. A read
    inside `unquote(...)` in a function body does run at compile time
    and is missed.
  - Reads inside an anonymous function, unless it is an argument of an
    `Enum`, `Stream`, `Map`, `Keyword`, `List` or `Task` call, which
    runs it while the module compiles. A stored function
    (`plug :load, with: fn -> File.read!(path) end`) runs later.
  - Reads inside the `do` block of a macro call other than `if`,
    `unless`, `case`, `cond`, `with`, `for` and `try`: `test "..." do`
    or `schema "..." do` define code that runs later.
  - A module with at least one `@external_resource` whose paths are
    computed (variables, `Path.join/2`, a comprehension over
    `Path.wildcard/1`): the rule cannot tell which file a computed path
    names, so it assumes the declaration covers the read.
  - A module that defines `__mix_recompile__?/0`, which tracks its
    inputs itself.
  - `.exs` files, which are evaluated on every run instead of compiled
    into the build.
  - Reads reached through a helper call (`@data load_schema()`) or a
    capture (`&File.read!/1`).
  - Directory listings (`File.ls!/1`, `Path.wildcard/1`):
    `@external_resource` tracks files, so a directory needs
    `__mix_recompile__?/0`.
  """

  use CredenceRules.Rule

  alias CredenceRules.AstMatch

  @severity :medium
  @confidence :high

  @hint """
  Add `@external_resource path` above the compile-time read, using the
  same path expression. For a set of files, declare each one inside the
  comprehension that reads them. For a directory whose file list can
  change, define `__mix_recompile__?/0`.
  """

  @carve_outs [
    "The file is produced by the same build step and never edited by hand",
    "The module is recompiled on every build by another mechanism (`@compile` options, a compiler task)"
  ]

  @do_not "Do not move the read behind a helper call or add an `@external_resource` for another or a computed path: the file can still change without a recompile."

  # Message label => ExAST pattern. `path` captures the first argument;
  # ExAST also matches the piped spelling of each call.
  @read_patterns %{
    "File.read/1" => "File.read(path)",
    "File.read!/1" => "File.read!(path)",
    "File.stream!" => "File.stream!(path, ...)",
    ":file.read_file/1" => ":file.read_file(path)",
    ":file.consult/1" => ":file.consult(path)"
  }

  @runtime_scopes [:def, :defp, :defmacro, :defmacrop, :quote, :defmodule, :fn]

  # Calls whose `do` block runs while the module compiles.
  @compile_time_blocks [:if, :unless, :case, :cond, :with, :for, :try]

  # Modules whose functions call a function argument immediately.
  @eager_modules [:Enum, :Stream, :Map, :Keyword, :List, :Task]

  # Bounds attribute substitution when attributes refer to each other.
  @max_resolve_depth 5

  @impl true
  def priority, do: 470

  @impl true
  def check(ast, opts) do
    if script?(opts) do
      []
    else
      ast
      |> module_bodies()
      |> Enum.flat_map(&check_module/1)
      |> Enum.sort_by(& &1.meta.line)
    end
  end

  defp script?(opts) do
    case Keyword.get(opts, :source_path) do
      path when is_binary(path) -> String.ends_with?(path, ".exs")
      _ -> false
    end
  end

  # Every `defmodule` body in the file, nested modules included, as
  # `{name, body}`. Modules inside `quote` are generated code, not
  # modules of this file.
  defp module_bodies(ast) do
    {_ast, modules} =
      Macro.prewalk(ast, [], fn
        {:quote, _, _}, acc ->
          {nil, acc}

        {:defmodule, _, [name, [{:do, body} | _]]} = node, acc ->
          {node, [{Macro.to_string(strip_meta(name)), body} | acc]}

        node, acc ->
          {node, acc}
      end)

    modules
  end

  defp check_module({name, body}) do
    if defines_mix_recompile?(body) do
      []
    else
      compile_time = compile_time_code(body)
      definitions = attribute_definitions(compile_time)

      declared =
        compile_time
        |> external_resources()
        |> Enum.map(fn {path, line} -> resolve(path, definitions, line) end)

      compile_time
      |> AstMatch.find_many(@read_patterns)
      |> Enum.reject(&covered?(resolve(&1.captures.path, definitions, &1.line), declared))
      |> Enum.map(&build_issue(&1, name))
    end
  end

  # The module body with everything that does not run during this
  # module's compilation replaced by `nil`.
  defp compile_time_code(body) do
    Macro.prewalk(body, fn
      {{:., _, [{:__aliases__, _, [module]}, _fun]} = callee, meta, args}
      when module in @eager_modules and is_list(args) ->
        {callee, meta, Enum.map(args, &mark_eager/1)}

      {scope, _, args} when scope in @runtime_scopes and is_list(args) ->
        nil

      {:__aliases__, meta, [:"Elixir" | [_ | _] = rest]} ->
        {:__aliases__, meta, rest}

      {name, _, args} = node when is_atom(name) and is_list(args) ->
        if name not in @compile_time_blocks and do_block?(args), do: nil, else: node

      node ->
        node
    end)
  end

  # Renames the `fn` so the walk keeps its body.
  defp mark_eager({:fn, meta, clauses}), do: {:eager_fn, meta, clauses}
  defp mark_eager(arg), do: arg

  defp do_block?(args), do: match?([{:do, _body} | _], List.last(args))

  defp defines_mix_recompile?(body) do
    {_ast, found?} =
      Macro.prewalk(body, false, fn
        {:def, _, [{:__mix_recompile__?, _, _} | _]} = node, _found -> {node, true}
        node, found -> {node, found}
      end)

    found?
  end

  defp external_resources(compile_time) do
    {_ast, declared} =
      Macro.prewalk(compile_time, [], fn
        {:@, meta, [{:external_resource, _, [path]}]} = node, acc ->
          {node, [{strip_meta(path), Keyword.get(meta, :line)} | acc]}

        node, acc ->
          {node, acc}
      end)

    declared
  end

  # Every attribute definition as `{name, line, value}`.
  defp attribute_definitions(compile_time) do
    {_ast, definitions} =
      Macro.prewalk(compile_time, [], fn
        {:@, meta, [{name, _, [value]}]} = node, acc when is_atom(name) ->
          {node, [{name, Keyword.get(meta, :line), strip_meta(value)} | acc]}

        node, acc ->
          {node, acc}
      end)

    definitions
  end

  # `path` with each attribute read replaced by the value the attribute
  # holds at `line`.
  defp resolve(path, definitions, line), do: resolve(path, definitions, line, @max_resolve_depth)

  defp resolve(path, _definitions, _line, 0), do: path

  defp resolve(path, definitions, line, depth) do
    Macro.prewalk(path, fn
      {:@, _, [{name, _, context}]} = node when is_atom(name) and is_atom(context) ->
        case definition_at(definitions, name, line) do
          {defined_at, value} -> resolve(value, definitions, defined_at, depth - 1)
          nil -> node
        end

      node ->
        node
    end)
  end

  # The latest definition of `name` at or above `line`.
  defp definition_at(definitions, name, line) when is_integer(line) do
    definitions
    |> Enum.filter(fn {defined, at, _value} -> defined == name and is_integer(at) and at <= line end)
    |> Enum.max_by(fn {_name, at, _value} -> at end, fn -> nil end)
    |> case do
      {_name, at, value} -> {at, value}
      nil -> nil
    end
  end

  defp definition_at(_definitions, _name, _line), do: nil

  defp covered?(_path, []), do: false

  defp covered?(path, declared) do
    path in declared or not (is_binary(path) and Enum.all?(declared, &is_binary/1))
  end

  defp strip_meta(ast), do: Macro.prewalk(ast, &Macro.update_meta(&1, fn _meta -> [] end))

  defp build_issue(%{pattern: call, line: line, captures: %{path: path}}, module) do
    %Issue{
      rule: :missing_external_resource,
      message:
        "`#{call}` reads #{describe(path)} while `#{module}` compiles, and the module " <>
          "declares no matching `@external_resource`. Edits to the file do not " <>
          "trigger recompilation, so the build keeps the stale contents. Add " <>
          "`@external_resource` with the same path above the read.",
      meta: %{line: line}
    }
  end

  defp describe(path) when is_binary(path), do: inspect(path)
  defp describe(_path), do: "a file"
end
