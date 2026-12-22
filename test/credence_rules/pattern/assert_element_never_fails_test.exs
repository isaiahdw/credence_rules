defmodule CredenceRules.Pattern.AssertElementNeverFailsTest do
  use ExUnit.Case, async: true

  alias CredenceRules.Pattern.AssertElementNeverFails
  alias CredenceRules.TestSupport.AnalyserFindings

  defp analyze(source) do
    source |> Code.string_to_quoted!() |> AssertElementNeverFails.check([])
  end

  defp lines(source), do: source |> analyze() |> Enum.map(& &1.meta.line)

  describe "check/2 — flagged" do
    test "flags `assert element(view, selector)`" do
      source = ~S"""
      test "shows the save button", %{conn: conn} do
        {:ok, view, _html} = live(conn, "/posts/new")
        assert element(view, "#save-button")
      end
      """

      assert [issue] = analyze(source)
      assert issue.rule == :assert_element_never_fails
      assert issue.meta.line == 3
      assert issue.message =~ "`assert element(...)` always passes"
      assert issue.message =~ "has_element?"
    end

    test "flags the piped spelling" do
      source = ~S"""
      assert view |> element("#save-button")
      assert view |> element("#save-button", "Save")
      """

      assert lines(source) == [1, 2]
    end

    test "flags `refute`, which always fails" do
      assert [issue] = analyze(~S|refute element(view, ".error")|)
      assert issue.message =~ "`refute element(...)` always fails"
    end

    test "flags form/2,3, file_input/3,4 and live_children/1" do
      source = ~S"""
      assert form(view, "#user-form")
      assert form(view, "#user-form", user: %{name: "Ada"})
      assert file_input(view, "#upload-form", :avatar)
      assert file_input(view, "#upload-form", :avatar, [%{name: "a.png"}])
      assert live_children(view)
      """

      assert lines(source) == [1, 2, 3, 4, 5]
    end

    test "names the truthy empty list for live_children/1" do
      assert [issue] = analyze("assert live_children(view)")
      assert issue.message =~ "truthy even when empty"
    end

    test "flags the qualified call and an assertion with a message" do
      source = ~S"""
      assert Phoenix.LiveViewTest.element(view, "#save-button")
      assert element(view, "#save-button"), "expected a save button"
      """

      assert lines(source) == [1, 2]
    end

    test "fires through the mix task's analyser" do
      source = ~S"""
      defmodule MyAppWeb.PostLiveTest do
        use MyAppWeb.ConnCase

        import Phoenix.LiveViewTest

        test "shows the save button", %{conn: conn} do
          {:ok, view, _html} = live(conn, "/posts/new")
          assert view |> element("#save-button")
        end
      end
      """

      assert [%{line: 8, severity: :high, confidence: :high}] =
               AnalyserFindings.for_rule(source, :assert_element_never_fails,
                 source_path: "test/my_app_web/live/post_live_test.exs"
               )
    end
  end

  describe "check/2 — not flagged" do
    test "ignores has_element?" do
      source = ~S"""
      assert has_element?(view, "#save-button")
      assert has_element?(view, "#save-button", "Save")
      assert view |> element("#save-button") |> has_element?()
      refute has_element?(view, ".error")
      """

      assert analyze(source) == []
    end

    test "ignores a rendered element" do
      source = ~S"""
      assert render(element(view, "#save-button")) =~ "Save"
      assert element(view, "#save-button") |> render() =~ "Save"
      assert view |> element("#save-button") |> render() =~ "Save"
      assert view |> form("#user-form", user: attrs) |> render_submit() =~ "Saved"
      """

      assert analyze(source) == []
    end

    test "ignores a pattern match on the result" do
      source = ~S"""
      assert [_child] = live_children(view)
      assert %Phoenix.LiveViewTest.Element{selector: "#save"} = element(view, "#save")
      assert length(live_children(view)) == 2
      """

      assert analyze(source) == []
    end

    test "ignores calls of another arity" do
      source = ~S"""
      assert element(:hydrogen)
      assert form()
      assert live_children(view, :all)
      """

      assert analyze(source) == []
    end

    test "ignores a file that defines its own helper of that name" do
      source = ~S"""
      defmodule PeriodicTableTest do
        use ExUnit.Case

        test "finds an element by symbol" do
          assert element(table(), "He")
        end

        defp element(table, symbol) when is_binary(symbol), do: Map.get(table, symbol)
        defp table, do: %{"He" => :helium}
      end
      """

      assert analyze(source) == []
    end

    test "ignores an unasserted query" do
      source = ~S"""
      view |> element("#save-button") |> render_click()
      button = element(view, "#save-button")
      """

      assert analyze(source) == []
    end
  end
end
