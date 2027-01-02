defmodule SurfBoard.Transport.BrowserTest do
  use ExUnit.Case, async: true

  alias SurfBoard.Transport.{Actor, Browser}

  # Stands in for the WebSocket. Tells the test about each command, and
  # answers only when told to.
  defmodule FakeSocket do
    use GenServer
    def start_link(test), do: GenServer.start_link(__MODULE__, test)
    def close(pid), do: GenServer.stop(pid)

    def cast_send(pid, owner, method, params),
      do: GenServer.call(pid, {:send, owner, method, params})

    @impl true
    def init(test), do: {:ok, {test, 1}}

    @impl true
    def handle_call({:send, owner, method, params}, _from, {test, id}) do
      send(
        test,
        {:sent, method, params, fn result -> send(owner, {:v2_response, id, result}) end}
      )

      {:reply, id, {test, id + 1}}
    end
  end

  test "a context is opened for each session, and closed when it ends" do
    browser = start_browser()
    start = start_async(browser)

    assert_receive {:sent, "open", %{}, answer}
    answer.({:ok, %{"id" => "c1"}})
    {:ok, session} = Task.await(start)
    assert session.browsing_context == "c1"
    assert [%{pid: pid}] = Browser.sessions(browser)
    assert pid == session.pid

    stop = Task.async(fn -> GenServer.stop(session.pid) end)
    assert_receive {:sent, "close", %{"id" => "c1"}, answer}
    # Ending a session waits for its context to be gone.
    refute Task.yield(stop, 50)
    answer.({:ok, %{}})
    assert :ok = Task.await(stop)
    assert Browser.actors(browser) == []
  end

  test "sessions start at the same time" do
    browser = start_browser()
    a = start_async(browser)
    b = start_async(browser)

    assert_receive {:sent, "open", _, first}
    assert_receive {:sent, "open", _, second}
    second.({:ok, %{"id" => "c2"}})
    first.({:ok, %{"id" => "c1"}})

    assert {:ok, _} = Task.await(a)
    assert {:ok, _} = Task.await(b)
    assert length(Browser.sessions(browser)) == 2
  end

  test "an actor killed before its context exists still gets it closed" do
    browser = start_browser()
    start = start_async(browser)
    assert_receive {:sent, "open", _, answer}

    kill_actor(browser)
    assert {:error, :killed} = Task.await(start)
    assert Browser.actors(browser) == []
    answer.({:ok, %{"id" => "c1"}})

    assert_receive {:sent, "close", %{"id" => "c1"}, _}
  end

  test "a killed session's context is closed" do
    browser = start_browser()
    {:ok, session} = start_session(browser, "c1")

    Process.exit(session.pid, :kill)

    assert_receive {:sent, "close", %{"id" => "c1"}, _}
    assert Browser.sessions(browser) == []
  end

  test "a session that fails to start gets its context closed" do
    browser = start_browser()
    start = start_async(browser, fn _, _ -> {:error, :no_tab} end)
    assert_receive {:sent, "open", _, answer}
    answer.({:ok, %{"id" => "c1"}})

    assert {:error, :no_tab} = Task.await(start)
    assert_receive {:sent, "close", %{"id" => "c1"}, _}
  end

  test "a refused context is an error" do
    browser = start_browser()
    start = start_async(browser)
    assert_receive {:sent, "open", _, answer}
    answer.({:error, :nope})

    assert {:error, :nope} = Task.await(start)
  end

  test "the limit refuses another session until one ends" do
    browser = start_browser(limit: 1)
    {:ok, session} = start_session(browser, "c1")
    assert {:error, :session_in_use} = Task.await(start_async(browser))

    Process.exit(session.pid, :kill)
    assert {:ok, _} = start_session(browser, "c2")
  end

  test "losing the socket fails whoever is starting, and the next session reconnects" do
    browser = start_browser()
    start = start_async(browser)
    assert_receive {:sent, "open", _, _}
    {:ok, {:shared, socket}, _} = Browser.connection(browser)

    Process.exit(socket, :kill)

    assert {:error, :session_closed} = Task.await(start)
    assert {:ok, _} = start_session(browser, "c2")
    assert {:ok, {:shared, new}, _} = Browser.connection(browser)
    assert new != socket
  end

  # Each socket numbers its commands from 1.
  test "an answer from a lost socket isn't taken for one from its replacement" do
    browser = start_browser()
    first = start_async(browser)
    assert_receive {:sent, "open", _, answer_first}
    {:ok, {:shared, socket}, _} = Browser.connection(browser)

    # Queue up, in this order: a join, the old answer, the socket's exit.
    :sys.suspend(browser)
    second = start_async(browser)

    assert eventually(fn ->
             Process.info(browser, :message_queue_len) == {:message_queue_len, 1}
           end)

    answer_first.({:ok, %{"id" => "old"}})
    Process.exit(socket, :kill)
    assert eventually(fn -> not Process.alive?(socket) end)
    :sys.resume(browser)

    assert {:error, :session_closed} = Task.await(first)
    assert_receive {:sent, "open", _, answer_second}
    answer_second.({:ok, %{"id" => "new"}})
    assert {:ok, %{browsing_context: "new"}} = Task.await(second)
  end

  test "a browser that can't be reconnected to stops" do
    browser = start_browser(on_lost: :stop)
    ref = Process.monitor(browser)
    {:ok, {:shared, socket}, _} = Browser.connection(browser)

    Process.exit(socket, :kill)

    assert_receive {:DOWN, ^ref, :process, _, {:socket_down, :killed}}
  end

  test "a failed connection is an error, and tried again next time" do
    test = self()

    browser =
      start_browser(
        connect: fn ->
          send(test, :connecting)
          raise "refused"
        end
      )

    assert {:error, {:connect_failed, {:error, %RuntimeError{}}}} = Browser.connection(browser)
    assert {:error, _} = Task.await(start_async(browser))
    assert_receive :connecting
    assert_receive :connecting
  end

  test "sessions stop with their browser" do
    browser = start_browser()
    {:ok, session} = start_session(browser, "c1")
    ref = Process.monitor(session.pid)

    GenServer.stop(browser)

    assert_receive {:DOWN, ^ref, :process, _, _}
  end

  test "with a socket per session there's no context, and the address isn't kept" do
    test = self()

    browser =
      start_browser(
        context: nil,
        connect: fn ->
          send(test, :looked_up)
          {:ok, {:per_session, test}, %{}}
        end
      )

    {:ok, one} = Task.await(start_async(browser))
    {:ok, _two} = Task.await(start_async(browser))

    assert_receive :looked_up
    assert_receive :looked_up
    refute_received {:sent, _, _, _}

    Process.exit(one.pid, :kill)
    assert eventually(fn -> length(Browser.sessions(browser)) == 1 end)
  end

  defp start_browser(opts \\ []) do
    test = self()

    connect = fn ->
      {:ok, socket} = FakeSocket.start_link(test)
      {:ok, {:shared, socket}, %{}}
    end

    config =
      struct!(
        %Browser.Config{
          driver: __MODULE__,
          socket_mod: FakeSocket,
          connect: connect,
          context: %{open: {"open", %{}}, close: "close", key: "id"}
        },
        opts
      )

    start_supervised!(%{
      id: :browser,
      start: {Browser, :start_link, [config, nil]},
      restart: :temporary
    })
  end

  defp start_async(browser, acquire \\ nil) do
    owner = self()

    acquire =
      acquire || fn _, context -> {:ok, %SurfBoard.Session{browsing_context: context}, nil} end

    Task.async(fn ->
      Actor.start_link(
        config: %Actor.Config{
          connect_to: {:browser, browser},
          socket_mod: FakeSocket,
          load: :buffer,
          wire: nil
        },
        acquire: acquire,
        owner: owner
      )
    end)
  end

  defp start_session(browser, context) do
    start = start_async(browser)
    assert_receive {:sent, "open", _, answer}
    answer.({:ok, %{"id" => context}})
    Task.await(start)
  end

  defp kill_actor(browser) do
    [actor] = Browser.actors(browser)
    Process.exit(actor, :kill)
  end

  defp eventually(fun, tries \\ 50),
    do: fun.() or (tries > 0 and Process.sleep(10) == :ok and eventually(fun, tries - 1))
end
