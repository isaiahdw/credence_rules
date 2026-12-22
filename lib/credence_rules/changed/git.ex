defmodule CredenceRules.Changed.Git do
  @moduledoc """
  The git queries behind `mix credence.check --changed`.

  Every command runs through `System.cmd/3` with an argument list, so a
  ref or path is never interpreted by a shell. Each function takes a
  `:cd` option naming the directory to run in (default: the current
  working directory); paths in results are relative to that directory.

  The callbacks define the contract `CredenceRules.Changed` and
  `CredenceRules.Changed.SuppressionRatchet` depend on. Pass another
  implementation through their `:git` option to run them without a
  repository.
  """

  @type base :: %{ref: String.t(), merge_base: String.t()}

  @doc """
  Resolve the base to compare against.

  `ref` is the user-supplied ref, or `nil` to use the remote default
  branch: `origin/HEAD`, then `origin/main`, then `origin/master`.
  `:merge_base` is the commit sha of the merge base of that ref and
  `HEAD`.
  """
  @callback resolve_base(ref :: String.t() | nil, opts :: keyword()) ::
              {:ok, base()} | {:error, String.t()}

  @doc """
  Zero-context unified diff from `rev` to the working tree, with
  rename detection. Covers committed, staged and unstaged changes.
  """
  @callback diff(rev :: String.t(), opts :: keyword()) :: {:ok, String.t()} | {:error, String.t()}

  @doc "Untracked files that are not ignored."
  @callback untracked(opts :: keyword()) :: {:ok, [String.t()]} | {:error, String.t()}

  @doc "Contents of `path` at `rev`, or `:error` when the file does not exist there."
  @callback show(rev :: String.t(), path :: String.t(), opts :: keyword()) ::
              {:ok, String.t()} | :error

  @behaviour __MODULE__

  @default_candidates ["origin/main", "origin/master"]

  @impl true
  def resolve_base(ref, opts \\ []) do
    with :ok <- ensure_repository(opts),
         {:ok, ref} <- pick_ref(ref, opts),
         {:ok, sha} <- commit_sha(ref, opts),
         {:ok, merge_base} <- merge_base(ref, sha, opts) do
      {:ok, %{ref: ref, merge_base: merge_base}}
    end
  end

  @impl true
  def diff(rev, opts \\ []) do
    args = [
      "-c",
      "core.quotePath=false",
      "diff",
      "--no-color",
      "--no-ext-diff",
      "--unified=0",
      "--find-renames",
      "--relative",
      "--src-prefix=a/",
      "--dst-prefix=b/",
      rev,
      "--"
    ]

    case git(args, opts) do
      {output, 0} -> {:ok, output}
      {_output, status} -> {:error, "git diff against #{rev} failed (exit #{status})"}
    end
  end

  @impl true
  def untracked(opts \\ []) do
    case git(["ls-files", "--others", "--exclude-standard", "-z"], opts) do
      {output, 0} -> {:ok, String.split(output, <<0>>, trim: true)}
      {_output, status} -> {:error, "git ls-files failed (exit #{status})"}
    end
  end

  @impl true
  def show(rev, path, opts \\ []) do
    case git(["show", "#{rev}:./#{path}"], Keyword.put(opts, :quiet, true)) do
      {output, 0} -> {:ok, output}
      _ -> :error
    end
  end

  @doc """
  True when `ref` is safe to hand to git as a revision argument: non-empty,
  not shaped like an option, and free of whitespace and control characters.
  """
  @spec valid_ref?(term()) :: boolean()
  def valid_ref?(ref) when is_binary(ref),
    do: String.valid?(ref) and Regex.match?(~r/\A[^\s\x00-\x1f\x7f-][^\s\x00-\x1f\x7f]*\z/, ref)

  def valid_ref?(_ref), do: false

  defp ensure_repository(opts) do
    cond do
      is_nil(System.find_executable("git")) ->
        {:error, "--changed needs git, and no `git` executable is on PATH"}

      match?({_, 0}, git(["rev-parse", "--is-inside-work-tree"], quiet(opts))) ->
        :ok

      true ->
        {:error, "--changed needs a git repository, and #{dir(opts)} is not inside one"}
    end
  end

  defp pick_ref(nil, opts) do
    case remote_head(opts) || Enum.find(@default_candidates, &match?({:ok, _}, commit_sha(&1, opts))) do
      nil ->
        {:error,
         "--changed could not determine a default base: none of origin/HEAD, " <>
           "#{Enum.join(@default_candidates, ", ")} exists — pass --base <ref>"}

      ref ->
        {:ok, ref}
    end
  end

  defp pick_ref(ref, _opts) do
    if valid_ref?(ref),
      do: {:ok, ref},
      else: {:error, "invalid --base #{inspect(ref)} — expected a branch, tag or commit"}
  end

  defp remote_head(opts) do
    case git(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"], quiet(opts)) do
      {output, 0} -> output |> String.trim() |> usable_ref(opts)
      _ -> nil
    end
  end

  defp usable_ref(ref, opts) do
    if valid_ref?(ref) and match?({:ok, _}, commit_sha(ref, opts)), do: ref
  end

  defp commit_sha(ref, opts) do
    args = ["rev-parse", "--verify", "--quiet", "--end-of-options", ref <> "^{commit}"]

    case git(args, quiet(opts)) do
      {output, 0} -> {:ok, String.trim(output)}
      _ -> {:error, "unknown --base #{inspect(ref)} — git cannot resolve it to a commit"}
    end
  end

  defp merge_base(ref, sha, opts) do
    case git(["merge-base", sha, "HEAD"], quiet(opts)) do
      {output, 0} ->
        {:ok, String.trim(output)}

      _ ->
        {:error,
         "no merge base between #{ref} and HEAD — a shallow clone needs its history " <>
           "fetched (e.g. `fetch-depth: 0` in actions/checkout)"}
    end
  end

  defp quiet(opts), do: Keyword.put(opts, :quiet, true)

  defp dir(opts), do: Keyword.get_lazy(opts, :cd, &File.cwd!/0)

  # `:quiet` folds stderr into the captured output so git's own error
  # text stays off the terminal; without it stdout is captured alone,
  # which keeps warnings out of diff and file contents.
  defp git(args, opts) do
    System.cmd("git", args, cd: dir(opts), stderr_to_stdout: Keyword.get(opts, :quiet, false))
  end
end
