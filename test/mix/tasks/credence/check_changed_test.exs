defmodule Mix.Tasks.Credence.Check.ChangedTest do
  # async: false — the task reads source files and runs git relative to
  # the process-global working directory, which each test moves into a
  # throwaway repository.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO, only: [capture_io: 2, with_io: 1]

  alias CredenceRules.TestSupport.GitRepo
  alias Mix.Tasks.Credence.Check

  @moduletag :tmp_dir

  defp module_source(name, calls) do
    functions =
      Enum.map_join(calls, "\n", fn fun ->
        """
          @doc "Converts external input to an atom."
          @spec #{fun}(String.t()) :: atom()
          def #{fun}(value), do: String.to_atom(value)
        """
      end)

    """
    defmodule #{name} do
      @moduledoc "Fixture module."

    #{functions}end
    """
  end

  # Base commit: four modules, each with a `String.to_atom/1` finding on
  # line 6. Working tree: one edited, one renamed untouched, one deleted,
  # one left alone, one untracked.
  defp build_repo(dir) do
    GitRepo.init(dir)
    GitRepo.write(dir, "lib/legacy.ex", module_source("Fixture.Legacy", ["convert"]))
    GitRepo.write(dir, "lib/edited.ex", module_source("Fixture.Edited", ["convert"]))
    GitRepo.write(dir, "lib/before_rename.ex", module_source("Fixture.Renamed", ["convert"]))
    GitRepo.write(dir, "lib/gone.ex", module_source("Fixture.Gone", ["convert"]))
    GitRepo.commit_all(dir, "base")
    GitRepo.mark_origin_main(dir)

    GitRepo.write(dir, "lib/edited.ex", module_source("Fixture.Edited", ["convert", "convert_again"]))
    GitRepo.git!(dir, ["mv", "lib/before_rename.ex", "lib/after_rename.ex"])
    GitRepo.git!(dir, ["rm", "--quiet", "lib/gone.ex"])
    GitRepo.write(dir, "lib/fresh.ex", module_source("Fixture.Fresh", ["convert"]))
    dir
  end

  # Runs the task inside `dir`. Returns `{stdout, exit}` where `exit` is
  # `:ok` or the exit reason.
  defp run_check(dir, argv) do
    File.cd!(dir, fn ->
      {result, stdout} =
        with_io(fn ->
          capture_io(:stderr, fn ->
            send(self(), {:exit, catch_exit_reason(fn -> Check.run(argv) end)})
          end)

          receive do
            {:exit, reason} -> reason
          end
        end)

      {stdout, result}
    end)
  end

  defp catch_exit_reason(fun) do
    fun.()
    :ok
  catch
    :exit, reason -> reason
  end

  defp cycle_module(name, callee) do
    """
    defmodule #{name} do
      @moduledoc "Fixture module."

      @doc "Calls into another module."
      @spec call(term()) :: term()
      def call(value), do: #{callee}.call(value)
    end
    """
  end

  defp findings(json, rule) do
    for {path, entries} <- json["findings_by_file"],
        %{"rule" => ^rule, "line" => line} <- entries,
        do: {path, line}
  end

  describe "--changed" do
    test "reports findings on changed lines only", %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)

      {stdout, :ok} = run_check(tmp_dir, ["--changed", "--paths", "lib", "--format", "ai"])
      json = Jason.decode!(stdout)

      assert json |> findings("string_to_atom_unsafe") |> Enum.sort() ==
               [{"lib/edited.ex", 10}, {"lib/fresh.ex", 6}]

      assert %{"base" => "origin/main", "files" => 2, "merge_base" => merge_base} = json["changed"]
      assert merge_base == GitRepo.git!(tmp_dir, ["rev-parse", "HEAD"])
      assert json["files"] == 2
    end

    test "a whole-project run reports the unchanged findings too", %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)

      {stdout, :ok} = run_check(tmp_dir, ["--paths", "lib", "--format", "ai"])
      json = Jason.decode!(stdout)

      assert json |> findings("string_to_atom_unsafe") |> Enum.sort() == [
               {"lib/after_rename.ex", 6},
               {"lib/edited.ex", 6},
               {"lib/edited.ex", 10},
               {"lib/fresh.ex", 6},
               {"lib/legacy.ex", 6}
             ]

      assert json["changed"] == nil
    end

    test "--base selects the comparison point", %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)
      GitRepo.commit_all(tmp_dir, "branch work")
      GitRepo.write(tmp_dir, "lib/legacy.ex", module_source("Fixture.Legacy", ["convert", "convert_more"]))

      {stdout, :ok} =
        run_check(tmp_dir, ["--changed", "--base", "HEAD", "--paths", "lib", "--format", "ai"])

      json = Jason.decode!(stdout)

      assert findings(json, "string_to_atom_unsafe") == [{"lib/legacy.ex", 10}]
      assert json["changed"]["base"] == "HEAD"
    end

    test "--paths limits the changed files that are scanned", %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)
      GitRepo.write(tmp_dir, "scripts/tool.ex", module_source("Fixture.Tool", ["convert"]))

      {stdout, :ok} = run_check(tmp_dir, ["--changed", "--paths", "scripts", "--format", "ai"])

      assert stdout |> Jason.decode!() |> findings("string_to_atom_unsafe") == [{"scripts/tool.ex", 6}]
    end

    test "the text and github formats label the scope", %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)

      {text, :ok} = run_check(tmp_dir, ["--changed", "--paths", "lib"])
      assert text =~ "Changed-code scope"
      assert text =~ "lines changed vs origin/main"
      assert text =~ "not the whole project"
      refute text =~ "lib/legacy.ex"

      {github, :ok} = run_check(tmp_dir, ["--changed", "--paths", "lib", "--format", "github"])
      assert github =~ "::notice::Changed-code scope"
      assert github =~ "file=lib/edited.ex,line=10,"
      refute github =~ "file=lib/legacy.ex"

      {whole, :ok} = run_check(tmp_dir, ["--paths", "lib"])
      refute whole =~ "Changed-code scope"
    end

    test "--strict gates on changed findings and passes when only unchanged code has them",
         %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)
      # The fixture's rule is rated medium confidence.
      strict = ["--paths", "lib", "--strict", "--strict-min-confidence", "medium"]

      assert {_stdout, {:shutdown, 1}} = run_check(tmp_dir, ["--changed" | strict])

      GitRepo.commit_all(tmp_dir, "branch work")

      assert {_stdout, {:shutdown, 1}} = run_check(tmp_dir, strict)

      assert {_stdout, :ok} = run_check(tmp_dir, ["--changed", "--base", "HEAD" | strict])
    end

    test "--baseline splits the changed findings into new and baselined", %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)
      baseline = Path.join(tmp_dir, "baseline.json")
      {_stdout, :ok} = run_check(tmp_dir, ["--paths", "lib", "--update-baseline", baseline])

      argv =
        ["--changed", "--paths", "lib", "--baseline", baseline, "--format", "ai", "--strict"] ++
          ["--strict-min-confidence", "medium"]

      {stdout, :ok} = run_check(tmp_dir, argv)
      json = Jason.decode!(stdout)

      assert %{"status" => "loaded", "new" => 0} = json["baseline"]

      assert json |> findings("string_to_atom_unsafe") |> Enum.sort() == [
               {"lib/edited.ex", 10},
               {"lib/fresh.ex", 6}
             ]

      GitRepo.write(tmp_dir, "lib/another.ex", module_source("Fixture.Another", ["convert"]))

      assert {_stdout, {:shutdown, 1}} = run_check(tmp_dir, argv)
    end
  end

  describe "--changed cross-file findings" do
    test "reports a cycle that a changed file closes with an unchanged one", %{tmp_dir: tmp_dir} do
      GitRepo.init(tmp_dir)
      GitRepo.write(tmp_dir, "lib/first.ex", cycle_module("Fixture.First", "Fixture.Second"))
      GitRepo.write(tmp_dir, "lib/second.ex", cycle_module("Fixture.Second", "String"))
      GitRepo.commit_all(tmp_dir, "base")
      GitRepo.mark_origin_main(tmp_dir)
      GitRepo.write(tmp_dir, "lib/second.ex", cycle_module("Fixture.Second", "Fixture.First"))

      {stdout, :ok} = run_check(tmp_dir, ["--changed", "--paths", "lib", "--format", "ai"])

      assert [{"lib/first.ex", _line}] =
               stdout |> Jason.decode!() |> findings("circular_module_dependency")
    end
  end

  describe "--changed graph-metric findings" do
    defp hub_module_source do
      """
      defmodule Fixture.Hub do
        @moduledoc "Fixture module."

        @doc "Returns its argument after a few steps."
        @spec call(term()) :: term()
        def call(value) do
          first = {:first, value}
          second = {:second, first}
          third = {:third, second}
          fourth = {:fourth, third}
          fifth = {:fifth, fourth}
          {:done, fifth}
        end
      end
      """
    end

    defp with_hub_threshold(fun) do
      previous = Application.get_env(:credence_rules, :rule_opts)

      Application.put_env(:credence_rules, :rule_opts, %{
        hub_module: [max_fan_in: 2, max_vocab_loc: 0, max_leaf_fan_out: -1]
      })

      try do
        fun.()
      after
        if previous,
          do: Application.put_env(:credence_rules, :rule_opts, previous),
          else: Application.delete_env(:credence_rules, :rule_opts)
      end
    end

    test "reports a hub that a new dependent pushes over the threshold", %{tmp_dir: tmp_dir} do
      GitRepo.init(tmp_dir)
      GitRepo.write(tmp_dir, "lib/hub.ex", hub_module_source())
      GitRepo.write(tmp_dir, "lib/one.ex", cycle_module("Fixture.One", "Fixture.Hub"))
      GitRepo.commit_all(tmp_dir, "base")
      GitRepo.mark_origin_main(tmp_dir)
      GitRepo.write(tmp_dir, "lib/two.ex", cycle_module("Fixture.Two", "Fixture.Hub"))

      with_hub_threshold(fn ->
        {stdout, :ok} = run_check(tmp_dir, ["--changed", "--paths", "lib", "--format", "ai"])
        assert [{"lib/hub.ex", _line}] = stdout |> Jason.decode!() |> findings("hub_module")
      end)
    end

    test "counts a dependent deleted on the branch toward the base", %{tmp_dir: tmp_dir} do
      GitRepo.init(tmp_dir)
      GitRepo.write(tmp_dir, "lib/hub.ex", hub_module_source())
      GitRepo.write(tmp_dir, "lib/one.ex", cycle_module("Fixture.One", "Fixture.Hub"))
      GitRepo.write(tmp_dir, "lib/two.ex", cycle_module("Fixture.Two", "Fixture.Hub"))
      GitRepo.commit_all(tmp_dir, "base")
      GitRepo.mark_origin_main(tmp_dir)
      GitRepo.git!(tmp_dir, ["rm", "--quiet", "lib/two.ex"])
      GitRepo.write(tmp_dir, "lib/three.ex", cycle_module("Fixture.Three", "Fixture.Hub"))

      with_hub_threshold(fn ->
        {stdout, :ok} = run_check(tmp_dir, ["--changed", "--paths", "lib", "--format", "ai"])
        assert [] = stdout |> Jason.decode!() |> findings("hub_module")
      end)
    end

    test "leaves out a hub that was already over the threshold at the base", %{tmp_dir: tmp_dir} do
      GitRepo.init(tmp_dir)
      GitRepo.write(tmp_dir, "lib/hub.ex", hub_module_source())
      GitRepo.write(tmp_dir, "lib/one.ex", cycle_module("Fixture.One", "Fixture.Hub"))
      GitRepo.write(tmp_dir, "lib/two.ex", cycle_module("Fixture.Two", "Fixture.Hub"))
      GitRepo.commit_all(tmp_dir, "base")
      GitRepo.mark_origin_main(tmp_dir)
      GitRepo.write(tmp_dir, "lib/three.ex", cycle_module("Fixture.Three", "Fixture.Hub"))

      with_hub_threshold(fn ->
        {stdout, :ok} = run_check(tmp_dir, ["--changed", "--paths", "lib", "--format", "ai"])
        assert [] = stdout |> Jason.decode!() |> findings("hub_module")
      end)
    end
  end

  describe "--changed suppression ratchet" do
    defp add_suppression(dir) do
      GitRepo.commit_all(dir, "branch work")

      GitRepo.write(dir, "lib/legacy.ex", """
      defmodule Fixture.Legacy do
        @moduledoc "Fixture module."

        @doc "Converts external input to an atom."
        @spec convert(String.t()) :: atom()
        # credence:string_to_atom_unsafe — input is a compile-time constant
        def convert(value), do: String.to_atom(value)
      end
      """)
    end

    test "reports an added directive as a low-severity finding outside the strict gate",
         %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)
      add_suppression(tmp_dir)

      argv = ["--changed", "--base", "HEAD", "--paths", "lib", "--strict", "--format", "ai"]
      {stdout, :ok} = run_check(tmp_dir, argv)
      json = Jason.decode!(stdout)

      assert [%{"rule" => "credence_suppression_added", "line" => 6, "severity" => "low"} = finding] =
               json["findings_by_file"]["lib/legacy.ex"]

      assert finding["detail"] =~ "`# credence:string_to_atom_unsafe`"
      assert finding["detail"] =~ "input is a compile-time constant"
    end

    test "--strict-suppressions puts added directives in the strict gate", %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)
      add_suppression(tmp_dir)

      argv = ["--changed", "--base", "HEAD", "--paths", "lib", "--strict", "--strict-suppressions"]
      assert {stdout, {:shutdown, 1}} = run_check(tmp_dir, argv ++ ["--format", "ai"])

      assert [%{"rule" => "credence_suppression_added", "severity" => "high"}] =
               Jason.decode!(stdout)["findings_by_file"]["lib/legacy.ex"]
    end

    test "leaves directives present at the base unreported", %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)
      add_suppression(tmp_dir)
      GitRepo.commit_all(tmp_dir, "suppress")
      GitRepo.write(tmp_dir, "lib/extra.ex", module_source("Fixture.Extra", []))

      {stdout, :ok} = run_check(tmp_dir, ["--changed", "--base", "HEAD", "--paths", "lib", "--format", "ai"])

      assert stdout |> Jason.decode!() |> findings("credence_suppression_added") == []
    end
  end

  describe "--changed argument errors" do
    test "raises outside changed mode for the flags that depend on it", %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)

      assert_raise Mix.Error, "--base requires --changed", fn ->
        run_check(tmp_dir, ["--base", "main"])
      end

      assert_raise Mix.Error, "--strict-suppressions requires --changed", fn ->
        run_check(tmp_dir, ["--strict-suppressions"])
      end
    end

    test "raises when --paths reaches outside the current directory", %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)
      File.mkdir_p!(Path.join(tmp_dir, "lib/nested"))

      assert_raise Mix.Error, ~r/covers files under the current directory only/, fn ->
        run_check(Path.join(tmp_dir, "lib/nested"), ["--changed", "--paths", ".."])
      end
    end

    test "raises when combined with --update-baseline", %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)

      assert_raise Mix.Error, ~r/--changed cannot be combined with --update-baseline/, fn ->
        run_check(tmp_dir, ["--changed", "--update-baseline"])
      end

      refute File.exists?(Path.join(tmp_dir, "credence-baseline.json"))
    end

    test "raises on an unknown base ref", %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)

      assert_raise Mix.Error, ~r/unknown --base "no-such-ref"/, fn ->
        run_check(tmp_dir, ["--changed", "--base", "no-such-ref"])
      end
    end

    test "raises on an option-shaped base ref", %{tmp_dir: tmp_dir} do
      build_repo(tmp_dir)

      assert_raise Mix.Error, ~r/invalid --base "-x"/, fn ->
        run_check(tmp_dir, ["--changed", "--base=-x"])
      end
    end

    test "raises when no default base can be determined", %{tmp_dir: tmp_dir} do
      GitRepo.init(tmp_dir)
      GitRepo.write(tmp_dir, "lib/a.ex", module_source("Fixture.A", []))
      GitRepo.commit_all(tmp_dir, "base")

      assert_raise Mix.Error, ~r/could not determine a default base.*--base <ref>/, fn ->
        run_check(tmp_dir, ["--changed"])
      end
    end
  end
end
