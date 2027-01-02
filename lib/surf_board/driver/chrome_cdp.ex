defmodule SurfBoard.Driver.ChromeCDP do
  @moduledoc false

  # Chrome over CDP: ONE WebSocket per running instance, shared across
  # every session started against it via CDP's flat-session protocol.
  # A `Transport.Browser` holds that connection, made on first use, and
  # is what an instance's name refers to.
  #
  # Two ways to get that connection, as two constructors on this same
  # module rather than two separate driver modules: they fail
  # differently (`validate_local/0` — "Chrome not found" — vs.
  # `validate_remote/0` — "no remote_url configured") and supervise
  # different things (a spawned Chrome process + its `Browser`, vs. just
  # the `Browser`), but everything downstream of "I have a ws_url" —
  # spec/0, the session template, post-connection setup — is identical,
  # so it isn't duplicated: it lives once, here, parameterized by
  # `resolve_ws_url`.
  #
  #   * `start_link/1` — launches and owns a local Chrome process. This
  #     is a Supervisor (not this module itself): it owns a
  #     `Chrome.Server` and a `Transport.Browser` as its two
  #     children, giving the spawned Chrome the same crash-restart
  #     guarantee this driver's own default instance gets. The
  #     `Browser` is registered under the `:name` you asked for
  #     — that name (not this Supervisor's pid) is what you use
  #     afterward:
  #
  #       {:ok, _sup} = Driver.ChromeCDP.start_link(name: MyApp.TestChrome)
  #       {:ok, session} = Driver.ChromeCDP.start_session(MyApp.TestChrome, [])
  #
  #   * `connect/1` — connects to a Chrome you don't manage, via `:url`
  #     (a literal ws(s):// URL, or a bare host:port DevTools endpoint
  #     discovered via /json/version). Nothing to spawn, nothing to
  #     supervise — it starts just the `Browser`, returning
  #     `{:ok, pid}` directly (or registering it under `:name` if
  #     given).
  #
  # Each `start_session/2`:
  #
  #   1. Starts the session's actor, which joins the `Browser`. That
  #      connects if this is the first session, and opens a fresh
  #      BrowserContext on the shared WS.
  #   2. The actor creates a Target inside it and attaches (flat
  #      session) — via `SessionBringUp.start_session/3` and
  #      `Clients.CDP.Acquire.open_tab/2`.
  #
  # When the actor ends, however it ends, the `Browser` disposes the
  # BrowserContext (which kills its targets). The shared WS stays.
  #
  # There's a default instance for each entry point — bare `child_spec/1`
  # (spawn a local Chrome) and `remote_child_spec/0` (connect to
  # `remote_url/0`) — both registered under the same fixed name, so
  # only one is meant to actually run in a given application; pick
  # whichever matches how you want the *default*, unnamed
  # `start_session/1` to connect.

  alias SurfBoard.DependencyError
  alias SurfBoard.Clients.CDP.Client, as: CDPClient
  alias SurfBoard.Clients.CDP.SessionBringUp
  alias SurfBoard.Driver.Spec
  alias SurfBoard.Driver.Chrome.Server, as: ChromeServer
  alias SurfBoard.Launcher.{Metadata, UserAgent}
  alias SurfBoard.Transport.{Browser, WebSocket}

  @base_user_agent "Mozilla/5.0 (Windows NT 6.1) AppleWebKit/537.36 " <>
                     "(KHTML, like Gecko) Chrome/41.0.2228.0 Safari/537.36"

  # Full support for everything CDP offers — no overrides needed on
  # top of CDPClient.default_strategies/0. Computed at runtime, not in
  # a module attribute — calling CDPClient.default_strategies/0 at
  # compile time would put a (compile) edge from this module to
  # CDPClient in `mix xref graph`, coupling this driver's compilation
  # to CDP client internals for no benefit (spec/0 isn't called often
  # enough to need attribute-time precomputation).
  def spec do
    struct!(
      Spec,
      Map.merge(CDPClient.default_strategies(), %{
        wire_protocol: CDPClient,
        touch_scroll: &__MODULE__.touch_scroll_impl/3,
        log_check_interactions?: true
      })
    )
  end

  # ----- Spawn and own a local Chrome process -----

  defmodule Supervised do
    @moduledoc false
    # The actual Supervisor behind `start_link/1` — split into its own
    # module rather than `use Supervisor` making the whole driver
    # module implicitly one.
    use Supervisor

    alias SurfBoard.Driver.ChromeCDP

    def start_link({name, opts}) do
      Supervisor.start_link(__MODULE__, {name, opts}, name: ChromeCDP.supervisor_name(name))
    end

    @impl Supervisor
    def init({name, opts}) do
      server_name = ChromeCDP.server_name(name)
      resolve_ws_url = fn -> ChromeServer.ws_url(server_name) end

      children = [
        {ChromeServer, [name: server_name] ++ Keyword.take(opts, [:args, :chrome_path])},
        %{id: name, start: {ChromeCDP, :start_browser, [name, resolve_ws_url]}}
      ]

      Supervisor.init(children, strategy: :one_for_one)
    end
  end

  @default_name __MODULE__.Default

  @doc """
  Launches and owns a local Chrome process. `:name` defaults to this
  driver's default instance name (what `start_session/1` looks up),
  so `start_link([])` — or a bare `Driver.ChromeCDP` in a children
  list, which resolves to `child_spec([])` — spawns and registers
  *the* default instance. Pass your own `:name` to own a second,
  independent instance instead. The returned pid is this construct's
  Supervisor, useful only for putting it under your own supervision
  tree — not something you call session functions on directly.
  """
  @spec start_link(keyword) :: Supervisor.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name, @default_name)
    Supervised.start_link({name, opts})
  end

  @doc """
  A child spec for this driver, meant to be added to a supervision
  tree the normal way — bare `SurfBoard.Driver.ChromeCDP` (or
  `{SurfBoard.Driver.ChromeCDP, []}`) spawns and owns the default
  instance; `{SurfBoard.Driver.ChromeCDP, name: MyApp.TestChrome}`
  spawns and owns a separate, independently-named one. This driver
  starts nothing on its own; adding this to a supervisor is what
  actually brings one up. Use `remote_child_spec/0` instead if you
  want the default instance to connect to an existing Chrome rather
  than spawn one — don't add both (they'd register under the same
  name; the second one to start fails with `:already_started`).
  """
  def child_spec(opts) do
    name = Keyword.get(opts, :name, @default_name)

    %{
      id: name,
      start: {__MODULE__, :start_link, [Keyword.put(opts, :name, name)]},
      type: :supervisor
    }
  end

  @doc false
  def default_name, do: @default_name

  @doc """
  Checks whether `start_link/1` can actually succeed — Chrome is
  installed — without starting anything. Returns
  `:ok | {:error, %SurfBoard.DependencyError{}}`.
  """
  @spec validate_local() :: :ok | {:error, DependencyError.t()}
  def validate_local do
    if match?({:ok, _}, SurfBoard.Launcher.BrowserPaths.chrome_path()) do
      :ok
    else
      {:error,
       DependencyError.exception(
         "Chrome not found. Run `mix surf_board.install` or set SURF_BOARD_CHROME_URL."
       )}
    end
  end

  # ----- Connect to a Chrome you don't manage -----

  @doc """
  Connects to a Chrome instance this doesn't manage — no process to
  spawn, no Supervisor. `:url` is required: a literal ws(s):// DevTools
  URL, or a bare host:port DevTools endpoint (discovered via
  /json/version on first use). Pass `:name` to register the process;
  omitted, you get an anonymous pid back.
  """
  @spec connect(keyword) :: GenServer.on_start()
  def connect(opts) do
    url = Keyword.fetch!(opts, :url)
    start_browser(Keyword.get(opts, :name), fn -> resolve_remote_ws_url(url) end)
  end

  @doc false
  def start_link_connect(opts), do: connect(opts)

  @doc """
  A child spec that connects to `remote_url/0`
  (`SURF_BOARD_CHROME_URL`, or `config :surf_board, :chrome_cdp,
  remote_url: "..."`) instead of spawning a local Chrome, meant to be
  added to a supervision tree in place of (never alongside)
  `child_spec/1`/`{Driver.ChromeCDP, []}` — both register under this
  driver's one default instance name, so wiring up both would leave
  the second to start failing with `:already_started` rather than
  quietly registering an instance `start_session/1` can never reach.
  This driver starts nothing on its own; adding this to a supervisor
  is what actually brings one up.
  """
  def remote_child_spec do
    %{
      id: @default_name,
      start: {__MODULE__, :start_link_connect, [[name: @default_name, url: remote_url()]]}
    }
  end

  @doc false
  def remote_url do
    SurfBoard.Launcher.BrowserPaths.chrome_url() ||
      Application.get_env(:surf_board, :chrome_cdp, []) |> Keyword.get(:remote_url)
  end

  @doc """
  Checks whether this driver's default *connected* instance can
  actually connect — `remote_url/0` resolves to something — without
  starting anything. Returns `:ok | {:error, %SurfBoard.DependencyError{}}`.
  """
  @spec validate_remote() :: :ok | {:error, DependencyError.t()}
  def validate_remote do
    if remote_url() do
      :ok
    else
      {:error,
       DependencyError.exception(
         "No remote_url is set. Set SURF_BOARD_CHROME_URL or " <>
           "config :surf_board, :chrome_cdp, remote_url: \"...\"."
       )}
    end
  end

  @doc false
  def supervisor_name(name), do: Module.concat(name, Supervisor)
  @doc false
  def server_name(name), do: Module.concat(name, Server)

  # ----- Session lifecycle -----
  #
  # Shared by both entry points above — the connection is already a
  # live `Transport.Browser` by the time start_session/2 runs, and everything
  # from here on doesn't care whether it got there by spawning or by
  # connecting.

  @doc """
  Starts a new session against `server` (a pid, or the name a
  `start_link/1`/`connect/1` instance was registered under).

  The work runs in the session's own actor: in `server` it would make
  concurrent session starts queue behind a single mailbox, and in the
  calling process nothing would clean up if it died partway.
  """
  @spec start_session(GenServer.server(), keyword) ::
          {:ok, SurfBoard.Session.t()} | {:error, term}
  def start_session(server, opts) when server != nil and is_list(opts) do
    with {:ok, session} <-
           SessionBringUp.start_session({:browser, server}, build_template(opts), opts) do
      post_start(session, opts)
    end
  end

  @doc """
  Starts a session against this driver's default instance — whichever
  one your application wired up, `child_spec/1` (spawned) or
  `remote_child_spec/0` (connected); both register under the same
  name, so this works either way.
  """
  @spec start_session(keyword) :: {:ok, SurfBoard.Session.t()} | {:error, term}
  def start_session(opts) when is_list(opts) do
    start_session(@default_name, opts)
  end

  # ----- Connection -----

  # `connect/1` and `Supervised` both end up here.
  @doc false
  def start_browser(name, resolve_ws_url) do
    Browser.start_link(
      %Browser.Config{
        driver: __MODULE__,
        socket_mod: WebSocket,
        connect: fn -> open_shared_ws(resolve_ws_url) end,
        context: %{
          # Chrome closes the context itself if the socket is lost.
          open: {"Target.createBrowserContext", %{disposeOnDetach: true}},
          close: "Target.disposeBrowserContext",
          key: "browserContextId"
        }
      },
      name
    )
  end

  defp open_shared_ws(resolve_ws_url) do
    with {:ok, pid} <- CDPClient.connect_ws(resolve_ws_url.()) do
      Process.link(pid)
      {:ok, {:shared, pid}, %{}}
    end
  end

  defp build_template(opts) do
    %SurfBoard.Session{
      id: "chrome-#{System.unique_integer([:positive])}",
      url: "about:blank",
      session_url: "about:blank",
      spec_module: __MODULE__,
      spec: spec(),
      live_view_aware?: Keyword.get(opts, :live_view_aware, false),
      capabilities: Keyword.get(opts, :capabilities, %{}),
      session_opts: Keyword.take(opts, [:base_url, :max_wait_time])
    }
  end

  defp post_start(session, opts) do
    caller = Keyword.get(opts, :owner, self())

    # Forward console + exception events to the test caller's mailbox
    # so Browser.LogChecker.check_logs! can drain them after each operation.
    :ok = CDPClient.subscribe_console_events(session.ws_pid, session.browsing_context, caller)

    if UserAgent.override?(opts) do
      ua =
        opts
        |> UserAgent.resolve(@base_user_agent)
        |> Metadata.append(Keyword.get(opts, :metadata))

      _ = CDPClient.cdp_send(session, "Network.setUserAgentOverride", %{userAgent: ua})
    end

    if window_size = Keyword.get(opts, :window_size) do
      _ = CDPClient.set_window_size(session, window_size[:width], window_size[:height])
    end

    {:ok, session}
  end

  # ----- Per-spec overrides -----

  # touch_scroll uses CDP's Input.synthesizeScrollGesture — referenced
  # via spec().touch_scroll.
  @doc false
  def touch_scroll_impl(%SurfBoard.Element{} = element, x_offset, y_offset) do
    session = SurfBoard.Element.root_session(element)

    case CDPClient.element_location(element) do
      {:ok, _} ->
        CDPClient.cdp_send(session, "Input.synthesizeScrollGesture", %{
          x: 0,
          y: 0,
          xDistance: -x_offset,
          yDistance: -y_offset
        })

        {:ok, nil}

      err ->
        err
    end
  end

  # ----- Internal -----

  # `url` is either a literal ws(s):// DevTools URL, or a bare HTTP
  # endpoint (host:port) that needs /json/version discovery to find
  # the actual webSocketDebuggerUrl.
  defp resolve_remote_ws_url("ws://" <> _ = url), do: url
  defp resolve_remote_ws_url("wss://" <> _ = url), do: url

  defp resolve_remote_ws_url(endpoint) do
    Task.async(fn -> discover_ws_url(endpoint) end) |> Task.await(10_000)
  end

  defp discover_ws_url(endpoint) do
    endpoint = String.trim_trailing(endpoint, "/")

    {:ok, conn} = Mint.HTTP.connect(:http, host(endpoint), port(endpoint))

    {:ok, conn, ref} =
      Mint.HTTP.request(conn, "GET", "/json/version", [{"host", "localhost"}], nil)

    {body, conn} = receive_body!(conn, ref)
    _ = Mint.HTTP.close(conn)

    case Jason.decode(body) do
      {:ok, %{"webSocketDebuggerUrl" => ws_url}} ->
        rewrite_ws_host(ws_url, endpoint)

      {:ok, other} ->
        raise "Chrome /json/version did not include webSocketDebuggerUrl: #{inspect(other)}"

      {:error, _} ->
        raise "Chrome /json/version returned invalid JSON: #{body}"
    end
  end

  defp receive_body!(conn, ref, acc \\ "") do
    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, responses} ->
            {conn, body} =
              Enum.reduce(responses, {conn, acc}, fn
                {:data, ^ref, data}, {c, a} -> {c, a <> data}
                {:done, ^ref}, {c, a} -> {c, a}
                _, {c, a} -> {c, a}
              end)

            if Enum.any?(responses, &match?({:done, ^ref}, &1)) do
              {body, conn}
            else
              receive_body!(conn, ref, body)
            end

          :unknown ->
            receive_body!(conn, ref, acc)

          {:error, _conn, reason, _} ->
            raise "Chrome /json/version request failed: #{inspect(reason)}"
        end
    after
      5_000 -> raise "Chrome /json/version timed out"
    end
  end

  defp host(endpoint) do
    case String.split(endpoint, ":") do
      [h | _] -> h
      _ -> endpoint
    end
  end

  defp port(endpoint) do
    case String.split(endpoint, ":") do
      [_, p] -> String.to_integer(p)
      _ -> 9222
    end
  end

  defp rewrite_ws_host(ws_url, endpoint) do
    uri = URI.parse(ws_url)
    URI.to_string(%{uri | host: host(endpoint), port: port(endpoint)})
  end
end
