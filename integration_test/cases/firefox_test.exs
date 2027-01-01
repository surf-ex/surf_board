defmodule SurfBoard.Integration.FirefoxTest do
  @moduledoc """
  What's particular to `Driver.Firefox`: one shared Firefox, a user
  context per session, and recovery when Firefox's socket is lost.
  """
  use SurfBoard.Integration.SessionCase, async: false

  alias SurfBoard.Driver.Firefox

  @moduletag :firefox
  @moduletag skip_test_session: true

  test "a session doesn't see an earlier session's cookies or localStorage" do
    with_session([], fn session ->
      visit(session, "/index.html")
      set_cookie(session, "who", "first")
      execute_script(session, "localStorage.setItem('who', 'first'); return null;")
      assert [%{"name" => "who"}] = cookies(session)
    end)

    with_session([], fn session ->
      visit(session, "/index.html")
      assert cookies(session) == []
      assert js(session, "return localStorage.getItem('who');") == nil
    end)
  end

  test "a session sees only its own windows, and closes them when it ends" do
    {:ok, session} = start_test_session(:firefox)
    assert window_handles(session) == [window_handle(session)]

    visit(session, "/index.html")
    execute_script(session, "window.open('/other.html', '_blank'); return null;")
    assert length(window_handles(session)) == 2
    socket = session.ws_pid
    user_context = session.driver_state.browser_context_id
    SurfBoard.end_session(session)

    assert {:ok, %{"contexts" => [_firefox_initial_tab]}} =
             bidi(socket, "browsingContext.getTree")

    {:ok, %{"userContexts" => contexts}} = bidi(socket, "browser.getUserContexts")
    refute Enum.any?(contexts, &(&1["userContext"] == user_context))
  end

  test "a second concurrent session is refused, and allowed once the first ends" do
    {:ok, first} = Firefox.start_session([])
    assert {:error, :session_in_use} = Firefox.start_session([])

    SurfBoard.end_session(first)

    with_session([], fn session -> visit(session, "/index.html") end)
  end

  test "ended sessions leave no subscribers on the socket" do
    {:ok, session} = start_test_session(:firefox)
    socket = session.ws_pid
    visit(session, "/index.html")
    accept_alert(session, &execute_script(&1, "setTimeout(() => alert('hi'), 0); return null;"))
    SurfBoard.end_session(session)

    assert :ets.tab2list(:sys.get_state(socket).subscribers_table) == []
  end

  test ":user_agent, :metadata and :window_size" do
    with_session([user_agent: "Surf/1", window_size: [width: 640, height: 480]], fn session ->
      visit(session, "/index.html")
      assert js(session, "return navigator.userAgent;") == "Surf/1"
      assert js(session, "return window.innerWidth + 'x' + window.innerHeight;") == "640x480"
    end)

    with_session([metadata: %{owner: "me"}], fn session ->
      visit(session, "/index.html")
      user_agent = js(session, "return navigator.userAgent;")
      assert user_agent =~ "Firefox/"
      assert SurfBoard.Launcher.Metadata.extract(user_agent) == %{owner: "me"}
    end)
  end

  test "dialogs, screenshots and the response status" do
    with_session([], fn session ->
      visit(session, "/index.html")
      assert SurfBoard.Browser.status(session) == 200

      message =
        accept_confirm(session, fn s ->
          execute_script(
            s,
            "setTimeout(() => { window.answer = confirm('sure?'); }, 0); return null;"
          )
        end)

      assert message == "sure?"
      assert js(session, "return window.answer;") == true

      assert <<0x89, "PNG", _::binary>> =
               SurfBoard.Clients.BiDi.Client.take_screenshot(session) |> png()
    end)
  end

  test "losing the socket ends the session, then Firefox restarts for the next one" do
    {:ok, session} = start_test_session(:firefox)
    actor = Process.monitor(session.pid)
    firefox = Process.whereis(Firefox.server_name(Firefox.default_name()))

    Process.exit(session.ws_pid, :kill)
    assert_receive {:DOWN, ^actor, :process, _, _}, 5_000

    with_session([], fn session ->
      visit(session, "/index.html")
      assert page_title(session) == "SurfBoard Fixture"
    end)

    assert Process.whereis(Firefox.server_name(Firefox.default_name())) != firefox
  end

  test "stopping an instance removes its process and profile" do
    {:ok, sup} = Firefox.start_link(name: MyFirefox)
    {:ok, _session} = Firefox.start_session(MyFirefox, [])
    %{os_pid: os_pid, profile_dir: dir} = :sys.get_state(Firefox.server_name(MyFirefox))
    assert File.dir?(dir)
    assert processes_using(dir) != []

    Supervisor.stop(sup)

    refute File.exists?(dir)
    assert eventually(fn -> processes_using(dir) == [] and not running?(os_pid) end)
  end

  test "an uncaught JavaScript error raises" do
    with_session([], fn session ->
      visit(session, "/index.html")

      assert_raise SurfBoard.JSError, ~r/boom/, fn ->
        execute_script(session, "setTimeout(() => { throw new Error('boom'); }, 0); return null;")
        Process.sleep(200)
        click(session, Query.css("#the-button"))
      end
    end)
  end

  defp with_session(opts, fun) do
    {:ok, session} = start_test_session(:firefox, opts)

    try do
      fun.(session)
    after
      SurfBoard.end_session(session)
    end
  end

  defp js(session, script) do
    execute_script(session, script, &send(self(), {:js, &1}))
    assert_receive {:js, value}
    value
  end

  defp bidi(socket, method),
    do: SurfBoard.Transport.WebSocketClient.send_command(socket, method, %{})

  defp png({:ok, data}), do: data
  defp png(data), do: data

  defp running?(os_pid) do
    {out, _} = System.cmd("ps", ["-o", "stat=", "-p", os_pid])
    out != "" and not String.starts_with?(out, "Z")
  end

  # Firefox's helper processes carry the profile path in their arguments.
  defp processes_using(dir) do
    {out, _} = System.cmd("ps", ["-A", "-ww", "-o", "args="])
    out |> String.split("\n") |> Enum.filter(&String.contains?(&1, Path.basename(dir)))
  end

  defp eventually(fun, tries \\ 60) do
    fun.() or
      (tries > 0 and
         (
           Process.sleep(50)
           eventually(fun, tries - 1)
         ))
  end
end
