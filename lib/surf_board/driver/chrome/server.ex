defmodule SurfBoard.Driver.Chrome.Server do
  @moduledoc false

  # Manages a Chrome process launched directly via CDP.
  # Chrome is started with --remote-debugging-port=0 and we parse
  # the DevTools WebSocket URL from its stderr output.

  use GenServer

  require Logger

  defstruct [
    :port,
    :os_pid,
    :ws_url,
    :user_data_dir,
    ready?: false,
    buffer: "",
    calls_awaiting_readiness: []
  ]

  # Time to wait for Chrome to emit its DevTools WebSocket URL. 30s (was
  # 15s) — a cold Chrome on a contended CI runner can take >15s to start,
  # which surfaced as intermittent :startup_timeout failures.
  @startup_timeout 30_000

  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  def start_link(opts \\ []) do
    {start_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, start_opts)
  end

  @doc "Returns the browser-level DevTools WebSocket URL."
  def ws_url(server) do
    GenServer.call(server, :ws_url, @startup_timeout)
  end

  # --- GenServer callbacks ---

  @impl true
  def init(opts) do
    # Without this, a supervisor shutdown skips terminate/2 and leaves
    # Chrome and its profile directory behind.
    Process.flag(:trap_exit, true)

    chrome_path =
      Keyword.get_lazy(opts, :chrome_path, fn ->
        SurfBoard.Launcher.BrowserPaths.chrome_path!()
      end)

    user_data_dir =
      Path.join(
        System.tmp_dir!(),
        # unique_integer alone repeats from one VM to the next.
        "surf_board_chrome_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(user_data_dir)
    args = chrome_args(user_data_dir, opts)

    port =
      Port.open(
        {:spawn_executable, to_charlist(wrapper_script())},
        [
          :binary,
          :stream,
          :use_stdio,
          :stderr_to_stdout,
          :exit_status,
          env: [{~c"SURF_BOARD_PROFILE_DIR", to_charlist(user_data_dir)}],
          args: [chrome_path | args]
        ]
      )

    Process.send_after(self(), :startup_timeout, @startup_timeout)
    {:ok, %__MODULE__{port: port, user_data_dir: user_data_dir}}
  end

  @impl true
  def handle_call(:ws_url, _from, %{ready?: true, ws_url: url} = state) do
    {:reply, url, state}
  end

  def handle_call(:ws_url, from, %{ready?: false} = state) do
    {:noreply, %{state | calls_awaiting_readiness: [from | state.calls_awaiting_readiness]}}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    state = parse_output(state, data)
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.error("Chrome exited with status #{status}")
    {:stop, {:chrome_exit, status}, state}
  end

  def handle_info(:startup_timeout, %{ready?: true} = state), do: {:noreply, state}

  def handle_info(:startup_timeout, %{ready?: false} = state) do
    Logger.error("Chrome did not output DevTools URL within #{@startup_timeout}ms")
    Logger.error("Chrome output so far: #{state.buffer}")
    {:stop, :startup_timeout, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.port, do: catch_port_close(state.port)

    if state.os_pid,
      do: System.cmd("kill", ["-9", to_string(state.os_pid)], stderr_to_stdout: true)

    if state.user_data_dir, do: File.rm_rf(state.user_data_dir)
    :ok
  end

  # --- Internal ---

  defp parse_output(%{ready?: true} = state, _data), do: state

  defp parse_output(state, data) do
    buffer = state.buffer <> data

    cond do
      is_nil(state.os_pid) && String.contains?(buffer, "PID:") ->
        case Regex.run(~r/PID:\s*(\d+)/, buffer) do
          [_, pid_str] ->
            parse_output(%{state | os_pid: String.to_integer(pid_str), buffer: buffer}, "")

          nil ->
            %{state | buffer: buffer}
        end

      String.contains?(buffer, "DevTools listening on") ->
        case Regex.run(~r{DevTools listening on (ws://\S+)}, buffer) do
          [_, ws_url] ->
            state = %{state | ws_url: ws_url, ready?: true, buffer: ""}

            for caller <- state.calls_awaiting_readiness do
              GenServer.reply(caller, ws_url)
            end

            %{state | calls_awaiting_readiness: []}

          nil ->
            %{state | buffer: buffer}
        end

      true ->
        %{state | buffer: buffer}
    end
  end

  defp chrome_args(user_data_dir, opts) do
    base_args = [
      "--remote-debugging-port=0",
      "--no-sandbox",
      # --disable-gpu removed: not needed since Chrome 112, and it forces
      # software rendering in headless which halves CDP throughput.
      "--headless",
      "--user-data-dir=#{user_data_dir}",
      "--disable-background-networking",
      "--disable-background-timer-throttling",
      "--disable-backgrounding-occluded-windows",
      "--disable-renderer-backgrounding",
      "--disable-ipc-flooding-protection",
      "--disable-hang-monitor",
      "--disable-breakpad",
      "--disable-client-side-phishing-detection",
      "--disable-component-update",
      "--disable-default-apps",
      "--disable-extensions",
      "--disable-features=TranslateUI,BlinkGenPropertyTrees,CalculateNativeWinOcclusion,IntensiveWakeUpThrottling",
      "--disable-notifications",
      "--disable-prompt-on-repost",
      "--disable-sync",
      "--disable-dev-shm-usage",
      "--disable-popup-blocking",
      "--enable-features=NetworkService,NetworkServiceInProcess",
      "--enable-automation",
      "--disable-logging",
      "--force-color-profile=srgb",
      "--metrics-recording-only",
      "--no-first-run",
      "--password-store=basic",
      "--use-mock-keychain",
      "--window-size=1280,800"
    ]

    extra_args = Keyword.get(opts, :args, [])
    base_args ++ extra_args
  end

  defp wrapper_script do
    Path.absname("priv/run_command.sh", Application.app_dir(:surf_board))
  end

  defp catch_port_close(port) do
    Port.close(port)
  catch
    :error, :badarg -> :ok
  end
end
