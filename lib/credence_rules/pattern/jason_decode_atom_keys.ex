defmodule CredenceRules.Pattern.JasonDecodeAtomKeys do
  @moduledoc """
  Safety rule: a JSON decoder must not turn every object key into a new
  atom.

  Atoms are never garbage collected and the atom table has a fixed size
  (1,048,576 entries by default). `keys: :atoms` creates an atom for each
  distinct key in the document, so input an attacker controls fills the
  table and takes the node down.

  ## Bad

      Jason.decode!(body, keys: :atoms)

      body |> Poison.decode(keys: :atoms)

      :jsx.decode(body, labels: :atom)

  ## Good

      Jason.decode!(body)

      Jason.decode!(body, keys: :atoms!)

  ## Detection

  A call to one of these functions, nested or piped, whose options are
  a literal keyword list holding the listed pair:

  | Call | Option |
  |------|--------|
  | `Jason.decode/2`, `Jason.decode!/2` | `keys: :atoms` |
  | `Poison.decode/2`, `Poison.decode!/2` | `keys: :atoms` |
  | `:jsx.decode/2` | `labels: :atom` |
  | `:jsone.decode/2` | `keys: :atom` |

  ## Not flagged

  - `keys: :atoms!`, `labels: :existing_atom` and the other options that
    only reuse atoms the node already has.
  - Options passed as a variable or built by a call.
  - A `keys:` function such as `&String.to_existing_atom/1`.
  """

  use CredenceRules.Rule

  alias CredenceRules.AstMatch

  @severity :high
  @confidence :high

  @hint """
  Decode with string keys, or pass the existing-atom option
  (`keys: :atoms!` for Jason and Poison) so that an unknown key raises
  and no atom is created.
  """

  @carve_outs [
    "The document is a file shipped with the application, read at compile time or boot, and never comes from outside"
  ]

  @do_not "Do not pass the options through a variable or use `keys: &String.to_atom/1`: every key in the document still becomes a new atom."

  # Call label => {ExAST pattern, option that creates atoms}. ExAST also
  # matches the piped spelling of each call.
  @decoders %{
    "Jason.decode/2" => {"Jason.decode(_, opts)", {:keys, :atoms}},
    "Jason.decode!/2" => {"Jason.decode!(_, opts)", {:keys, :atoms}},
    "Poison.decode/2" => {"Poison.decode(_, opts)", {:keys, :atoms}},
    "Poison.decode!/2" => {"Poison.decode!(_, opts)", {:keys, :atoms}},
    ":jsx.decode/2" => {":jsx.decode(_, opts)", {:labels, :atom}},
    ":jsone.decode/2" => {":jsone.decode(_, opts)", {:keys, :atom}}
  }

  @patterns Map.new(@decoders, fn {label, {pattern, _option}} -> {label, pattern} end)

  @impl true
  def priority, do: 365

  @impl true
  def check(ast, _opts) do
    ast
    |> AstMatch.find_many(@patterns)
    |> Enum.filter(&creates_atoms?/1)
    |> Enum.sort_by(& &1.line)
    |> Enum.map(&build_issue/1)
  end

  defp creates_atoms?(%{pattern: label, captures: %{opts: opts}}) do
    {_pattern, option} = Map.fetch!(@decoders, label)
    is_list(opts) and option in opts
  end

  defp build_issue(%{pattern: label, line: line}) do
    {_pattern, {key, value}} = Map.fetch!(@decoders, label)

    %Issue{
      rule: :jason_decode_atom_keys,
      message:
        "`#{label}` with `#{key}: #{inspect(value)}` creates an atom for every key " <>
          "in the input. Atoms are never garbage collected, so untrusted input can " <>
          "exhaust the atom table. Decode to string keys or use the existing-atom " <>
          "option.",
      meta: %{line: line}
    }
  end
end
