defmodule SurfBoard.Driver.Firefox do
  @moduledoc false

  # Firefox over WebDriver BiDi, spoken to directly.
  #
  #   {:ok, _sup} = Driver.Firefox.start_link(name: MyApp.TestFirefox, instances: 4)
  #   {:ok, session} = Driver.Firefox.start_session(MyApp.TestFirefox, [])
  #
  # Each Firefox runs one session at a time, so `:instances` is how many
  # sessions can run at once. They can't share one: only one window per
  # Firefox has focus, and pages in the others get no focus, blur or
  # change events, however they're clicked or typed into. (Chrome
  # emulates focus for every page; BiDi has no command for that yet.)
  #
  #   Supervised (rest_for_one)
  #   ├── Pool                  lends instances to sessions
  #   └── Instances (one_for_one)
  #       └── × :instances (one_for_all)
  #           ├── Server        the Firefox process
  #           └── Instance      its one BiDi socket
  #
  # Firefoxes are kept running between sessions. Each session gets its
  # own *user context*: Firefox's equivalent of Chrome's BrowserContext,
  # with separate cookies and storage.

  alias SurfBoard.Clients.BiDi.Client, as: BiDiClient
  alias SurfBoard.Clients.BiDi.Wire
  alias SurfBoard.DependencyError
  alias SurfBoard.Driver.Firefox.{Instance, Pool}
  alias SurfBoard.Driver.Spec
  alias SurfBoard.Launcher.{BrowserPaths, Metadata, UserAgent}
  alias SurfBoard.Transport.{Actor, DriverState, Protocol, WebSocketClient}

  defmodule Supervised do
    @moduledoc false
    use Supervisor

    alias SurfBoard.Driver.Firefox

    def start_link(name, opts) do
      Supervisor.start_link(__MODULE__, {name, opts}, name: Firefox.supervisor_name(name))
    end

    @impl Supervisor
    def init({name, opts}) do
      instances =
        for n <- 1..Keyword.fetch!(opts, :instances) do
          {Firefox.Instance, {name, Firefox.server_name(name, n), opts}}
        end

      children = [
        {Firefox.Pool, {name, Keyword.fetch!(opts, :pool_timeout)}},
        %{
          id: :instances,
          type: :supervisor,
          start: {Supervisor, :start_link, [instances, [strategy: :one_for_one]]}
        }
      ]

      # Instances announce themselves to the pool as they start, so a new
      # pool needs new instances.
      Supervisor.init(children, strategy: :rest_for_one)
    end
  end

  @default_name __MODULE__.Default

  @default_pool_timeout 30_000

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
  Launches and owns one or more local Firefoxes. Options:

    * `:name` — defaults to the default instance, which `start_session/1` uses
    * `:instances` — how many Firefoxes, and so how many sessions can run
      at once. Defaults to 1; each takes about 750 MB of memory
    * `:pool_timeout` — how long `start_session/2` waits, in ms, when all
      of them are busy. Defaults to #{@default_pool_timeout}
    * `:args` — extra command-line arguments
    * `:firefox_path` — defaults to `SurfBoard.Launcher.BrowserPaths`' lookup
  """
  @spec start_link(keyword) :: Supervisor.on_start()
  def start_link(opts) do
    opts =
      opts
      |> Keyword.put_new(:instances, 1)
      |> Keyword.put_new(:pool_timeout, @default_pool_timeout)
      |> Keyword.put(:events, [@log_event | @actor_events])

    unless is_integer(opts[:instances]) and opts[:instances] > 0 do
      raise ArgumentError,
            ":instances must be a positive integer, got: #{inspect(opts[:instances])}"
    end

    Supervised.start_link(Keyword.get(opts, :name, @default_name), opts)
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
  def server_name(name, n), do: Module.concat(name, "Server#{n}")

  # ----- Sessions -----

  @doc "Starts a session against the default instance."
  @spec start_session(keyword) :: {:ok, SurfBoard.Session.t()} | {:error, term}
  def start_session(opts) when is_list(opts), do: start_session(@default_name, opts)

  @doc """
  Starts a session against the Firefoxes registered as `name`. If all
  of them have a session already, waits for one to end, and returns
  `{:error, :no_free_firefox}` after `:pool_timeout`.
  """
  @spec start_session(GenServer.server(), keyword) ::
          {:ok, SurfBoard.Session.t()} | {:error, term}
  def start_session(name, opts) when is_list(opts) do
    with {:ok, instance, conn} <- checkout(name) do
      case open_session(conn.socket, opts) do
        {:ok, session} ->
          :ok = Pool.hand_over(name, instance, session.pid)
          post_start(session, conn.user_agent, opts)

        err ->
          Pool.checkin(name, instance)
          err
      end
    end
  end

  # An instance can die between being lent and being used, for one when
  # it lost its socket and the pool hasn't heard yet. Another will do.
  defp checkout(name, retries \\ 1) do
    with {:ok, instance} <- Pool.checkout(name) do
      case Instance.connect(instance) do
        {:ok, conn} ->
          {:ok, instance, conn}

        {:error, reason} ->
          # Not checked in: it's no use to anyone else either. The pool
          # drops it when it exits, and its supervisor replaces it.
          Process.exit(instance, :kill)

          if match?({:firefox_down, _}, reason) and retries > 0,
            do: checkout(name, retries - 1),
            else: {:error, reason}
      end
    end
  end

  defp open_session(socket, opts) do
    with {:ok, %{"userContext" => user_context}} <-
           command(socket, "browser.createUserContext", %{}) do
      with {:ok, %{"context" => tab}} <-
             command(socket, "browsingContext.create", %{
               "type" => "tab",
               "userContext" => user_context
             }),
           {:ok, %{"script" => script}} <- install_bootstrap(socket, user_context, opts),
           {:ok, session} <- start_actor(socket, user_context, tab, script, opts) do
        Enum.each(@actor_events, &WebSocketClient.subscribe(socket, &1, :global, session.pid))
        {:ok, session}
      else
        err ->
          command(socket, "browser.removeUserContext", %{"userContext" => user_context})
          err
      end
    end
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

  defp start_actor(socket, user_context, tab, script, opts) do
    owner = Keyword.get(opts, :owner, self())

    session = %SurfBoard.Session{
      id: "firefox-#{System.unique_integer([:positive])}",
      url: "about:blank",
      session_url: "about:blank",
      spec_module: __MODULE__,
      spec: spec(),
      live_view_aware?: Keyword.get(opts, :live_view_aware, false),
      browsing_context: tab,
      ws_pid: socket,
      driver_state: %DriverState{browser_context_id: user_context, shared_connection?: true}
    }

    # Runs in the actor as it stops.
    teardown = fn _session ->
      Enum.each(@actor_events, &WebSocketClient.unsubscribe(socket, &1, :global, self()))
      WebSocketClient.unsubscribe(socket, @log_event, :global, owner)
      command(socket, "script.removePreloadScript", %{"script" => script})
      command(socket, "browser.removeUserContext", %{"userContext" => user_context})
    end

    Actor.start_link(
      config: %Actor.Config{socket: {WebSocketClient, socket}, load: :wake_once, wire: Wire},
      init_fun: fn -> {:ok, session} end,
      teardown_fun: teardown,
      owner: owner
    )
  end

  defp post_start(session, browser_user_agent, opts) do
    owner = Keyword.get(opts, :owner, self())
    WebSocketClient.subscribe(session.ws_pid, @log_event, :global, owner)

    if UserAgent.override?(opts) do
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

    {:ok, %{session | session_opts: Keyword.take(opts, [:base_url, :max_wait_time])}}
  end

  defp command(socket, method, params), do: WebSocketClient.send_command(socket, method, params)
end
