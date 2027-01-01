defmodule SurfBoard.Driver.Firefox.Instance do
  @moduledoc false

  # Owns the one BiDi socket to one Firefox, for that Firefox's whole
  # life. Firefox keeps a BiDi session open after its socket drops, and
  # then refuses a new one, so a lost socket can't be reconnected: this
  # process stops, and its supervisor restarts Firefox along with it.

  use GenServer

  alias SurfBoard.Driver.Firefox.{Pool, Server}
  alias SurfBoard.Transport.WebSocketClient

  # Covers Firefox's own startup budget plus the connect.
  @connect_timeout 35_000

  @doc "Supervises a Firefox (registered as `server`) and its connection."
  def child_spec({pool, server, opts}) do
    children = [
      {Server, [name: server] ++ Keyword.take(opts, [:args, :firefox_path])},
      %{id: __MODULE__, start: {GenServer, :start_link, [__MODULE__, {pool, server, opts}]}}
    ]

    %{
      id: server,
      type: :supervisor,
      # Neither Firefox nor its BiDi session is any use without the other.
      start: {Supervisor, :start_link, [children, [strategy: :one_for_all]]}
    }
  end

  @doc """
  Connects if this is the first use. Returns the socket and Firefox's
  own user agent, or `{:error, {:firefox_down, reason}}` if the instance
  stopped before answering.
  """
  def connect(instance) do
    GenServer.call(instance, :connect, @connect_timeout)
  catch
    :exit, {reason, _call} -> {:error, {:firefox_down, reason}}
  end

  @impl true
  def init({pool, server, opts}) do
    Process.flag(:trap_exit, true)
    Pool.ready(pool, self())
    {:ok, %{server: server, events: Keyword.fetch!(opts, :events), conn: nil}}
  end

  @impl true
  def handle_call(:connect, _from, %{conn: nil} = state) do
    case open(state) do
      {:ok, conn} -> {:reply, {:ok, conn}, %{state | conn: conn}}
      # Firefox may be holding a BiDi session we can't get back to.
      {:error, reason} -> {:stop, {:connect_failed, reason}, {:error, reason}, state}
    end
  end

  def handle_call(:connect, _from, state), do: {:reply, {:ok, state.conn}, state}

  @impl true
  def handle_info({:EXIT, socket, reason}, %{conn: %{socket: socket}} = state) do
    {:stop, {:socket_down, reason}, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp open(state) do
    url = Server.bidi_url(state.server) <> "/session"

    with {:ok, socket} <- WebSocketClient.start_link(url),
         {:ok, %{"capabilities" => capabilities}} <-
           WebSocketClient.send_command(socket, "session.new", %{
             "capabilities" => %{
               # Leave dialogs open for the test to handle.
               "alwaysMatch" => %{"unhandledPromptBehavior" => %{"default" => "ignore"}}
             }
           }),
         {:ok, _} <-
           WebSocketClient.send_command(socket, "session.subscribe", %{"events" => state.events}) do
      {:ok, %{socket: socket, user_agent: capabilities["userAgent"]}}
    end
  end
end
