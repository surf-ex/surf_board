defmodule SurfBoard.Integration.SessionLifecycleTest do
  @moduledoc """
  Sessions must not outlive the process that owns them, whichever
  driver started them.
  """
  use SurfBoard.Integration.SessionCase, async: false

  @moduletag :chrome_cdp
  @moduletag :lightpanda
  @moduletag skip_test_session: true

  for driver <- [:chrome_cdp, :firefox, :lightpanda] do
    @tag driver
    test "#{driver}: session stops when its owner process dies" do
      session = start_owned_session(unquote(driver))
      ref = Process.monitor(session.pid)

      Process.exit(session_owner(), :kill)

      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    end
  end

  # Lightpanda gives each session its own WebSocket, which must close
  # with the session.
  test "lightpanda: end_session closes the session's socket" do
    {:ok, session} = start_test_session(:lightpanda)
    ref = Process.monitor(session.ws_pid)

    SurfBoard.end_session(session)

    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
  end

  test "lightpanda: owner death closes the session's socket" do
    session = start_owned_session(:lightpanda)
    ref = Process.monitor(session.ws_pid)

    Process.exit(session_owner(), :kill)

    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
  end

  test "lightpanda: losing the socket stops the session, not its owner" do
    session = start_owned_session(:lightpanda)
    ref = Process.monitor(session.pid)

    Process.exit(session.ws_pid, :kill)

    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    assert Process.alive?(session_owner())
  end

  # Starts a session from a throwaway process, so the test can kill
  # that owner without taking itself down.
  defp start_owned_session(driver) do
    test_pid = self()

    owner =
      spawn(fn ->
        {:ok, session} = start_test_session(driver)
        send(test_pid, {:session, session})
        Process.sleep(:infinity)
      end)

    Process.put(:session_owner, owner)
    assert_receive {:session, session}, 30_000
    session
  end

  defp session_owner, do: Process.get(:session_owner)
end
