defmodule Mix.Tasks.Credence.Check.CrashTest do
  # async: false — the task writes progress to the shared stderr device,
  # which other tests capture.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO, only: [capture_io: 2, with_io: 1]

  alias Mix.Tasks.Credence.Check

  @moduletag :tmp_dir

  test "a file that cannot be read becomes a finding and the run completes", %{tmp_dir: tmp_dir} do
    # A directory named like a source file is collected and fails to read.
    File.mkdir_p!(Path.join(tmp_dir, "unreadable.ex"))

    File.write!(Path.join(tmp_dir, "fine.ex"), """
    defmodule Fixture.Fine do
      @moduledoc "Fixture module."
    end
    """)

    {:ok, stdout} =
      with_io(fn ->
        capture_io(:stderr, fn -> Check.run(["--paths", tmp_dir, "--format", "ai"]) end)
        :ok
      end)

    json = Jason.decode!(stdout)

    assert json["files"] == 2

    assert [%{"rule" => "analyse_crashed"}] =
             for(
               {path, entries} <- json["findings_by_file"],
               path =~ "unreadable.ex",
               entry <- entries,
               do: entry
             )
  end
end
