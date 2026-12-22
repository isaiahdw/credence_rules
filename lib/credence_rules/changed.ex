defmodule CredenceRules.Changed do
  @moduledoc """
  The set of lines that differ from a git base, and the filters that
  narrow findings to it. Backs `mix credence.check --changed`.

  The comparison runs from the merge base of the base ref and `HEAD` to
  the working tree, so it covers commits on the branch plus staged and
  unstaged edits.

  ## What counts as changed

  | File | Changed lines |
  |---|---|
  | modified | the lines its hunks add or modify |
  | new (committed, staged or untracked) | every line |
  | renamed, with edits | the lines its hunks add or modify |
  | renamed, without edits | none — the file is not changed |
  | only lost lines | none, but the file is changed |
  | deleted | not present |

  ## Which findings are kept

  - `keep_per_file/2` — a finding with a line is kept when that line is
    changed; a finding without a line is kept when its file is changed.
  - `keep_cross_file/2` — a finding is kept when any file it involves
    is changed, whatever its line: the file it attaches to, or one
    listed in its `meta.files` or `meta.involved_files`. A duplicate or
    cycle that a change creates is reported even when the finding
    attaches to an unchanged file. A `doc_false_on_public_function` or
    `string_to_atom_unsafe` finding names one line, so it is kept when
    its line is changed.
    `:cross_file_rule_crashed` is always kept.

  The task also reports a `hub_module` or `module_instability` finding
  on an unchanged file when the files as they were at the merge base
  (`base_source/3`) do not produce it.
  """

  alias CredenceRules.Changed.{Diff, Git}

  # Cross-file rules whose finding sits on the one line it is about.
  @line_scoped_rules [:doc_false_on_public_function, :string_to_atom_unsafe]

  @enforce_keys [:base, :merge_base, :files]
  defstruct [:base, :merge_base, :files, deleted: []]

  @type lines :: :all | [Range.t()]
  @type t :: %__MODULE__{
          base: String.t(),
          merge_base: String.t(),
          files: %{String.t() => %{lines: lines(), from: String.t() | nil}},
          deleted: [String.t()]
        }

  @doc """
  Build the changed set against `base` (`nil` selects the default base,
  see `CredenceRules.Changed.Git.resolve_base/2`).

  Options: `:git` — module implementing `CredenceRules.Changed.Git`
  (default: that module); `:cd` — directory to run git in.
  """
  @spec load(String.t() | nil, keyword()) :: {:ok, t()} | {:error, String.t()}
  def load(base, opts \\ []) do
    {git, git_opts} = Keyword.pop(opts, :git, Git)

    with {:ok, %{ref: ref, merge_base: merge_base}} <- git.resolve_base(base, git_opts),
         {:ok, diff} <- git.diff(merge_base, git_opts),
         {:ok, untracked} <- git.untracked(git_opts) do
      {:ok, %{new(ref, merge_base, Diff.parse(diff), untracked) | deleted: Diff.deleted(diff)}}
    end
  end

  @doc "Assemble a changed set from a parsed diff and a list of untracked paths."
  @spec new(String.t(), String.t(), Diff.t(), [String.t()]) :: t()
  def new(base, merge_base, diff, untracked \\ []) do
    files = Enum.reduce(untracked, diff, &Map.put(&2, &1, %{lines: :all, from: nil}))
    %__MODULE__{base: base, merge_base: merge_base, files: files}
  end

  @doc "True when `path` has any change."
  @spec file_changed?(t(), String.t() | nil) :: boolean()
  def file_changed?(%__MODULE__{files: files}, path) when is_binary(path),
    do: Map.has_key?(files, key(path))

  def file_changed?(%__MODULE__{}, _path), do: false

  @doc "True when `line` of `path` is added or modified."
  @spec line_changed?(t(), String.t() | nil, term()) :: boolean()
  def line_changed?(%__MODULE__{files: files}, path, line) when is_binary(path) and is_integer(line) do
    case Map.get(files, key(path)) do
      nil -> false
      %{lines: :all} -> true
      %{lines: ranges} -> Enum.any?(ranges, &(line in &1))
    end
  end

  def line_changed?(%__MODULE__{}, _path, _line), do: false

  @doc "The subset of `paths` that have any change."
  @spec changed_paths(t(), [String.t()]) :: [String.t()]
  def changed_paths(%__MODULE__{} = changed, paths), do: Enum.filter(paths, &file_changed?(changed, &1))

  @doc "The path `path` had at the merge base: its rename source, or itself."
  @spec previous_path(t(), String.t()) :: String.t()
  def previous_path(%__MODULE__{files: files}, path) do
    case Map.get(files, key(path)) do
      %{from: from} when is_binary(from) -> from
      _ -> key(path)
    end
  end

  @doc """
  The content `path` had at the merge base, or `:error` when the file
  did not exist there. Options as in `load/2`.
  """
  @spec base_source(t(), String.t(), keyword()) :: {:ok, String.t()} | :error
  def base_source(%__MODULE__{merge_base: merge_base} = changed, path, opts \\ []) do
    {git, git_opts} = Keyword.pop(opts, :git, Git)
    git.show(merge_base, previous_path(changed, path), git_opts)
  end

  @doc "Per-file findings (maps with `:path` and `:line`) that sit on changed code."
  @spec keep_per_file(t(), [map()]) :: [map()]
  def keep_per_file(%__MODULE__{} = changed, findings) do
    Enum.filter(findings, fn
      %{path: path, line: line} when is_integer(line) -> line_changed?(changed, path, line)
      finding -> file_changed?(changed, Map.get(finding, :path))
    end)
  end

  @doc "Cross-file findings that involve a changed file."
  @spec keep_cross_file(t(), [map()]) :: [map()]
  def keep_cross_file(%__MODULE__{} = changed, findings) do
    Enum.filter(findings, fn
      %{rule: :cross_file_rule_crashed} ->
        true

      %{rule: rule, path: path, line: line} when rule in @line_scoped_rules ->
        line_changed?(changed, path, line)

      finding ->
        finding |> involved_files() |> Enum.any?(&file_changed?(changed, &1))
    end)
  end

  defp involved_files(finding) do
    meta = Map.get(finding, :meta) || %{}

    [Map.get(finding, :path)] ++
      List.wrap(Map.get(meta, :files)) ++ List.wrap(Map.get(meta, :involved_files))
  end

  defp key(path), do: Path.relative_to_cwd(path)
end
