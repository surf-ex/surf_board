defmodule SurfBoard.Transport.ActorTest do
  use ExUnit.Case, async: true

  alias SurfBoard.Transport.{Actor, Browser}

  describe "module shape" do
    test "exports the expected functions" do
      funs = Actor.__info__(:functions)
      assert {:start_link, 1} in funs
    end

    test "has expected default state fields" do
      state = %Actor{}
      assert state.pending_calls == %{}
      assert state.session == nil
      assert state.config == nil
      assert state.socket_ref == nil
    end
  end

  describe "find_timeout handler" do
    # When the resolve event and the timer fire in close succession,
    # the timer handler must NOT drop the resolved payload — the
    # awaiter still needs to harvest it.
    test "preserves an already-resolved waiter when timer fires" do
      payload = %{"ok" => true, "elements" => []}

      state = %Actor{
        find_waiters: %{"q1" => {:resolved, payload}}
      }

      assert {:noreply, new_state} = Actor.handle_info({:find_timeout, "q1"}, state)

      assert Map.get(new_state.find_waiters, "q1") == {:resolved, payload}
    end

    test "drops an unknown waiter" do
      state = %Actor{find_waiters: %{}}
      assert {:noreply, new_state} = Actor.handle_info({:find_timeout, "q1"}, state)
      assert new_state.find_waiters == %{}
    end

    test "drops a pending unblocked waiter" do
      state = %Actor{find_waiters: %{"q1" => {:pending, make_ref(), nil}}}
      assert {:noreply, new_state} = Actor.handle_info({:find_timeout, "q1"}, state)
      assert new_state.find_waiters == %{}
    end
  end

  describe "page-ready waiters" do
    alias SurfBoard.Transport.Common

    test "every waiter is woken by the next page_ready" do
      {state, [a, b]} = add_waiters(%Actor{last_page_id: "p1"}, 2, "p1")

      state = Common.update_last_page_id(state, "p2")

      assert_receive {^a, :ok}
      assert_receive {^b, :ok}
      assert state.page_ready_waiters == []
    end

    test "a timeout answers only its own waiter" do
      {state, [a, b]} = add_waiters(%Actor{last_page_id: "p1"}, 2, "p1")

      state = Common.handle_page_ready_timeout(state, {self(), a})

      assert_receive {^a, :timeout}
      refute_received {^b, _}
      assert [{{_, ^b}, _, _}] = state.page_ready_waiters
    end

    defp add_waiters(state, n, pre_page_id) do
      Enum.map_reduce(1..n, state, fn _, state ->
        tag = make_ref()

        {:noreply, state} =
          Common.await_page_ready_after(state, pre_page_id, 60_000, {self(), tag})

        {tag, state}
      end)
      |> then(fn {tags, state} -> {state, tags} end)
    end
  end

  test "owner :DOWN stops the actor" do
    ref = make_ref()

    assert {:stop, :normal, _} =
             Actor.handle_info({:DOWN, ref, :process, self(), :killed}, %Actor{owner_ref: ref})
  end

  describe "startup" do
    defmodule FakeSocket do
      use GenServer
      def start_link(test), do: GenServer.start_link(__MODULE__, test)
      def close(pid), do: GenServer.stop(pid)

      @impl true
      def init(:refuse), do: {:stop, :econnrefused}

      def init(test) do
        send(test, {:socket, self()})
        {:ok, test}
      end
    end

    test "an owner that dies during acquire still gets the teardown" do
      test = self()
      socket = start_supervised!({FakeSocket, test})
      browser = start_browser(socket)

      owner =
        spawn(fn ->
          start_actor({:browser, browser}, fn _, _ ->
            send(test, {:acquiring, self()})

            receive do
              :go -> {:ok, %SurfBoard.Session{}, fn -> send(test, :torn_down) end}
            end
          end)
        end)

      assert_receive {:acquiring, actor}
      ref = Process.monitor(actor)
      Process.exit(owner, :kill)
      send(actor, :go)

      assert_receive :torn_down
      assert_receive {:DOWN, ^ref, :process, _, :normal}
      assert Process.alive?(socket)
    end

    test "a per-session socket is opened by the actor and closed with it" do
      {:ok, session} =
        start_actor({:url, self()}, fn _, _ -> {:ok, %SurfBoard.Session{}, nil} end)

      assert_receive {:socket, socket}
      ref = Process.monitor(socket)

      GenServer.stop(session.pid)
      assert_receive {:DOWN, ^ref, :process, _, _}
    end

    test "a failed acquire is returned, and takes a per-session socket down" do
      assert {:error, :no_tab} =
               start_actor({:url, self()}, fn _, _ -> {:error, :no_tab} end)

      assert_receive {:socket, socket}
      ref = Process.monitor(socket)
      assert_receive {:DOWN, ^ref, :process, _, _}
    end

    test "a socket lost during acquire is an error, not a caller crash" do
      socket = start_supervised!({FakeSocket, self()})
      browser = start_browser(socket)

      assert {:error, {:transport_error, _}} =
               start_actor({:browser, browser}, fn pid, _ ->
                 GenServer.stop(pid)
                 GenServer.call(pid, :anything)
               end)
    end

    test "a refused connection is an error" do
      assert {:error, :econnrefused} =
               start_actor({:url, :refuse}, fn _, _ ->
                 flunk("acquired without a socket")
               end)
    end

    defp start_browser(socket) do
      config = %Browser.Config{
        driver: __MODULE__,
        socket_mod: FakeSocket,
        connect: fn -> {:ok, {:shared, socket}, %{}} end
      }

      start_supervised!(%{id: Browser, start: {Browser, :start_link, [config, nil]}})
    end

    defp start_actor(connect_to, acquire) do
      config = %Actor.Config{
        connect_to: connect_to,
        socket_mod: FakeSocket,
        load: :buffer,
        wire: nil
      }

      Actor.start_link(config: config, acquire: acquire)
    end
  end
end
