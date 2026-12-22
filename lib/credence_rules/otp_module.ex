defmodule CredenceRules.OtpModule do
  @moduledoc """
  Shared OTP-shape predicates and scans for the concurrency / boundary
  rules.

  Several rules only apply *inside* a process module — `Process.sleep`
  in a callback, `:persistent_term.put` instead of state, an
  `async_nolink` with no `:DOWN` handling — or inside its `init/1`.
  They share this one implementation of "does this module body
  `use GenServer`?" and "is this def `init/1`?".

  The predicates operate on the **module body** (the `do` block of a
  `defmodule`) or a def head; the `scan_*` functions take a whole file
  AST and find those parts themselves.

  Each `scan_*` function returns one issue per source line, ordered by
  line. When several issues share a line, the module or def that starts
  last in the file takes precedence, and within it the first issue
  `scan` returned is kept.
  """

  alias Credence.Issue

  # `use GenServer` and `use GenStage` both make the module a process
  # owner with the same state-ownership expectations.
  @process_owners [:GenServer, :GenStage]

  @typedoc "Finds the issues in one module body or one def body."
  @type scan :: (Macro.t() -> [Issue.t()])

  @doc """
  True if the module body contains a `use GenServer` / `use GenStage`
  statement (with or without options).

  Checks top-level statements only — a `use` nested inside a macro or a
  conditional isn't a straightforward process module.
  """
  @spec uses_genserver?(Macro.t()) :: boolean()
  def uses_genserver?(module_body), do: uses?(module_body, @process_owners)

  @doc """
  True if `head` is the head of an `init/1` definition, with or without
  a guard.
  """
  @spec init_head?(Macro.t()) :: boolean()
  def init_head?({:when, _, [inner, _guard]}), do: init_head?(inner)
  def init_head?({:init, _, [_arg]}), do: true
  def init_head?(_), do: false

  @doc """
  Runs `scan` on the `do` body of every `def` / `defp` clause whose
  function name is in `names`, inside every module in `ast` that has a
  `use GenServer` or `use GenStage` statement. Arity is not checked.

  Within one module, the issues of an earlier clause go ahead of a
  later clause's.
  """
  @spec scan_callbacks(Macro.t(), [atom()], scan()) :: [Issue.t()]
  def scan_callbacks(ast, names, scan) do
    scan_process_modules(ast, fn module_body ->
      module_body
      |> callback_bodies(names)
      |> Enum.flat_map(scan)
    end)
  end

  defp callback_bodies(module_body, names) do
    {_ast, bodies} =
      Macro.prewalk(module_body, [], fn
        {kind, _meta, [head, [{:do, body}]]} = node, acc when kind in [:def, :defp] ->
          if def_name(head) in names, do: {node, [body | acc]}, else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(bodies)
  end

  defp def_name({:when, _, [{name, _, _args}, _guard]}) when is_atom(name), do: name
  defp def_name({name, _, _args}) when is_atom(name), do: name
  defp def_name(_head), do: nil

  @doc """
  Runs `scan` on the body of every module in `ast` that has a
  `use GenServer` or `use GenStage` statement.
  """
  @spec scan_process_modules(Macro.t(), scan()) :: [Issue.t()]
  def scan_process_modules(ast, scan), do: scan_modules(ast, @process_owners, scan)

  @doc """
  Runs `scan` on the body of every module in `ast` that has a
  `use GenServer` statement. A `use GenStage` module is not scanned.
  """
  @spec scan_genserver_modules(Macro.t(), scan()) :: [Issue.t()]
  def scan_genserver_modules(ast, scan), do: scan_modules(ast, [:GenServer], scan)

  @doc """
  Runs `scan` on the body of every `init/1` definition in `ast`,
  public or private, in any module.
  """
  @spec scan_init_defs(Macro.t(), scan()) :: [Issue.t()]
  def scan_init_defs(ast, scan) do
    scan_bodies(ast, scan, fn
      {kind, _meta, [head, [{:do, body}]]} when kind in [:def, :defp] ->
        if init_head?(head), do: {:ok, body}, else: :skip

      _ ->
        :skip
    end)
  end

  defp scan_modules(ast, behaviours, scan) do
    scan_bodies(ast, scan, fn
      {:defmodule, _meta, [_alias, [{:do, body}]]} ->
        if uses?(body, behaviours), do: {:ok, body}, else: :skip

      _ ->
        :skip
    end)
  end

  # `select` picks the nodes to scan and returns their bodies. Issues of
  # a later node go ahead of an earlier node's, so `Enum.uniq_by/2`
  # keeps the later node's issue for a shared line.
  defp scan_bodies(ast, scan, select) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn node, acc ->
        case select.(node) do
          {:ok, body} -> {node, scan.(body) ++ acc}
          :skip -> {node, acc}
        end
      end)

    issues
    |> Enum.uniq_by(& &1.meta.line)
    |> Enum.sort_by(& &1.meta.line)
  end

  defp uses?(module_body, behaviours) do
    module_body
    |> statements()
    |> Enum.any?(&use_of?(&1, behaviours))
  end

  defp statements({:__block__, _, list}) when is_list(list), do: list
  defp statements(single), do: [single]

  defp use_of?({:use, _, [{:__aliases__, _, [mod]} | _]}, behaviours), do: mod in behaviours
  defp use_of?(_, _), do: false
end
