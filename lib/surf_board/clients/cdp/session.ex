defmodule SurfBoard.Clients.CDP.Session do
  @moduledoc false

  # Starts a CDP session: what ChromeCDP and Lightpanda have in common.
  # They differ in whether sessions share a socket, which their
  # `Transport.Browser` knows about, and in the template and the setup
  # that follows, which stay in the driver. Firefox is the only BiDi
  # driver, so it has its own version inline.

  alias SurfBoard.Clients.CDP.Client, as: CDPClient
  alias SurfBoard.Clients.CDP.Wire
  alias SurfBoard.Transport.{Actor, DriverState, WebSocket}

  @doc """
  Starts the session's actor, which connects, opens a tab and fills in
  `template`. Then runs the standard CDP init sequence (page lifecycle,
  bootstrap, frame tracking).

  `connect_to` is the browser to start it in, or the address of one that
  has no `Transport.Browser`.

  `template.driver_state` holds the driver's fixed defaults. What the new
  tab brings (target id, flat-session routing, …) is merged on top and
  wins on conflicts.
  """
  @spec start(Actor.Config.connect_to(), SurfBoard.Session.t(), keyword) ::
          {:ok, SurfBoard.Session.t()} | {:error, term}
  def start(connect_to, template, opts) do
    config = %Actor.Config{
      connect_to: connect_to,
      socket_mod: WebSocket,
      load: :buffer,
      wire: Wire
    }

    with {:ok, session} <-
           Actor.start_link(
             config: config,
             acquire: &open_tab(&1, &2, template),
             owner: Keyword.get(opts, :owner, self())
           ) do
      :ok = CDPClient.enable_page_lifecycle_events(session)
      :ok = CDPClient.install_bootstrap(session)
      :ok = CDPClient.enable_frame_tracking(session)
      {:ok, session}
    end
  end

  # Runs in the actor. With a `context` the socket is shared with other
  # sessions; with `nil` it's this session's own. Nothing here closes the
  # tab: it goes with its context, which `Transport.Browser` closes, or
  # with the session's own socket. On a shared socket the session's event
  # subscriptions would stay, so the teardown removes those.
  defp open_tab(ws_pid, context, template) do
    params =
      if context,
        do: %{url: "about:blank", browserContextId: context},
        else: %{url: "about:blank"}

    with {:ok, %{"targetId" => target_id}} <-
           WebSocket.send_sync(ws_pid, "Target.createTarget", params),
         {:ok, session_id} <- CDPClient.attach_to_target(ws_pid, target_id) do
      tab_state = %DriverState{
        target_id: target_id,
        browser_context_id: context,
        flat_session_id?: true,
        shared_connection?: context != nil
      }

      session = %{
        template
        | ws_pid: ws_pid,
          browsing_context: session_id,
          driver_state: Map.merge(template.driver_state, tab_state)
      }

      {:ok, session, context && fn -> WebSocket.unsubscribe_all(ws_pid, session_id) end}
    end
  end
end
