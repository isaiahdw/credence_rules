defmodule Mix.Tasks.Credence.UsageRules do
  @shortdoc "Writes usage-rules.md from the rule catalog"

  @moduledoc """
  Writes `usage-rules.md`, the catalog as instructions for a coding
  agent (see `CredenceRules.UsageRules`).

      mix credence.usage_rules           # write the file
      mix credence.usage_rules --check   # exit 1 when the file is stale

  Run it after adding a rule or changing the first sentence of a rule's
  moduledoc.
  """

  use Mix.Task

  alias CredenceRules.UsageRules

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: [check: :boolean])
    Mix.Task.run("compile")

    rendered = UsageRules.render()
    path = UsageRules.path()

    cond do
      File.read(path) == {:ok, rendered} ->
        Mix.shell().info("#{path} is up to date")

      Keyword.get(opts, :check, false) ->
        Mix.raise("#{path} is stale — run `mix credence.usage_rules`")

      true ->
        File.write!(path, rendered)
        Mix.shell().info("wrote #{path}")
    end
  end
end
