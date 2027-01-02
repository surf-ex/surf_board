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

  for driver <- [:chrome_cdp, :firefox, :lightpanda] do
    @tag driver
    test "#{driver}: an owner killed while starting a session leaves nothing behind" do
      driver = unquote(driver)
      {:ok, warm_up} = start_test_session(driver)
      SurfBoard.end_session(warm_up)
      before = in_use(driver)

      {us, {:ok, session}} = :timer.tc(fn -> start_test_session(driver) end)
      SurfBoard.end_session(session)

      for step <- 0..15 do
        owner = spawn(fn -> start_test_session(driver) end)
        Process.sleep(div(us * step, 15_000))
        Process.exit(owner, :kill)

        assert eventually(fn -> in_use(driver) == before end),
               "killed at step #{step} of 15: #{in_use(driver)} left, #{before} before"
      end
    end
  end

  # The worker stops with its socket, so it may be gone by the time the
  # caller hears that startup failed.
  @tag :firefox
  test "firefox: losing the socket while starting a session returns an error" do
    {:ok, warm_up} = start_test_session(:firefox)
    SurfBoard.end_session(warm_up)
    name = SurfBoard.Driver.Firefox.default_name()
    assert eventually(fn -> :sys.get_state(name).holder == nil end)
    %{conn: %{socket: socket}} = :sys.get_state(name)

    # Suspended, so the actor is waiting on it when it dies and startup
    # fails at once, before the worker is back.
    :sys.suspend(socket)

    # Not start_test_session/1, which retries.
    starting = Task.async(fn -> SurfBoard.Driver.Firefox.start_session([]) end)

    assert eventually(
             fn ->
               case :sys.get_state(name).holder do
                 {pid, _ref} -> pid != starting.pid
                 nil -> false
               end
             end,
             5_000,
             1
           )

    Process.exit(socket, :kill)
    assert {:error, _} = Task.await(starting, 40_000)

    # Firefox restarts too. Leave it working for the next test.
    assert eventually(fn -> firefox_back?() end)
  end

  defp firefox_back? do
    case start_test_session(:firefox) do
      {:ok, session} -> SurfBoard.end_session(session) == :ok
      {:error, _} -> false
    end
  catch
    :exit, _ -> false
  end

  # What a session holds: its context in the browser or, on Lightpanda,
  # its socket.
  defp in_use(:chrome_cdp) do
    {:ok, ws} = GenServer.call(SurfBoard.Driver.ChromeCDP.default_name(), :get_ws_pid)

    {:ok, %{"browserContextIds" => ids}} =
      SurfBoard.Transport.WebSocket.send_sync(ws, "Target.getBrowserContexts", %{})

    length(ids)
  end

  defp in_use(:firefox) do
    %{conn: %{socket: socket}} = :sys.get_state(SurfBoard.Driver.Firefox.default_name())

    {:ok, %{"userContexts" => contexts}} =
      SurfBoard.Transport.WebSocketClient.send_command(socket, "browser.getUserContexts", %{})

    length(contexts)
  end

  defp in_use(:lightpanda) do
    Enum.count(Process.list(), fn pid ->
      with {:dictionary, dict} <- Process.info(pid, :dictionary) do
        dict[:"$initial_call"] == {SurfBoard.Transport.WebSocket, :init, 1}
      end
    end)
  end

  defp eventually(fun, tries \\ 60, wait \\ 50) do
    fun.() or (tries > 0 and Process.sleep(wait) == :ok and eventually(fun, tries - 1, wait))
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
