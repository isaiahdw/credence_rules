defmodule CredenceRules.TestSupport.GitRepo do
  @moduledoc "Builds throwaway git repositories for tests."

  # Identity and signing are fixed per command so the host's git
  # configuration cannot change or block a commit.
  @config ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"]

  @doc "Initialise a repository at `dir` with `main` as its branch."
  def init(dir) do
    git!(dir, ["init", "--quiet", "--initial-branch=main"])
    dir
  end

  @doc "Write `content` to `path` inside `dir`, creating parent directories."
  def write(dir, path, content) do
    full = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, content)
    full
  end

  @doc "Stage every change and commit it."
  def commit_all(dir, message \\ "commit") do
    git!(dir, ["add", "--all"])
    git!(dir, ["commit", "--quiet", "--message", message])
  end

  @doc "Point `origin/main` at the current `HEAD`, as a fetch would."
  def mark_origin_main(dir), do: git!(dir, ["update-ref", "refs/remotes/origin/main", "HEAD"])

  @doc "Run git in `dir`, returning trimmed output and raising on a non-zero exit."
  def git!(dir, args) do
    case System.cmd("git", @config ++ args, cd: dir, stderr_to_stdout: true) do
      {output, 0} -> String.trim(output)
      {output, status} -> raise RuntimeError, "git #{Enum.join(args, " ")} exited #{status}: #{output}"
    end
  end
end
