defmodule CredenceRules.ReadmeTest do
  use ExUnit.Case, async: true

  test "the README has a table row for every rule" do
    readme = File.read!("README.md")

    missing =
      for module <- CredenceRules.rules() ++ CredenceRules.cross_file_rules(),
          rule = CredenceRules.rule_atom(module),
          not String.contains?(readme, "\n| `#{rule}`"),
          do: rule

    assert missing == []
  end
end
