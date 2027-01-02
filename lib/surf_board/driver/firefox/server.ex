defmodule SurfBoard.Driver.Firefox.Server do
  @moduledoc false

  # Owns one local Firefox process. Firefox speaks WebDriver BiDi
  # itself: it prints its WebSocket URL on
  # stderr once it's listening (on 127.0.0.1, on a port it picks).

  use GenServer
  require Logger

  # Matches Chrome.Server: a cold browser on a busy CI runner is slow.
  @startup_timeout 30_000

  # By default Firefox freezes a page you navigate away from, in case you
  # go back. A script still waiting in it then never answers, so our call
  # hangs until it times out. Destroying the page instead makes Firefox
  # rerun the script in the new one.
  @prefs """
  user_pref("browser.sessionhistory.max_total_viewers", 0);
  """

  defstruct [:port, :os_pid, :bidi_url, :profile_dir, buffer: "", waiting: []]

  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  def start_link(opts \\ []) do
    {start_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, start_opts)
  end

  @doc "Returns Firefox's BiDi WebSocket URL, waiting for it to start if need be."
  def bidi_url(server), do: GenServer.call(server, :bidi_url, @startup_timeout)

  @impl true
  def init(opts) do
    # So a supervisor shutdown runs terminate/2.
    Process.flag(:trap_exit, true)

    firefox =
      Keyword.get_lazy(opts, :firefox_path, &SurfBoard.Launcher.BrowserPaths.firefox_path!/0)

    profile_dir =
      Path.join(
        System.tmp_dir!(),
        "surf_board_firefox_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(profile_dir)
    File.write!(Path.join(profile_dir, "user.js"), @prefs)

    args =
      [
        "--headless",
        "--no-remote",
        "--profile",
        profile_dir,
        "--remote-debugging-port",
        "0"
      ] ++ Keyword.get(opts, :args, [])

    port =
      Port.open(
        {:spawn_executable, to_charlist(wrapper_script())},
        [
          :binary,
          :stream,
          :use_stdio,
          :stderr_to_stdout,
          :exit_status,
          env: [{~c"SURF_BOARD_PROFILE_DIR", to_charlist(profile_dir)}],
          args: [firefox | args]
        ]
      )

    Process.send_after(self(), :startup_timeout, @startup_timeout)
    {:ok, %__MODULE__{port: port, profile_dir: profile_dir}}
  end

  @impl true
  def handle_call(:bidi_url, from, %{bidi_url: nil} = state) do
    {:noreply, %{state | waiting: [from | state.waiting]}}
  end

  def handle_call(:bidi_url, _from, state), do: {:reply, state.bidi_url, state}

  @impl true
  def handle_info({port, {:data, _data}}, %{port: port, bidi_url: url} = state)
      when is_binary(url),
      do: {:noreply, state}

  def handle_info({port, {:data, data}}, %{port: port} = state) do
    buffer = state.buffer <> data

    state = %{
      state
      | buffer: buffer,
        os_pid: state.os_pid || capture(~r/PID: (\d+)\n/, buffer),
        bidi_url: capture(~r{WebDriver BiDi listening on (ws://\S+)\n}, buffer)
    }

    if state.bidi_url do
      Enum.each(state.waiting, &GenServer.reply(&1, state.bidi_url))
      {:noreply, %{state | buffer: "", waiting: []}}
    else
      {:noreply, state}
    end
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.error("Firefox exited with status #{status}: #{state.buffer}")
    {:stop, {:firefox_exit, status}, state}
  end

  def handle_info(:startup_timeout, %{bidi_url: nil} = state) do
    Logger.error("Firefox did not start within #{@startup_timeout}ms: #{state.buffer}")
    {:stop, :startup_timeout, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    try do
      Port.close(state.port)
    catch
      :error, :badarg -> :ok
    end

    if state.os_pid, do: System.cmd("kill", ["-9", state.os_pid], stderr_to_stdout: true)
    File.rm_rf(state.profile_dir)
    :ok
  end

  defp capture(regex, buffer) do
    case Regex.run(regex, buffer) do
      [_, match] -> match
      nil -> nil
    end
  end

  defp wrapper_script do
    Path.absname("priv/run_command.sh", Application.app_dir(:surf_board))
  end
end
