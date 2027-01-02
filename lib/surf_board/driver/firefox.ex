defmodule SurfBoard.Driver.Firefox do
  @moduledoc false

  # Firefox over WebDriver BiDi, spoken to directly.
  #
  #   {:ok, _sup} = Driver.Firefox.start_link(name: MyApp.TestFirefox)
  #   {:ok, session} = Driver.Firefox.start_session(MyApp.TestFirefox, [])
  #
  # Firefox allows one BiDi session per process, so an instance holds
  # one socket (its `Transport.Browser`'s) for its whole life, and each
  # SurfBoard session gets its own *user context*: Firefox's equivalent
  # of Chrome's BrowserContext, with separate cookies and storage.
  #
  # Firefox also keeps a BiDi session open after its socket drops, and
  # then refuses a new one. So a lost socket can't be reconnected: the
  # `Browser` stops, and `Supervised` restarts Firefox along with it.
  #
  # One SurfBoard session at a time; `start_session/2` refuses a second.
  # Only one window per Firefox has focus, and pages in the others get no
  # focus, blur or change events, however they're clicked or typed into.
  # Concurrent sessions need BiDi to emulate focus, as CDP does:
  # https://github.com/w3c/webdriver-bidi/pull/1254

  alias SurfBoard.Clients.BiDi.Client, as: BiDiClient
  alias SurfBoard.Clients.BiDi.Wire
  alias SurfBoard.DependencyError
  alias SurfBoard.Driver.Firefox.Server
  alias SurfBoard.Driver.Spec
  alias SurfBoard.Launcher.{BrowserPaths, Metadata, UserAgent}
  alias SurfBoard.Transport.{Actor, Browser, DriverState, Protocol, WebSocketClient}

  defmodule Supervised do
    @moduledoc false
    use Supervisor

    alias SurfBoard.Driver.Firefox

    def start_link({name, opts}) do
      Supervisor.start_link(__MODULE__, {name, opts}, name: Firefox.supervisor_name(name))
    end

    @impl Supervisor
    def init({name, opts}) do
      server = Firefox.server_name(name)

      children = [
        {Firefox.Server, [name: server] ++ Keyword.take(opts, [:args, :firefox_path])},
        %{id: name, start: {Firefox, :start_browser, [name, server]}}
      ]

      # Neither Firefox nor its BiDi session is any use without the other.
      Supervisor.init(children, strategy: :one_for_all)
    end
  end

  @default_name __MODULE__.Default

  @actor_events [
    "browsingContext.load",
    "browsingContext.domContentLoaded",
    "script.message",
    # Supplies the document's HTTP status for `Browser.status/1`.
    "network.responseCompleted",
    "browsingContext.contextDestroyed"
  ]
  @log_event "log.entryAdded"

  # Computed at runtime — see Driver.ChromeCDP.spec/0's comment for why.
  def spec do
    struct!(
      Spec,
      Map.merge(BiDiClient.default_strategies(), %{
        wire_protocol: BiDiClient,
        touch_scroll: &BiDiClient.touch_scroll/3,
        log_check_interactions?: true
      })
    )
  end

  # ----- Starting Firefox -----

  @doc """
  Launches and owns a local Firefox. Options:

    * `:name` — defaults to the default instance, which `start_session/1` uses
    * `:args` — extra command-line arguments
    * `:firefox_path` — defaults to `SurfBoard.Launcher.BrowserPaths`' lookup
  """
  @spec start_link(keyword) :: Supervisor.on_start()
  def start_link(opts) do
    Supervised.start_link({Keyword.get(opts, :name, @default_name), opts})
  end

  def child_spec(opts) do
    name = Keyword.get(opts, :name, @default_name)

    %{
      id: name,
      start: {__MODULE__, :start_link, [Keyword.put(opts, :name, name)]},
      type: :supervisor
    }
  end

  @doc """
  Checks whether `start_link/1` can actually succeed — Firefox is
  installed — without starting anything.
  """
  @spec validate() :: :ok | {:error, DependencyError.t()}
  def validate do
    case BrowserPaths.firefox_path() do
      {:ok, _} ->
        :ok

      :error ->
        {:error,
         DependencyError.exception(
           "Firefox not found. Run `mix surf_board.install.firefox` or set SURF_BOARD_FIREFOX_PATH."
         )}
    end
  end

  @doc false
  def default_name, do: @default_name
  @doc false
  def supervisor_name(name), do: Module.concat(name, Supervisor)
  @doc false
  def server_name(name), do: Module.concat(name, Server)

  # ----- Sessions -----

  @doc "Starts a session against the default instance."
  @spec start_session(keyword) :: {:ok, SurfBoard.Session.t()} | {:error, term}
  def start_session(opts) when is_list(opts), do: start_session(@default_name, opts)

  @doc """
  Starts a session against the instance registered as `name`. Returns
  `{:error, :session_in_use}` while that instance has another session.
  """
  @spec start_session(GenServer.server(), keyword) ::
          {:ok, SurfBoard.Session.t()} | {:error, term}
  def start_session(name, opts) when is_list(opts) do
    owner = Keyword.get(opts, :owner, self())

    with {:ok, session} <-
           Actor.start_link(
             config: %Actor.Config{
               connect_to: {:browser, name},
               socket_mod: WebSocketClient,
               load: :wake_once,
               wire: Wire
             },
             acquire: &open_session(&1, &2, owner, opts),
             owner: owner
           ) do
      post_start(session, name, opts)
    end
  end

  # Runs in the session's actor. `user_context` is the session's own.
  defp open_session(socket, user_context, owner, opts) do
    with {:ok, %{"context" => tab}} <-
           command(socket, "browsingContext.create", %{
             "type" => "tab",
             "userContext" => user_context
           }),
         {:ok, %{"script" => script}} <- install_bootstrap(socket, user_context, opts) do
      Enum.each(@actor_events, &WebSocketClient.subscribe(socket, &1, :global, self()))

      {:ok, build_session(socket, user_context, tab, opts),
       fn -> close_session(socket, owner, script) end}
    end
  end

  # Runs in the session's actor as it stops.
  defp close_session(socket, owner, script) do
    Enum.each(@actor_events, &WebSocketClient.unsubscribe(socket, &1, :global, self()))
    WebSocketClient.unsubscribe(socket, @log_event, :global, owner)
    command(socket, "script.removePreloadScript", %{"script" => script})
  end

  # The script gets `__surfboard` as a channel; what it sends comes back
  # as `script.message` events, which Clients.BiDi.Wire decodes.
  defp install_bootstrap(socket, user_context, opts) do
    live_view_aware? = Keyword.get(opts, :live_view_aware, false)

    command(socket, "script.addPreloadScript", %{
      "functionDeclaration" => SurfBoard.Clients.Bootstrap.bidi_preload(live_view_aware?),
      "arguments" => [%{"type" => "channel", "value" => %{"channel" => "__surfboard"}}],
      "userContexts" => [user_context]
    })
  end

  defp build_session(socket, user_context, tab, opts) do
    %SurfBoard.Session{
      id: "firefox-#{System.unique_integer([:positive])}",
      url: "about:blank",
      session_url: "about:blank",
      spec_module: __MODULE__,
      spec: spec(),
      live_view_aware?: Keyword.get(opts, :live_view_aware, false),
      session_opts: Keyword.take(opts, [:base_url, :max_wait_time]),
      browsing_context: tab,
      ws_pid: socket,
      driver_state: %DriverState{browser_context_id: user_context, shared_connection?: true}
    }
  end

  defp post_start(session, name, opts) do
    owner = Keyword.get(opts, :owner, self())
    WebSocketClient.subscribe(session.ws_pid, @log_event, :global, owner)

    if UserAgent.override?(opts) do
      {:ok, _, %{user_agent: browser_user_agent}} = Browser.connection(name)

      user_agent =
        opts
        |> UserAgent.resolve(browser_user_agent)
        |> Metadata.append(Keyword.get(opts, :metadata))

      # By user context, so windows the page opens get it too.
      Protocol.cdp_send(
        session,
        "emulation.setUserAgentOverride",
        %{
          "userAgent" => user_agent,
          "userContexts" => [session.driver_state.browser_context_id]
        },
        []
      )
    end

    if size = Keyword.get(opts, :window_size) do
      BiDiClient.set_viewport(session, size[:width], size[:height])
    end

    {:ok, session}
  end

  defp command(socket, method, params), do: WebSocketClient.send_command(socket, method, params)

  # ----- Connection -----

  @doc false
  def start_browser(name, server) do
    Browser.start_link(
      %Browser.Config{
        driver: __MODULE__,
        socket_mod: WebSocketClient,
        connect: fn -> connect(server) end,
        context: %{
          open: {"browser.createUserContext", %{}},
          close: "browser.removeUserContext",
          key: "userContext"
        },
        limit: 1,
        on_lost: :stop
      },
      name
    )
  end

  defp connect(server) do
    with {:ok, socket} <- WebSocketClient.start_link(Server.bidi_url(server) <> "/session"),
         {:ok, %{"capabilities" => capabilities}} <-
           command(socket, "session.new", %{
             "capabilities" => %{
               # Leave dialogs open for the test to handle.
               "alwaysMatch" => %{"unhandledPromptBehavior" => %{"default" => "ignore"}}
             }
           }),
         {:ok, _} <-
           command(socket, "session.subscribe", %{"events" => [@log_event | @actor_events]}) do
      {:ok, {:shared, socket}, %{user_agent: capabilities["userAgent"]}}
    end
  end
end
