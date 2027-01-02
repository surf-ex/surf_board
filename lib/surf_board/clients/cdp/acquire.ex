defmodule SurfBoard.Clients.CDP.Acquire do
  @moduledoc false

  # Creates what a CDP session needs in the browser, over a WebSocket
  # that's already open. There are two shapes, one per kind of socket:
  #
  #   * `shared_ws/1` — the socket serves many sessions
  #     (Driver.ChromeCDP). Needs its own fresh BrowserContext first, so
  #     sessions on the same socket don't see each other's state;
  #     teardown disposes that context, which kills its targets, and
  #     leaves the socket alone.
  #   * `fresh_ws/1` — the socket serves just this session
  #     (Driver.Lightpanda). No BrowserContext step, and no teardown:
  #     closing the socket takes the target with it.
  #
  # Both run inside the session's `Transport.Actor`, as the `acquire`
  # step `SessionBringUp.start_session/4` hands it, so the actor already
  # watches the owner by the time there's anything to clean up.

  alias SurfBoard.Clients.CDP.Client, as: CDPClient
  alias SurfBoard.Transport.DriverState
  alias SurfBoard.Transport.WebSocket

  @typedoc """
    * `:session_id`   — the CDP flat-session sessionId (routing key)
    * `:teardown`     — undoes the acquisition, or `nil` if closing the
                        socket is enough
    * `:driver_state` — becomes the session's `driver_state`
  """
  @type acquired :: %{
          session_id: String.t(),
          teardown: (-> any) | nil,
          driver_state: DriverState.t()
        }

  @doc """
  Acquires a session on a shared, long-lived WebSocket: creates a
  fresh BrowserContext, creates a Target inside it, attaches (flat
  session). Teardown disposes the BrowserContext, leaving `ws_pid`
  itself alone.
  """
  @spec shared_ws(pid) :: {:ok, acquired} | {:error, term}
  def shared_ws(ws_pid) do
    with {:ok, %{"browserContextId" => ctx_id}} <-
           WebSocket.send_sync(ws_pid, "Target.createBrowserContext", %{}) do
      case create_and_attach(ws_pid, %{browserContextId: ctx_id}) do
        {:ok, target_id, session_id} ->
          teardown = fn ->
            WebSocket.unsubscribe_all(ws_pid, session_id)
            CDPClient.dispose_browser_context(ws_pid, ctx_id)
          end

          {:ok,
           %{
             session_id: session_id,
             teardown: teardown,
             driver_state: %DriverState{
               target_id: target_id,
               browser_context_id: ctx_id,
               flat_session_id?: true,
               shared_connection?: true
             }
           }}

        err ->
          CDPClient.dispose_browser_context(ws_pid, ctx_id)
          err
      end
    end
  end

  @doc """
  Acquires a session on a WebSocket that serves just this session:
  creates a Target, attaches (flat session).
  """
  @spec fresh_ws(pid) :: {:ok, acquired} | {:error, term}
  def fresh_ws(ws_pid) do
    with {:ok, target_id, session_id} <- create_and_attach(ws_pid, %{}) do
      {:ok,
       %{
         session_id: session_id,
         teardown: nil,
         driver_state: %DriverState{target_id: target_id, flat_session_id?: true}
       }}
    end
  end

  defp create_and_attach(ws_pid, params) do
    params = Map.put(params, :url, "about:blank")

    with {:ok, %{"targetId" => target_id}} <-
           WebSocket.send_sync(ws_pid, "Target.createTarget", params),
         {:ok, session_id} <- CDPClient.attach_to_target(ws_pid, target_id) do
      {:ok, target_id, session_id}
    end
  end
end
