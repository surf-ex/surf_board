defmodule SurfBoard.Integration.OsProcessCleanupTest do
  @moduledoc """
  Browser processes and their files must not outlive the server that
  launched them.
  """
  use SurfBoard.Integration.SessionCase, async: false

  alias SurfBoard.Driver.Chrome.Server, as: ChromeServer
  alias SurfBoard.Driver.Firefox.Server, as: FirefoxServer

  @moduletag skip_test_session: true

  @tag :chrome_cdp
  test "a supervised Chrome server removes its process and profile on shutdown" do
    {:ok, sup} = Supervisor.start_link([ChromeServer], strategy: :one_for_one)
    [{_, server, _, _}] = Supervisor.which_children(sup)
    _ = ChromeServer.ws_url(server)
    %{os_pid: os_pid, user_data_dir: dir} = :sys.get_state(server)
    assert File.dir?(dir)

    Supervisor.stop(sup)

    refute File.exists?(dir)
    assert eventually(fn -> not os_alive?(os_pid) end)
  end

  # As when the VM exits without stopping its supervisors: terminate/2
  # never runs, and the port just closes.
  for {server, url, dir, tag} <- [
        {ChromeServer, :ws_url, :user_data_dir, :chrome_cdp},
        {FirefoxServer, :bidi_url, :profile_dir, :firefox}
      ] do
    @tag tag
    test "#{inspect(server)}'s process and profile go even if it's killed outright" do
      {:ok, server} = GenServer.start(unquote(server), [])
      _ = apply(unquote(server), unquote(url), [server])
      %{unquote(dir) => dir, os_pid: os_pid} = :sys.get_state(server)
      assert File.dir?(dir)

      Process.exit(server, :kill)

      assert eventually(fn -> not os_alive?(os_pid) and not File.exists?(dir) end)
      # Nothing left running that would write it again.
      Process.sleep(500)
      refute File.exists?(dir)
    end
  end

  defp os_alive?(os_pid) do
    {out, _} = System.cmd("ps", ["-o", "stat=", "-p", to_string(os_pid)])
    # a zombie is dead, just not yet reaped by its (re)parent
    out != "" and not String.starts_with?(out, "Z")
  end

  defp eventually(fun, tries \\ 40) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(50)
        eventually(fun, tries - 1)
    end
  end
end
