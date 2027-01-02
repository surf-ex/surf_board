defmodule SurfBoard.Transport.Browser do
  @moduledoc false

  # One process per running browser, the same for every driver. It's
  # what an instance's name refers to, and it knows:
  #
  #   * how to reach the browser: a socket every session shares
  #     (Chrome, Firefox), or a URL for each session to open its own
  #     (Lightpanda)
  #   * which sessions are open
  #   * which browser context belongs to which session
  #
  # A session's `Transport.Actor` joins as its first step and leaves as
  # its last. Everything in between (opening the tab, every command and
  # event) goes straight from the actor to the socket, so sessions don't
  # queue here.
  #
  # The browser opens and closes contexts itself, rather than each actor
  # its own, because an actor can be killed at any point, including
  # between a context being created and hearing about it. Both are sent
  # without waiting: the answer arrives as a message, and other sessions
  # can join meanwhile. Only connecting blocks, and every session needs
  # that.

  use GenServer

  defmodule Config do
    @moduledoc false
    # * `:driver`     — the module whose `start_session/2` this serves
    # * `:socket_mod` — `Transport.WebSocket` or `Transport.WebSocketClient`
    # * `:connect`    — runs in the browser process; returns
    #                   `{:ok, source, info}`. A `{:shared, pid}` is kept,
    #                   and must be linked. A `{:per_session, ws_url}` is
    #                   looked up for every session.
    # * `:context`    — how to open and close a browser context, or `nil`
    #                   if a session's own socket isolates it. `:key` names
    #                   the id, in the answer to one and the params of the other.
    # * `:limit`      — how many sessions may be open at once
    # * `:on_lost`    — `:reconnect` on the next session, or `:stop` if this
    #                   browser can't be reconnected to
    @enforce_keys [:driver, :socket_mod, :connect]
    defstruct [
      :driver,
      :socket_mod,
      :connect,
      context: nil,
      limit: :infinity,
      on_lost: :reconnect
    ]

    @type source :: {:shared, pid} | {:per_session, ws_url :: String.t()}
    @type t :: %__MODULE__{
            driver: module,
            socket_mod: module,
            connect: (-> {:ok, source, info :: map} | {:error, term}),
            context: nil | %{open: {String.t(), map}, close: String.t(), key: String.t()},
            limit: pos_integer | :infinity,
            on_lost: :reconnect | :stop
          }
  end

  # `sessions` is keyed by the monitor on each session's actor. `pending`
  # is keyed by wire id: who is waiting for that context to open or close.
  defstruct [:config, conn: nil, sessions: %{}, pending: %{}]

  # Covers the slowest browser's own startup plus opening a context.
  @join_timeout 50_000
  @leave_timeout 15_000

  @spec start_link(Config.t(), GenServer.name() | nil) :: GenServer.on_start()
  def start_link(%Config{} = config, name) do
    GenServer.start_link(__MODULE__, config, if(name, do: [name: name], else: []))
  end

  # ----- For drivers and tests -----

  @doc "The driver this browser was started by."
  @spec driver(GenServer.server()) :: module
  def driver(browser), do: GenServer.call(browser, :driver, @join_timeout)

  @doc "The connection, made now if there isn't one."
  @spec connection(GenServer.server()) :: {:ok, Config.source(), map} | {:error, term}
  def connection(browser), do: GenServer.call(browser, :connection, @join_timeout)

  @doc "Open sessions. Ones still starting aren't included."
  @spec sessions(GenServer.server()) :: [SurfBoard.Session.t()]
  def sessions(browser), do: GenServer.call(browser, :sessions, @join_timeout)

  @doc "Actors of every session, including ones still starting."
  @spec actors(GenServer.server()) :: [pid]
  def actors(browser), do: GenServer.call(browser, :actors, @join_timeout)

  # ----- For Transport.Actor -----

  @doc """
  Registers the calling actor, and returns how to reach the browser and
  the context opened for it.
  """
  @spec join(GenServer.server()) ::
          {:ok, Config.source(), context :: String.t() | nil} | {:error, term}
  def join(browser), do: GenServer.call(browser, :join, @join_timeout)

  @doc "The calling actor's session has started."
  @spec ready(GenServer.server(), SurfBoard.Session.t()) :: :ok
  def ready(browser, session), do: GenServer.call(browser, {:ready, session}, @join_timeout)

  @doc "Closes the calling actor's context, and returns once that's done."
  @spec leave(GenServer.server()) :: :ok
  def leave(browser), do: GenServer.call(browser, :leave, @leave_timeout)

  # ----- GenServer -----

  @impl true
  def init(config) do
    Process.flag(:trap_exit, true)
    {:ok, %__MODULE__{config: config}}
  end

  @impl true
  def handle_call(:driver, _from, state), do: {:reply, state.config.driver, state}

  def handle_call(:sessions, _from, state) do
    {:reply, for({_, %{session: %{} = session}} <- state.sessions, do: session), state}
  end

  def handle_call(:actors, _from, state) do
    {:reply, for({_, %{pid: pid}} <- state.sessions, do: pid), state}
  end

  def handle_call(:connection, _from, state) do
    with_connection(state, fn {source, info}, state -> {:reply, {:ok, source, info}, state} end)
  end

  def handle_call(:join, {pid, _} = from, state) do
    if full?(state) do
      {:reply, {:error, :session_in_use}, state}
    else
      with_connection(state, fn {source, _info}, state ->
        ref = Process.monitor(pid)
        entry = %{pid: pid, context: nil, session: nil}
        state = %{state | sessions: Map.put(state.sessions, ref, entry)}
        open_context(state, source, ref, from)
      end)
    end
  end

  def handle_call({:ready, session}, {pid, _}, state) do
    sessions =
      Map.new(state.sessions, fn
        {ref, %{pid: ^pid} = entry} -> {ref, %{entry | session: session}}
        other -> other
      end)

    {:reply, :ok, %{state | sessions: sessions}}
  end

  def handle_call(:leave, {pid, _} = from, state) do
    case Enum.find(state.sessions, fn {_, entry} -> entry.pid == pid end) do
      {ref, entry} ->
        Process.demonitor(ref, [:flush])
        state = %{state | sessions: Map.delete(state.sessions, ref)}

        case close_context(state, entry.context) do
          {:ok, id} -> {:noreply, put_pending(state, id, {:closing, from})}
          _ -> {:reply, :ok, state}
        end

      nil ->
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info({:v2_response, id, result}, state) do
    {waiting, pending} = Map.pop(state.pending, id)
    state = %{state | pending: pending}

    case waiting do
      {:opening, ref, from} ->
        {:noreply, opened(state, ref, from, result)}

      {:closing, from} ->
        GenServer.reply(from, :ok)
        {:noreply, state}

      # The answer to closing a context whose actor is already gone.
      nil ->
        {:noreply, state}
    end
  end

  # An actor that ended without leaving: killed, or failed to start.
  def handle_info({:DOWN, ref, :process, _, _}, state) do
    {entry, sessions} = Map.pop(state.sessions, ref)
    state = %{state | sessions: sessions}
    if entry, do: close_context(state, entry.context)
    {:noreply, state}
  end

  def handle_info({:EXIT, socket, reason}, %{conn: {{:shared, socket}, _}} = state) do
    case state.config.on_lost do
      :reconnect -> {:noreply, lost(state)}
      :stop -> {:stop, {:socket_down, reason}, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{conn: {{:shared, socket}, _}} = state) do
    state.config.socket_mod.close(socket)
  catch
    :exit, _ -> :ok
  end

  def terminate(_reason, _state), do: :ok

  # ----- Connection -----

  defp with_connection(state, fun) do
    state = check_socket(state)

    case state.conn || connect(state.config) do
      {{:shared, _}, _} = conn -> fun.(conn, %{state | conn: conn})
      {{:per_session, _}, _} = conn -> fun.(conn, state)
      {:error, reason} -> connect_failed(state, reason)
    end
  end

  defp connect(config) do
    with {:ok, source, info} <- config.connect.(), do: {source, info}
  catch
    kind, reason -> {:error, {:connect_failed, {kind, reason}}}
  end

  defp connect_failed(%{config: %{on_lost: :stop}} = state, reason),
    do: {:stop, {:connect_failed, reason}, {:error, reason}, state}

  defp connect_failed(state, reason), do: {:reply, {:error, reason}, state}

  # The socket may have died without us having got to its :EXIT yet.
  defp check_socket(%{conn: {{:shared, socket}, _}, config: %{on_lost: :reconnect}} = state) do
    if Process.alive?(socket) do
      state
    else
      receive do: ({:EXIT, ^socket, _} -> lost(state))
    end
  end

  defp check_socket(state), do: state

  # Contexts went with the connection that opened them, and no answer
  # will come for anything sent on it. The actors see the socket die
  # for themselves.
  defp lost(state) do
    drop_answers()

    for {_, waiting} <- state.pending do
      case waiting do
        {:opening, _, from} -> GenServer.reply(from, {:error, :session_closed})
        {:closing, from} -> GenServer.reply(from, :ok)
      end
    end

    sessions = Map.new(state.sessions, fn {ref, entry} -> {ref, %{entry | context: nil}} end)
    %{state | conn: nil, pending: %{}, sessions: sessions}
  end

  # Wire ids start again on the next socket, so an answer from this one
  # could be taken for an answer from that.
  defp drop_answers do
    receive do
      {:v2_response, _, _} -> drop_answers()
    after
      0 -> :ok
    end
  end

  # An actor that just died may still be listed: its :DOWN is on the way.
  defp full?(%{config: %{limit: :infinity}}), do: false

  defp full?(state) do
    Enum.count(state.sessions, fn {_, entry} -> Process.alive?(entry.pid) end) >=
      state.config.limit
  end

  # ----- Contexts -----

  defp open_context(%{config: %{context: nil}} = state, source, _ref, _from),
    do: {:reply, {:ok, source, nil}, state}

  defp open_context(%{config: %{context: %{open: {method, params}}}} = state, _source, ref, from) do
    case request(state, method, params) do
      {:ok, id} -> {:noreply, put_pending(state, id, {:opening, ref, from})}
      error -> {:reply, error, state}
    end
  end

  defp opened(%{config: %{context: %{key: key}}, conn: {source, _}} = state, ref, from, result) do
    case {result, state.sessions} do
      {{:ok, %{^key => context}}, %{^ref => entry}} ->
        GenServer.reply(from, {:ok, source, context})
        %{state | sessions: Map.put(state.sessions, ref, %{entry | context: context})}

      # Its actor died while this was on the way.
      {{:ok, %{^key => context}}, _} ->
        close_context(state, context)
        state

      {error, _} ->
        GenServer.reply(from, error)
        state
    end
  end

  defp close_context(_state, nil), do: :none

  defp close_context(%{config: %{context: %{close: method, key: key}}} = state, context),
    do: request(state, method, %{key => context})

  defp request(%{conn: {{:shared, socket}, _}} = state, method, params) do
    {:ok, state.config.socket_mod.cast_send(socket, self(), method, params)}
  catch
    :exit, _ -> {:error, :session_closed}
  end

  defp put_pending(state, id, waiting),
    do: %{state | pending: Map.put(state.pending, id, waiting)}
end
