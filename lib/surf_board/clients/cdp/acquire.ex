defmodule SurfBoard.Clients.CDP.Acquire do
  @moduledoc false

  # Creates what a CDP session needs in the browser, over a WebSocket
  # that's already open: a Target, in the session's own BrowserContext
  # if it has one, attached to as a flat session.
  #
  # Runs inside the session's `Transport.Actor`. Nothing here cleans up
  # the Target: it goes with its context, which `Transport.Browser`
  # closes, or with the session's own socket.

  alias SurfBoard.Clients.CDP.Client, as: CDPClient
  alias SurfBoard.Transport.DriverState
  alias SurfBoard.Transport.WebSocket

  @typedoc """
    * `:session_id`   — the CDP flat-session sessionId (routing key)
    * `:teardown`     — undoes what outlives the Target, or `nil`
    * `:driver_state` — becomes the session's `driver_state`
  """
  @type acquired :: %{
          session_id: String.t(),
          teardown: (-> any) | nil,
          driver_state: DriverState.t()
        }

  @doc """
  Opens a tab on `ws_pid`. With a `context` the socket is shared with
  other sessions, so the tab opens there, and the session's event
  subscriptions are removed from the socket when it ends. With `nil`
  the socket is the session's own.
  """
  @spec open_tab(pid, String.t() | nil) :: {:ok, acquired} | {:error, term}
  def open_tab(ws_pid, context) do
    params =
      if context,
        do: %{url: "about:blank", browserContextId: context},
        else: %{url: "about:blank"}

    with {:ok, %{"targetId" => target_id}} <-
           WebSocket.send_sync(ws_pid, "Target.createTarget", params),
         {:ok, session_id} <- CDPClient.attach_to_target(ws_pid, target_id) do
      {:ok,
       %{
         session_id: session_id,
         teardown: context && fn -> WebSocket.unsubscribe_all(ws_pid, session_id) end,
         driver_state: %DriverState{
           target_id: target_id,
           browser_context_id: context,
           flat_session_id?: true,
           shared_connection?: context != nil
         }
       }}
    end
  end
end
