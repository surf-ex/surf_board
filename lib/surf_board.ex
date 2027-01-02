defmodule SurfBoard do
  @moduledoc """
  A concurrent browser automation library — feature testing, and scraping
  or automating pages outside ExUnit.

  ## Configuration

  SurfBoard supports the following options:

  * `:screenshot_dir` - The directory to store screenshots.
  * `:max_wait_time` - The amount of time that SurfBoard should wait to find an element on the page. (defaults to `3_000`)
  * `:js_errors` - if SurfBoard should re-throw JavaScript errors in elixir (defaults to true).
  * `:js_logger` - IO device where JavaScript console logs are written to. Defaults to :stdio. This option can also be set to a file or any other io device. You can disable JavaScript console logging by setting this to `nil`.

  ## Starting a session

  There's no central dispatcher — one driver module per browser,
  each a self-contained OTP module:

    * `SurfBoard.Driver.ChromeCDP` — real Chrome/Chromium via the
      DevTools Protocol. `start_link/1` spawns and owns a local Chrome
      process; `connect/1` connects to one you don't manage (a `ws://`
      URL, or `SURF_BOARD_CHROME_URL`).
    * `SurfBoard.Driver.Firefox` — real Firefox over WebDriver BiDi.
      `start_link/1` spawns and owns a local Firefox. One session at a
      time, so not for `async: true` tests.
    * `SurfBoard.Driver.Lightpanda` — a lightweight headless browser.
      `start_link/1` spawns and owns a shared local instance every
      session shares; `connect_session/2` connects to a Lightpanda
      instance this library never launches.

  None of them start anything on their own — nothing about loading
  this library depends on Chrome/Lightpanda being installed, only on
  actually adding a driver to a supervision tree once, the same way
  you'd add any other child (a Repo, a PubSub, ...): bare
  `SurfBoard.Driver.ChromeCDP` in a children list resolves to its
  `child_spec/1` callback, which spawns and registers *the* default
  instance. Not every entry point has a persistent instance to hold —
  `Driver.Lightpanda.connect_session/2` dials fresh per session, so
  there's no child spec for it at all:

  ```
  # in your application's own Supervisor (or a script's, via
  # Supervisor.start_link/2 directly, if there's no application of its own)
  children = [
    SurfBoard.Driver.ChromeCDP
    # ...
  ]
  ```

  Then, from anywhere:

  ```
  {:ok, session} = SurfBoard.Driver.ChromeCDP.start_session([])
  ```

  To own your own instance instead of using a driver's shared default
  (e.g. a test suite launching and owning a second, independent Chrome):

  ```
  {:ok, _sup} = SurfBoard.Driver.ChromeCDP.start_link(name: MyApp.TestChrome)
  {:ok, session} = SurfBoard.Driver.ChromeCDP.start_session(MyApp.TestChrome, [])
  ```

  Or connect to a browser you don't manage:

  ```
  {:ok, pid} = SurfBoard.Driver.ChromeCDP.connect(url: "ws://localhost:9222/...")
  {:ok, session} = SurfBoard.Driver.ChromeCDP.start_session(pid, [])
  ```

  `Driver.ChromeCDP` also has a `remote_child_spec/0` for applications
  that want the library-wide default to connect rather than spawn —
  both register under the same default-instance name, so wire up one
  or the other, not both (the second to start would fail with
  `:already_started`).

  ## Session options

  Every driver's `start_session/1` (or `/2` for the ones that take an
  explicit instance) accepts:

    * `:user_agent` — replace this session's User-Agent. Not on Lightpanda; see
      below.
    * `:window_size` — `[width: w, height: h]`.
    * `:live_view_aware` — opt in to LiveView `phx-*` patch-classification
      on click/fill_in and connect-awaiting on visit. Off by default for
      every driver. See the moduledoc's "LiveView awareness" note.
    * `:metadata` — BEAM sandbox metadata, appended to the User-Agent so
      DB-backed tests can find the sandbox owner. Composes with a custom
      User-Agent, which becomes the base.

  `Driver.Lightpanda.connect_session/2` requires a `ws_url` first argument.

  ## Setting the User-Agent

  For most cases set it once, in config — this works on **every** driver:

  ```
  config :surf_board, user_agent: "MyScraper/1.0 (+https://example.com/bot)"
  ```

  Pass `:user_agent` to `start_session/1` only when sessions need
  *different* User-Agents at the same time (mobile vs desktop, say):

  ```
  {:ok, mobile} = SurfBoard.Driver.ChromeCDP.start_session(user_agent: "…iPhone…")
  {:ok, desktop} = SurfBoard.Driver.ChromeCDP.start_session([])
  ```

  Lightpanda sets its User-Agent per process rather than per session, so
  it can honour the config but not that option — passing it there logs a
  warning. Lightpanda also accepts
  `config :surf_board, lightpanda_user_agent_suffix: "MyScraper/1.0"`, which
  appends to `Lightpanda/X.Y` instead of replacing it.

  ## Multiple sessions

  Each session runs in its own browser so that each test runs in isolation.
  Because of this isolation multiple sessions can be created for a test:

  ```
  @message_field Query.text_field("Share Message")
  @share_button Query.button("Share")
  @message_list Query.css(".messages")

  test "That multiple sessions work" do
    {:ok, user1} = SurfBoard.Driver.ChromeCDP.start_session([])
    user1
    |> visit("/page.html")
    |> fill_in(@message_field, with: "Hello there!")
    |> click(@share_button)

    {:ok, user2} = SurfBoard.Driver.ChromeCDP.start_session([])
    user2
    |> visit("/page.html")
    |> fill_in(@message_field, with: "Hello yourself")
    |> click(@share_button)

    assert user1 |> find(@message_list) |> List.last |> text == "Hello yourself"
    assert user2 |> find(@message_list) |> List.first |> text == "Hello there"
  end
  ```
  """

  use Application

  alias SurfBoard.Session
  alias SurfBoard.Transport.{Browser, Protocol}

  @doc false
  def start(_type, _args) do
    SurfBoard.Transport.Timing.setup()

    Supervisor.start_link([], strategy: :one_for_one, name: SurfBoard.Supervisor)
  end

  @doc """
  Starts a session in a running browser, whichever driver it uses.

  `browser` is the name (or pid) it was started under:

      {:ok, _} = SurfBoard.Driver.ChromeCDP.start_link(name: MyApp.Chrome)
      {:ok, session} = SurfBoard.start_session(MyApp.Chrome, window_size: [width: 800, height: 600])

  Options are the driver's own `start_session/2` options.
  """
  @spec start_session(GenServer.server(), keyword) :: {:ok, Session.t()} | {:error, term}
  def start_session(browser, opts \\ []), do: Browser.driver(browser).start_session(browser, opts)

  @doc """
  The sessions open in `browser`. One that's still starting isn't
  included until it's ready.
  """
  @spec sessions(GenServer.server()) :: [Session.t()]
  def sessions(browser), do: Browser.sessions(browser)

  @doc """
  Ends every session in `browser`, including any still starting. The
  browser keeps running.
  """
  @spec end_sessions(GenServer.server()) :: :ok
  def end_sessions(browser) do
    browser
    |> Browser.actors()
    |> Task.async_stream(&Protocol.stop(%Session{pid: &1}),
      max_concurrency: 16,
      timeout: :infinity
    )
    |> Stream.run()
  end

  @doc """
  Ends a browser session.
  """
  @spec end_session(Session.t()) :: :ok | {:error, any}
  def end_session(%Session{} = session) do
    # Every driver's end_session/1 was identical (Protocol.stop/1, no
    # driver-specific teardown) — call it directly so ending a session
    # never needs to know which driver started it.
    result = Protocol.stop(session)

    # Drain any in-flight WebSocket events that arrived after session
    # teardown. Without this, :v2_event messages linger in the test
    # process mailbox and can interfere with the next session.
    drain_v2_events()
    result
  end

  defp drain_v2_events do
    receive do
      {:v2_event, _, _} -> drain_v2_events()
    after
      0 -> :ok
    end
  end
end
