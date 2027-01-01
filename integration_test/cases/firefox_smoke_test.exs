defmodule SurfBoard.Integration.FirefoxSmokeTest do
  @moduledoc """
  Smoke test for the Firefox driver against the surf_board public API.
  Not exhaustive; see firefox_test.exs for what's particular to it.
  """
  use SurfBoard.Integration.SessionCase, async: false

  @moduletag driver: :firefox
  @moduletag :firefox

  test "visit + current_url + page_title", %{session: session} do
    visit(session, "/index.html")

    assert current_url(session) =~ "/index.html"
    assert page_title(session) == "SurfBoard Fixture"
  end

  test "find + click", %{session: session} do
    visit(session, "/index.html")

    assert text(session, Query.css("#result")) == "not clicked"
    click(session, Query.css("#the-button"))
    assert text(session, Query.css("#result")) == "clicked"
  end

  test "execute_script", %{session: session} do
    visit(session, "/index.html")

    execute_script(session, "return 1 + 1;", fn result ->
      assert result == 2
    end)
  end
end
