defmodule SurfBoard.Clients.CDP.SessionBringUp do
  @moduledoc false

  # CDP session bring-up, shared by ChromeCDP and Lightpanda. They
  # differ in the socket (shared, or one per session), which their
  # `Transport.Browser` knows about.
  #
  # NOT a generic "any protocol" bring-up module — every step here
  # (folding the acquired connection into a session template, the
  # bootstrap/page-lifecycle/frame-tracking init sequence) is CDP-
  # specific. BiDi does its own bring-up entirely inline, because its
  # bring-up genuinely doesn't share this shape.

  alias SurfBoard.Clients.CDP.Acquire
  alias SurfBoard.Clients.CDP.Client, as: CDPClient
  alias SurfBoard.Clients.CDP.Wire
  alias SurfBoard.Transport.{Actor, WebSocket}

  @doc """
  Starts the session's actor, which joins `socket`'s browser, opens a tab
  and folds the result into `template`. Then runs the standard CDP init
  sequence (page lifecycle, bootstrap, frame tracking).

  `template.capabilities` (user-supplied) is left untouched.
  `template.driver_state` is treated as the driver's fixed, vendor-level
  defaults (e.g. Lightpanda's `needs_xpath_polyfill?`); `acquired.driver_state`
  is merged on top, winning on conflicts — this per-session acquisition
  step's own findings (target id, flat-session routing, …).

  Returns `{:ok, %SurfBoard.Session{}}` ready for callers to use.
  """
  @spec start_session(
          {:browser, GenServer.server()} | {:per_session, String.t()},
          SurfBoard.Session.t(),
          keyword
        ) :: {:ok, SurfBoard.Session.t()} | {:error, term}
  def start_session(socket, template, opts) do
    with {:ok, session} <-
           Actor.start_link(
             config: %Actor.Config{socket: {WebSocket, socket}, load: :buffer, wire: Wire},
             acquire: &open_session(&1, &2, template),
             owner: Keyword.get(opts, :owner, self())
           ) do
      :ok = CDPClient.enable_page_lifecycle_events(session)
      :ok = CDPClient.install_bootstrap(session)
      :ok = CDPClient.enable_frame_tracking(session)
      {:ok, session}
    end
  end

  # Runs in the actor.
  defp open_session(ws_pid, context, template) do
    with {:ok, acquired} <- Acquire.open_tab(ws_pid, context) do
      session = %{
        template
        | ws_pid: ws_pid,
          browsing_context: acquired.session_id,
          driver_state: Map.merge(template.driver_state, acquired.driver_state)
      }

      {:ok, session, acquired.teardown}
    end
  end
end
