defmodule CredenceRules.UsageRulesTest do
  use ExUnit.Case, async: true

  alias CredenceRules.UsageRules

  test "lists every rule under a category heading with a one-sentence summary" do
    rendered = UsageRules.render()

    assert rendered =~ "## Safety\n"
    assert rendered =~ ~r/^- `string_to_atom_unsafe`: `String\.to_atom\/1` .+\.$/m
    assert rendered =~ "- `hub_module`: "

    for module <- CredenceRules.rules() ++ CredenceRules.cross_file_rules() do
      assert rendered =~ "- `#{CredenceRules.rule_atom(module)}`: "
    end
  end

  test "gives every rule a summary" do
    refute UsageRules.render() =~ ~r/^- `[a-z_]+`: $/m
  end

  test "the checked-in usage-rules.md matches the catalog" do
    assert File.read!(UsageRules.path()) == UsageRules.render(),
           "usage-rules.md is stale — run `mix credence.usage_rules`"
  end
end
