defmodule SurfBoard.Integration.LiveViewAwareTest do
  @moduledoc """
  Verifies the `live_view_aware` opt-in surgery end-to-end (see commit
  completing the JS-side gating of installLvHook/onPatchEnd). Doesn't
  require a real Phoenix/LiveView backend — the fixture page is just
  shaped like a LiveView page ([data-phx-session] present, plus a
  minimal window.liveSocket stand-in with domCallbacks for
  installLvHook to wrap). This checks the bootstrap's own
  detection/hook-install logic, not a real LiveView round-trip.

  window.__w.lvHooked (surf_board.js's W.lvHooked) is the ground truth:
  true once installLvHook() has run, false if detectReady() took the
  non-LV path instead.
  """
  use SurfBoard.Integration.SessionCase, async: false

  alias SurfBoard.LiveView.Aware

  @moduletag skip_test_session: true

  for driver <- [:chrome_cdp, :firefox] do
  @tag driver
  test "#{driver}: live_view_aware: false (default) never installs the onPatchEnd hook, even on a LiveView-shaped page" do
    {:ok, session} = start_test_session(unquote(driver))

    visit(session, "/fake_liveview.html")
    # Give detectReady()'s DOMContentLoaded/requestAnimationFrame loop a
    # moment to settle.
    Process.sleep(300)

    execute_script(session, "return window.__w && window.__w.lvHooked;", fn hooked ->
      assert hooked == false
    end)

    SurfBoard.end_session(session)
  end

  @tag driver
  test "#{driver}: live_view_aware: true installs the onPatchEnd hook on a LiveView-shaped page" do
    {:ok, session} = start_test_session(unquote(driver), live_view_aware: true)

    visit(session, "/fake_liveview.html")
    Process.sleep(300)

    execute_script(session, "return window.__w && window.__w.lvHooked;", fn hooked ->
      assert hooked == true
    end)

    SurfBoard.end_session(session)
  end

  @tag driver
  test "#{driver}: live_view_aware: true on a PLAIN (non-LiveView-shaped) page never installs the hook" do
    {:ok, session} = start_test_session(unquote(driver), live_view_aware: true)

    visit(session, "/index.html")
    Process.sleep(300)

    execute_script(session, "return window.__w && window.__w.lvHooked;", fn hooked ->
      assert hooked == false
    end)

    SurfBoard.end_session(session)
  end

  # Leaves the page 100ms from now, while the wait is under way.
  @leave "setTimeout(() => { location.href = '/index.html' }, 100); return null;"

  @tag driver
  test "#{driver}: await_patch and await_ack report a navigation" do
    {:ok, session} = start_test_session(unquote(driver))

    for wait <- [
          fn -> Aware.await_patch(session, 5_000) end,
          fn -> Aware.await_ack(session, 99, 5_000) end
        ] do
      visit_connected_liveview(session)
      assert Aware.prepare_patch(session) == :prepared
      execute_script(session, @leave)
      assert wait.() in [:page_navigated, {:ok, :page_navigated}]
    end

    SurfBoard.end_session(session)
  end

  @tag driver
  test "#{driver}: waits don't hang when the page navigates away" do
    {:ok, session} = start_test_session(unquote(driver))

    for wait <- [
          fn -> Aware.await_liveview_connected(session, timeout: 5_000) end,
          fn -> Aware.drain_patches(session, 5_000) end
        ] do
      visit_connected_liveview(session, _joined? = false)
      execute_script(session, @leave)
      {micros, _result} = :timer.tc(wait)
      assert micros < 2_000_000
    end

    SurfBoard.end_session(session)
  end

  @tag driver
  test "#{driver}: clicking a plain link waits for the new page, cross-site too" do
    {:ok, session} = start_test_session(unquote(driver), live_view_aware: true)

    # The fixture server's own host is localhost.
    for host <- ["localhost", "127.0.0.1"] do
      visit(session, "/index.html")

      execute_script(
        session,
        "document.getElementById('the-link').hostname = arguments[0]; return null;",
        [host]
      )

      click(session, Query.link("Other page"))
      assert page_title(session) == "Other Page"
      assert current_url(session) =~ host
    end

    SurfBoard.end_session(session)
  end
  end

  # The fixture has no LiveSocket view; this adds what the waits look at.
  defp visit_connected_liveview(session, joined? \\ true) do
    visit(session, "/fake_liveview.html")

    execute_script(
      session,
      "window.liveSocket.main = {ref: 1, lastAckRef: null, joinPending: arguments[0]}; return null;",
      [not joined?]
    )
  end
end
