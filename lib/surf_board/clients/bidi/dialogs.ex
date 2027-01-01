defmodule SurfBoard.Clients.BiDi.Dialogs do
  @moduledoc false

  # BiDi dialog handling. Uses `browsingContext.userPromptOpened`
  # events and `browsingContext.handleUserPrompt` to reply.
  # Orchestration lives in Dialogs.Flow; this module supplies the
  # 3 protocol primitives.

  @behaviour SurfBoard.Clients.Dialogs

  alias SurfBoard.Clients.BiDi.{Commands, ResponseParser}
  alias SurfBoard.Transport.WebSocketClient
  alias SurfBoard.Clients.Dialogs.Flow
  alias SurfBoard.Session

  @impl true
  def accept_alert(session, fun), do: run(session, fun, true, nil)

  @impl true
  def accept_confirm(session, fun), do: run(session, fun, true, nil)

  @impl true
  def accept_prompt(session, text, fun), do: run(session, fun, true, text)

  @impl true
  def dismiss_confirm(session, fun), do: run(session, fun, false, nil)

  @impl true
  def dismiss_prompt(session, fun), do: run(session, fun, false, nil)

  defp run(session, fun, accept, prompt_text),
    do: Flow.run(flow(), session, accept, prompt_text, fun)

  defp flow do
    %Flow{
      subscribe: &subscribe/1,
      await_event: &await_event/2,
      reply: &reply/3
    }
  end

  defp subscribe(%Session{ws_pid: ws_pid, browsing_context: ctx}) do
    # Scope to the session's browsing context so a sibling test's
    # dialog can't land in our handler. chromium-bidi makes the
    # session.subscribe call idempotent.
    {sub_method, sub_params} =
      Commands.subscribe(["browsingContext.userPromptOpened"], [ctx])

    WebSocketClient.send_command(ws_pid, sub_method, sub_params)
    WebSocketClient.subscribe(ws_pid, "browsingContext.userPromptOpened", ctx, self())
  end

  defp await_event(%Session{ws_pid: ws_pid, browsing_context: ctx}, timeout_ms) do
    receive do
      {:v2_event, "browsingContext.userPromptOpened", event} ->
        msg = get_in(event, ["params", "message"]) || ""
        default = get_in(event, ["params", "defaultValue"])
        {msg, default}
    after
      timeout_ms -> {"", nil}
    end
  after
    WebSocketClient.unsubscribe(ws_pid, "browsingContext.userPromptOpened", ctx, self())
  end

  defp reply(%Session{ws_pid: ws_pid, browsing_context: ctx}, accept, effective_text) do
    {m, p} = Commands.handle_user_prompt(ctx, accept, effective_text)
    WebSocketClient.send_command(ws_pid, m, p) |> ResponseParser.check_error()
  end
end
