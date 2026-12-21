defmodule CredenceRules.Pattern.AtomInterpolation do
  @moduledoc ~S"""
  Advisory rule: `:"prefix_#{value}"` mints a new atom for every
  distinct interpolated value.

  Atoms are never garbage-collected, so interpolating an *unbounded*
  source into an atom literal grows the atom table until the node
  dies. That's the same hazard `string_to_atom_unsafe` covers — but
  it needs different advice, because **there is no interpolation
  sugar for `binary_to_existing_atom`**. Rewriting `:"meta_#{key}"`
  as `:erlang.binary_to_existing_atom("meta_#{key}", :utf8)` is
  measurably worse to read, and wrong whenever the atom is
  legitimately new. The fix is to check where the interpolated values
  come from, not to swap the function.

  Most uses of this sugar are fine: process names derived from a
  supervision tree, keys iterated from a module attribute, test
  fixtures. It reports at `:low` so it reads as "confirm this source
  is bounded", not "this is a bug".

  ## Bad

      # `type` arrives off the wire — unbounded atom minting.
      def key(type), do: :"handler_#{type}"

  ## Good

      # Bounded by a compile-time list.
      @types [:read, :write]
      def key(type) when type in @types, do: :"handler_#{type}"

      # Or resolve against atoms that already exist.
      def key(type), do: String.to_existing_atom("handler_#{type}")

  ## Not flagged

  - **Compile-time atoms**: an interpolation in a module body outside
    any function (an attribute, a module-level `for`, the head of a
    generated `def`) or inside `unquote/1`. The set is fixed when the
    module compiles.
  - **Test files**: a file under a `test` directory, a `*_test.exs`
    file, or a module that uses `ExUnit.Case`.
  - **Scripts**: an `.exs` file outside `lib` (a release boot script).
    It runs once.
  - **Node names**: literal text containing `@`, as in
    `:"#{name}@#{host}"`. A node name has to be an atom.
  - **Bounded values**: every interpolated value is a variable that
    - a surrounding guard or condition tests with `in` (a `when` guard
      on the function head or on a `case` / `fn` clause, a `cond`
      clause, the `if` whose `do` block holds the atom, a `for`
      filter);
    - iterates a literal list, a `~w` sigil, a literal range or a
      module attribute, in a `for` generator or an `Enum` function;
    - is matched from an `Enum` or `List` call on such a collection
      earlier in the same block (`color = Enum.at(@colors, n)`); or
    - is a parameter of the enclosing `defp`, whose callers are in the
      same module.

  ## Relationship to `string_to_atom_unsafe`

  Elixir lowers `:"a_#{b}"` to `:erlang.binary_to_atom(<<…>>, :utf8)`,
  which is exactly the call `string_to_atom_unsafe` matches — the two
  are indistinguishable by function name alone. This module owns the
  discriminator (`interpolated_binary?/1`); `string_to_atom_unsafe`
  calls it and skips what it matches. Keeping one owner is what stops
  the two rules from drifting into double-reporting the same site, or
  both skipping it.
  """

  use CredenceRules.Rule

  alias CredenceRules.{AtomSource, TestPath}

  @severity :low
  @confidence :high

  @hint """
  Confirm the interpolated values come from a bounded set — a module
  attribute, a literal list, an `in` guard, or a value already
  validated against one. If the source is untrusted (params, wire
  payload, filenames), build the string first and resolve it with
  `String.to_existing_atom/1` against a known allowlist.
  """

  @carve_outs [
    "Process / supervision-tree names derived from a caller-supplied module name",
    "A value that a public function receives from callers that pass a fixed set of atoms",
    "A value validated against an allowlist in another function"
  ]

  @do_not "Do not swap to `String.to_atom/1`, `List.to_atom/1` or `Module.concat/2`: a new atom is still minted per distinct value."

  @impl true
  def priority, do: 200

  @impl true
  def check(ast, opts) do
    if TestPath.test_code?(ast, opts) or script?(opts) do
      []
    else
      for {{_callee, meta, [arg | _]}, context} <- AtomSource.sites(ast, &interpolated_atom?/1),
          not context.compile_time?,
          not String.contains?(AtomSource.literal_text(arg), "@"),
          not AtomSource.interpolates_only?(arg, internal_names(context)),
          do: build_issue(meta)
    end
  end

  defp interpolated_atom?({{:., _, [:erlang, :binary_to_atom]}, _meta, [arg | _]}),
    do: interpolated_binary?(arg)

  defp interpolated_atom?(_node), do: false

  defp script?(opts) do
    case Keyword.get(opts, :source_path) do
      path when is_binary(path) -> String.ends_with?(path, ".exs") and "lib" not in Path.split(path)
      _ -> false
    end
  end

  @doc """
  Returns the variables of an `AtomSource` context whose value comes
  from inside the module: the bounded ones, and the parameters of a
  private function.
  """
  @spec internal_names(AtomSource.context()) :: MapSet.t(atom())
  def internal_names(%{function: :defp} = context), do: MapSet.union(context.bounded, context.params)
  def internal_names(context), do: context.bounded

  @doc ~S"""
  True if `node` is the binary literal Elixir builds for an
  interpolated atom — `:"a_#{b}"` quotes its first argument as a
  `{:<<>>, _, segments}` whose interpolated segments carry
  `from_interpolation: true`.

  A hand-written `:erlang.binary_to_atom(var, :utf8)` never looks like
  this, which is what makes the two shapes separable.

  Used by `CredenceRules.CrossFile.StringToAtomUnsafe` to skip the
  sites this rule reports.

      iex> alias CredenceRules.Pattern.AtomInterpolation
      iex> {{:., _, _}, _, [arg | _]} = Code.string_to_quoted!(~S|:"a_#{b}"|)
      iex> AtomInterpolation.interpolated_binary?(arg)
      true

      iex> alias CredenceRules.Pattern.AtomInterpolation
      iex> AtomInterpolation.interpolated_binary?(Code.string_to_quoted!("var"))
      false
  """
  @spec interpolated_binary?(Macro.t()) :: boolean()
  def interpolated_binary?({:<<>>, _meta, segments}) when is_list(segments) do
    Enum.any?(segments, &interpolated_segment?/1)
  end

  def interpolated_binary?(_node), do: false

  # `"a_#{b}"` segments quote as
  # `{:"::", _, [{{:., _, [Kernel, :to_string]}, [from_interpolation: true, …], _}, _]}`.
  # Both parse paths (Code.string_to_quoted and Sourceror) carry the flag.
  defp interpolated_segment?({:"::", _meta, [{_call, meta, _args} | _]}) when is_list(meta),
    do: Keyword.get(meta, :from_interpolation, false)

  defp interpolated_segment?(_segment), do: false

  defp build_issue(meta) do
    %Issue{
      rule: :atom_interpolation,
      message:
        "`:\"…\#{}\"` mints a new atom per distinct value, and atoms are " <>
          "never garbage-collected. Confirm the interpolated values come " <>
          "from a bounded set (a module attribute, a literal list, an `in` " <>
          "guard). If the source is untrusted, resolve the string with " <>
          "`String.to_existing_atom/1` instead.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
