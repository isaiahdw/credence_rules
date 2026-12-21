defmodule CredenceRules.CrossFile.DocFalseOnPublicFunction do
  @moduledoc """
  Readability rule: `@doc false` on a public `def` that no other scanned
  file refers to hides a function that should be `defp`.

  `@doc false` is for a function that has to be public — another
  module, a test or a framework calls it — and is not part of the
  documented API. On a function only its own file uses, it is
  cargo-culted hiding, typically copied from Phoenix generators or LLM
  output: the function looks private and is still callable from
  anywhere.

  ## Bad

      # lib/my_app/keys.ex — nothing else names `fetch_keys`
      defmodule MyApp.Keys do
        def current, do: cache(&fetch_keys/0)

        @doc false
        def fetch_keys, do: ...

        @doc false
        def sign(payload, key), do: ...
      end

      # test/my_app/keys_test.exs
      assert MyApp.Keys.sign("payload", key)

  `fetch_keys/0` is reported. `sign/2` is not: the test calls it.

  ## Good

      defmodule MyApp.Keys do
        def current, do: cache(&fetch_keys/0)

        defp fetch_keys, do: ...

        @doc false
        def sign(payload, key), do: ...
      end

  ## Detection

  A file is examined when it has at least `:min_count` hidden functions
  (default 2; override via opts: `min_count: 3`). A hidden function is a
  public `def` under `@doc false` that is none of these, which have to
  be public or are meant to carry `@doc false`:

  - OTP callbacks (`init`, `handle_call`, `handle_cast`, `handle_info`,
    `handle_continue`, `terminate`, `code_change`, `format_status`,
    `child_spec`, `start_link`) and any `def` under `@impl` (such as
    `@impl true`, `@impl MyBehaviour`, or `@impl :erlang_behaviour`;
    not `@impl false`)
  - `:logger` handler callbacks: `log/2`, `adding_handler/1`,
    `removing_handler/1`, `changing_config/3`, `filter_config/1`
  - dunder functions (`__using__`, `__before_compile__`,
    `__after_compile__`, …)
  - a function the same file refers to by name in a form that only
    works on a public function:
    - an MFA tuple — `{__MODULE__, :endpoint_start, [start]}`
    - a remote capture or call — `&__MODULE__.type_tags/1`,
      `Git.git_dir(file_system)`
    - `apply(mod, :name, args)`
  - `dispatch/3` in a file that passes `__MODULE__` as the dispatcher
    of a `Phoenix.PubSub` broadcast —
    `Phoenix.PubSub.broadcast(pubsub, topic, message, __MODULE__)`

  Each hidden function of such a file is reported unless another
  scanned file, test files included, refers to it:

  | Reference in the other file | Example |
  |---|---|
  | remote call | `MyApp.Keys.sign(payload, key)` |
  | remote capture | `&MyApp.Keys.sign/2` |
  | MFA tuple or `apply/3` | `{MyApp.Keys, :sign, [payload, key]}` |
  | `defdelegate` | `defdelegate sign(payload, key), to: MyApp.Keys` |
  | the atom, in a file that names the module | `function_exported?(MyApp.Keys, :sign, 2)` |
  | local call or capture of a name the file does not define, under an `import` of the module | `import MyApp.Keys` … `sign(payload, key)` |

  The module of a reference is read through the file's `alias`
  declarations, and a name that is a trailing part of the module's name
  (`Keys.sign(…)` for `MyApp.Keys`) counts as that module. An `import`
  is also found in the file of a module the other file brings in with
  `use`, so a helper imported by a case template or a `use MyAppWeb,
  :html` block is seen.

  A reference the rule cannot resolve counts as a reference: a call,
  capture, MFA tuple or `apply/3` on a variable, a module attribute or
  another expression (`mod.sign(payload, key)`), an `import` or `use` of
  a computed module, and any reference to a function defined in a
  `defimpl` or a `quote` block.

  ## Carve-outs

  Code outside the scanned paths is not seen. Keep `@doc false` on a
  function that another application or a script calls, and document
  the exception at the code:

      # credence:doc_false_on_public_function — called from rel/overlays/migrate.sh
      def migrate, do: ...

  ## Changed-code mode

  `mix credence.check --changed` reports a finding of this rule when the
  line of its `def` is changed.

  Adapted from
  [`ExSlop.Check.Readability.DocFalseOnPublicFunction`](https://hex.pm/packages/ex_slop).
  """

  @behaviour CredenceRules.CrossFile.Rule

  alias Credence.Issue
  alias CredenceRules.{AstKeyword, SourcerorAst}
  alias CredenceRules.CrossFile.ModuleGraph

  @default_min_count 2

  @otp_callbacks ~w(child_spec start_link init terminate code_change
    handle_call handle_cast handle_info handle_continue format_status)a

  @logger_handler_callbacks [
    log: 2,
    adding_handler: 1,
    removing_handler: 1,
    changing_config: 3,
    filter_config: 1
  ]

  @pubsub_broadcasts ~w(broadcast broadcast! broadcast_from broadcast_from!
    local_broadcast local_broadcast_from direct_broadcast direct_broadcast!)a

  @dunder_functions ~w(__using__ __before_compile__ __after_compile__
    __changeset__ __struct__ __schema__ __fields__ __resource__)a

  @definitions [:def, :defp, :defmacro, :defmacrop]

  # Scopes whose functions belong to a module this file does not name.
  @opaque_scopes [:defimpl, :quote]

  @doc false
  def hint,
    do:
      "Make the function `defp`. If code outside the scanned paths calls it, keep it public " <>
        "and say so in a `# credence:doc_false_on_public_function — <who calls it>` comment " <>
        "on the line above the `def`."

  @doc false
  def carve_outs,
    do: [
      "A function called only from outside the scanned paths: another application, a release script, a remote node through `:rpc` / `:erpc`",
      "A callback a library invokes by name that is not an OTP, `:logger` handler or PubSub dispatcher callback and has no `@impl`",
      "A function reached only through `apply/3` or an MFA whose function name is computed at runtime"
    ]

  @doc false
  def do_not,
    do:
      "Do not add a call from another module or a test to make the function look used, and do not " <>
        "replace `@doc false` with a placeholder `@doc`: an internal function stays public either way."

  @impl true
  def check(files, opts) do
    min_count = Keyword.get(opts, :min_count, @default_min_count)
    scanned = Enum.map(files, fn {path, ast} -> scan(path, SourcerorAst.unwrap_literals(ast)) end)
    imports = imports_by_path(scanned)

    for %{hidden: hidden} = file when length(hidden) >= min_count <- scanned,
        function <- hidden,
        others = Enum.reject(scanned, &(&1.path == file.path)),
        not Enum.any?(others, &refers?(&1, function, imports)) do
      build_issue(file.path, function)
    end
  end

  defp scan(path, ast) do
    referenced = referenced_names(ast)

    {_ast, %{hits: hits, modules: modules}} =
      Macro.traverse(
        ast,
        %{hits: [], modules: [], armed?: false, impl?: false, scopes: []},
        &enter/2,
        &leave/2
      )

    ast
    |> references()
    |> Map.merge(%{
      path: path,
      defined_modules: modules,
      hidden: hits |> Enum.reverse() |> Enum.reject(&referenced?(&1, referenced))
    })
  end

  # --- hidden functions and modules of one file ---

  defp referenced?(%{name: name, arity: arity}, referenced) do
    MapSet.member?(referenced, name) or MapSet.member?(referenced, {name, arity})
  end

  defp enter({:defmodule, _, [name | _]} = node, %{scopes: scopes, modules: modules} = acc) do
    module = qualify(ModuleGraph.module_name(name), scopes)
    {node, %{acc | scopes: [module | scopes], modules: [module | modules], armed?: false, impl?: false}}
  end

  defp enter({scope, _, args} = node, %{scopes: scopes} = acc)
       when scope in @opaque_scopes and is_list(args) do
    {node, %{acc | scopes: [:unknown | scopes], armed?: false, impl?: false}}
  end

  # `@doc false` arms the next public `def`.
  defp enter({:@, _, [{:doc, _, [false]}]} = node, acc), do: {node, %{acc | armed?: true}}

  # `@impl false` explicitly marks a non-callback; any other `@impl` marks a callback.
  defp enter({:@, _, [{:impl, _, [false]}]} = node, acc), do: {node, %{acc | impl?: false}}
  defp enter({:@, _, [{:impl, _, [_]}]} = node, acc), do: {node, %{acc | impl?: true}}

  defp enter({:@, _, [{attribute, _, _}]} = node, acc) when attribute in [:doc, :moduledoc],
    do: {node, %{acc | armed?: false}}

  defp enter({:def, meta, [head | _]} = node, %{armed?: armed?, impl?: impl?, scopes: scopes} = acc) do
    acc = %{acc | armed?: false, impl?: false}

    if armed? and not impl? do
      case def_name_arity(head) do
        {name, arity} when is_atom(name) ->
          if exempt?(name, arity),
            do: {node, acc},
            else: {node, %{acc | hits: [hit(meta, name, arity, scopes) | acc.hits]}}

        nil ->
          {node, acc}
      end
    else
      {node, acc}
    end
  end

  defp enter({kind, _, _} = node, acc) when kind in [:defp, :defmacro, :defmacrop, :defdelegate],
    do: {node, %{acc | armed?: false, impl?: false}}

  defp enter(node, acc), do: {node, acc}

  defp leave({scope, _, args} = node, %{scopes: [_ | scopes]} = acc)
       when scope in [:defmodule | @opaque_scopes] and is_list(args),
       do: {node, %{acc | scopes: scopes, armed?: false, impl?: false}}

  defp leave(node, acc), do: {node, acc}

  defp qualify(nil, _scopes), do: :unknown
  defp qualify(name, [parent | _]) when is_binary(parent), do: parent <> "." <> name
  defp qualify(name, _scopes), do: name

  defp hit(meta, name, arity, scopes) do
    %{line: Keyword.get(meta, :line), name: name, arity: arity, module: List.first(scopes, :unknown)}
  end

  # `:when` is itself an atom, so the guarded head comes first.
  defp def_name_arity({:when, _, [inner | _]}), do: def_name_arity(inner)
  defp def_name_arity({name, _, args}) when is_atom(name) and is_list(args), do: {name, length(args)}
  defp def_name_arity({name, _, _}) when is_atom(name), do: {name, 0}
  defp def_name_arity(_), do: nil

  defp exempt?(name, arity) do
    name in @otp_callbacks or name in @dunder_functions or {name, arity} in @logger_handler_callbacks
  end

  # Function names the file refers to as a public function: the
  # function of an MFA tuple, of a remote call or capture on a module,
  # or of an `apply/3`. `{:dispatch, 3}` stands for the dispatcher
  # callback of a `Phoenix.PubSub` broadcast given `__MODULE__`.
  defp referenced_names(ast) do
    {_ast, names} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:{}, _, [_module, name, _args]} = node, acc when is_atom(name) ->
          {node, MapSet.put(acc, name)}

        {:apply, _, [_module, name, _args]} = node, acc when is_atom(name) ->
          {node, MapSet.put(acc, name)}

        {{:., _, [{module, _, _} = target, name]}, _, args} = node, acc
        when module in [:__MODULE__, :__aliases__] and is_atom(name) ->
          acc = MapSet.put(acc, name)

          if pubsub_dispatcher?(target, name, args),
            do: {node, MapSet.put(acc, {:dispatch, 3})},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    names
  end

  defp pubsub_dispatcher?({:__aliases__, _, segments}, name, args) when is_list(args) do
    List.last(segments) == :PubSub and name in @pubsub_broadcasts and
      match?({:__MODULE__, _, _}, List.last(args))
  end

  defp pubsub_dispatcher?(_target, _name, _args), do: false

  # --- what one file refers to ---

  # `modules`: every module the file names. `remote`: `{module, function}`
  # of each call, capture, MFA tuple, `apply/3` and `defdelegate`, the
  # module `:unknown` when it is not an alias. `atoms`: atom literals.
  # `locals`: names called or captured without a module. `defined`:
  # names the file defines. `imports` / `uses`: modules it imports and
  # uses, `:unknown` for a computed one.
  defp references(ast) do
    empty = %{modules: [], remote: [], atoms: [], locals: [], defined: [], imports: [], uses: []}

    ast
    |> collect(ModuleGraph.aliases(ast), empty)
    |> Map.new(fn {key, values} -> {key, MapSet.new(values)} end)
  end

  defp collect({:&, _, [{:/, _, [{{:., _, [receiver, name]}, _, []}, _arity]}]}, aliases, acc)
       when is_atom(name) do
    collect(receiver, aliases, remote(acc, receiver, name, aliases))
  end

  defp collect({:&, _, [{:/, _, [{name, _, context}, _arity]}]}, _aliases, acc)
       when is_atom(name) and is_atom(context),
       do: add(acc, :locals, name)

  defp collect({{:., _, [receiver, name]}, meta, args}, aliases, acc) when is_atom(name) and is_list(args) do
    acc = if field_access?(receiver, meta, args), do: acc, else: remote(acc, receiver, name, aliases)
    collect([receiver | args], aliases, acc)
  end

  defp collect({form, _, [receiver, name, args] = children}, aliases, acc)
       when form in [:{}, :apply] and is_atom(name) do
    acc = if argument_list?(args), do: remote(acc, receiver, name, aliases), else: acc
    collect(children, aliases, acc)
  end

  defp collect({:defdelegate, _, [head, opts]}, aliases, acc) when is_list(opts) do
    acc =
      case def_name_arity(head) do
        {name, _arity} -> acc |> add(:defined, name) |> remote(AstKeyword.get(opts, :to), name, aliases)
        nil -> acc
      end

    collect(opts, aliases, acc)
  end

  defp collect({directive, _, [target | _] = args}, aliases, acc) when directive in [:import, :use] do
    key = if directive == :import, do: :imports, else: :uses
    collect(args, aliases, add(acc, key, module_of(target, aliases)))
  end

  defp collect({kind, _, [head | _] = args}, aliases, acc) when kind in @definitions do
    acc =
      case def_name_arity(head) do
        {name, _arity} -> add(acc, :defined, name)
        nil -> acc
      end

    collect(args, aliases, acc)
  end

  defp collect({:__aliases__, _, _} = node, aliases, acc), do: add(acc, :modules, module_of(node, aliases))

  defp collect({name, _, args}, aliases, acc) when is_atom(name) and is_list(args),
    do: collect(args, aliases, add(acc, :locals, name))

  defp collect({form, _, args}, aliases, acc) when is_list(args), do: collect([form | args], aliases, acc)
  defp collect({_name, _, context}, _aliases, acc) when is_atom(context), do: acc
  defp collect({left, right}, aliases, acc), do: collect(right, aliases, collect(left, aliases, acc))

  defp collect(nodes, aliases, acc) when is_list(nodes),
    do: Enum.reduce(nodes, acc, &collect(&1, aliases, &2))

  defp collect(atom, _aliases, acc) when is_atom(atom) and atom not in [nil, true, false],
    do: add(acc, :atoms, atom)

  defp collect(_node, _aliases, acc), do: acc

  defp add(acc, key, value), do: Map.update!(acc, key, &[value | &1])

  # `conn.params` reads a field; `mod.sign()` and `Keys.sign` call.
  defp field_access?({:__aliases__, _, _}, _meta, _args), do: false
  defp field_access?(_receiver, meta, args), do: args == [] and Keyword.get(meta, :no_parens, false)

  # The third element of an MFA: a list of arguments, or an expression
  # that may hold one.
  defp argument_list?(args), do: is_list(args) or match?({_, _, _}, args)

  # A function of this file's own module or of an Erlang module is not
  # a function of another project module.
  defp remote(acc, {:__MODULE__, _, context}, _name, _aliases) when is_atom(context), do: acc
  defp remote(acc, receiver, _name, _aliases) when is_atom(receiver), do: acc
  defp remote(acc, receiver, name, aliases), do: add(acc, :remote, {module_of(receiver, aliases), name})

  defp module_of({:__aliases__, _, _} = node, aliases) do
    case ModuleGraph.module_name(node) do
      nil -> :unknown
      name -> ModuleGraph.expand(name, aliases)
    end
  end

  defp module_of(_expression, _aliases), do: :unknown

  # --- matching a file's references against a hidden function ---

  defp refers?(file, %{module: module, name: name}, imports) do
    Enum.any?(file.remote, fn {target, function} -> function == name and names?(target, module) end) or
      (MapSet.member?(file.atoms, name) and Enum.any?(file.modules, &names?(&1, module))) or
      (MapSet.member?(file.locals, name) and not MapSet.member?(file.defined, name) and
         Enum.any?(Map.fetch!(imports, file.path), &names?(&1, module)))
  end

  # True if `written`, a module name as a file writes it, may stand for
  # `module`: the same name, a trailing part of it (an alias this rule
  # does not see), or either one unknown.
  defp names?(:unknown, _module), do: true
  defp names?(_written, :unknown), do: true
  defp names?(written, module), do: written == module or String.ends_with?(module, "." <> written)

  # `path => imported modules`: the file's own `import`s plus those in
  # the file of every module it brings in with `use`, followed through
  # the `use`s of that file.
  defp imports_by_path(scanned) do
    Map.new(scanned, fn file -> {file.path, imports_of([file], scanned, MapSet.new(), MapSet.new())} end)
  end

  defp imports_of([], _scanned, _seen, imports), do: imports

  defp imports_of([file | rest], scanned, seen, imports) do
    if MapSet.member?(seen, file.path) do
      imports_of(rest, scanned, seen, imports)
    else
      used = Enum.filter(scanned, &defines_any?(&1, file.uses))
      imports = imports |> MapSet.union(file.imports) |> unknown_use(file.uses)
      imports_of(used ++ rest, scanned, MapSet.put(seen, file.path), imports)
    end
  end

  defp unknown_use(imports, uses) do
    if MapSet.member?(uses, :unknown), do: MapSet.put(imports, :unknown), else: imports
  end

  defp defines_any?(file, uses) do
    Enum.any?(file.defined_modules, fn module ->
      is_binary(module) and Enum.any?(uses, &(is_binary(&1) and names?(&1, module)))
    end)
  end

  defp build_issue(path, %{line: line, name: name, arity: arity}) do
    %Issue{
      rule: :doc_false_on_public_function,
      message:
        "`@doc false` on public `def #{name}/#{arity}`, which no other scanned file calls, " <>
          "captures or names. Make it `defp` if it is internal, or keep it public and say who " <>
          "calls it if the caller is outside the scanned paths.",
      meta: %{line: line, path: path, name: name}
    }
  end
end
