defmodule SurfBoard.Integration.FirefoxTest do
  @moduledoc """
  What's particular to `Driver.Firefox`: a pool of Firefoxes, a
  user context per session, and recovery when Firefox's socket is lost.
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

  describe "with several instances" do
    test "concurrent sessions each get focus, blur and change events" do
      start_supervised!({Firefox, name: Several, instances: 2})

      logs =
        1..6
        |> Task.async_stream(
          fn n ->
            {:ok, session} = Firefox.start_session(Several, [])
            visit(session, "/index.html")

            execute_script(session, """
            window.log = [];
            const input = document.querySelector('#the-input');
            for (const e of ['focus', 'change', 'blur'])
              input.addEventListener(e, () => log.push(e));
            return null;
            """)

            click(session, Query.css("#the-input"))
            send_keys(session, ["visitor #{n}", :tab])
            result = js(session, "return [log.join(' '), document.querySelector('#the-input').value];")
            SurfBoard.end_session(session)
            {n, result}
          end,
          max_concurrency: 6,
          timeout: 40_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert logs == for(n <- 1..6, do: {n, ["focus change blur", "visitor #{n}"]})
    end

    test "a session survives another instance's crash, and the crashed one comes back" do
      start_supervised!({Firefox, name: Crashing, instances: 2})
      {:ok, survivor} = Firefox.start_session(Crashing, [])
      {:ok, victim} = Firefox.start_session(Crashing, [])
      assert survivor.ws_pid != victim.ws_pid

      actor = Process.monitor(victim.pid)
      Process.exit(victim.ws_pid, :kill)
      assert_receive {:DOWN, ^actor, :process, _, _}, 5_000

      {:ok, replacement} = Firefox.start_session(Crashing, [])

      for session <- [survivor, replacement] do
        visit(session, "/index.html")
        assert page_title(session) == "SurfBoard Fixture"
      end
    end
  end

  test "start_session waits for a free Firefox, up to :pool_timeout" do
    start_supervised!({Firefox, name: Busy, pool_timeout: 1_000})
    {:ok, first} = Firefox.start_session(Busy, [])
    assert {:error, :no_free_firefox} = Firefox.start_session(Busy, [])

    test = self()
    second = Task.async(fn -> Firefox.start_session(Busy, owner: test) end)
    refute Task.yield(second, 200)
    SurfBoard.end_session(first)
    assert {:ok, {:ok, _session}} = Task.yield(second, 5_000)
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
    firefox = Process.whereis(Firefox.server_name(Firefox.default_name(), 1))

    Process.exit(session.ws_pid, :kill)
    assert_receive {:DOWN, ^actor, :process, _, _}, 5_000

    with_session([], fn session ->
      visit(session, "/index.html")
      assert page_title(session) == "SurfBoard Fixture"
    end)

    assert Process.whereis(Firefox.server_name(Firefox.default_name(), 1)) != firefox
  end

  test "stopping an instance removes its process and profile" do
    {:ok, sup} = Firefox.start_link(name: MyFirefox)
    {:ok, _session} = Firefox.start_session(MyFirefox, [])
    %{os_pid: os_pid, profile_dir: dir} = :sys.get_state(Firefox.server_name(MyFirefox, 1))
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
