defmodule SurfBoard.Driver.Firefox.Pool do
  @moduledoc false

  # Lends out Firefox instances, one session each. When all are busy,
  # callers wait their turn, first come first served.
  #
  # Instances announce themselves with `ready/2` and are monitored, so a
  # crashed one drops out and its restarted replacement joins: the pool
  # never has to know how many there should be.
  #
  # A loan is tied to the process holding it (the caller while it starts
  # the session, then the session's actor) and ends when that exits.

  use GenServer

  defstruct [:timeout, instances: %{}, free: [], loans: %{}, waiting: []]

  def start_link({name, timeout}) do
    GenServer.start_link(__MODULE__, timeout, name: name)
  end

  @doc "Called by an instance, from its own process, once it can be lent out."
  def ready(pool, instance), do: GenServer.cast(pool, {:ready, instance})

  @doc """
  Borrows an instance for the calling process, waiting for one if need
  be. `{:error, :no_free_firefox}` once the pool's timeout has passed.
  """
  def checkout(pool), do: GenServer.call(pool, :checkout, :infinity)

  @doc "Makes `holder` the one whose exit returns `instance`."
  def hand_over(pool, instance, holder),
    do: GenServer.call(pool, {:hand_over, instance, holder})

  @doc "Returns an instance before its holder exits."
  def checkin(pool, instance), do: GenServer.call(pool, {:checkin, instance})

  @impl true
  def init(timeout), do: {:ok, %__MODULE__{timeout: timeout}}

  @impl true
  def handle_cast({:ready, instance}, state) do
    instances = Map.put(state.instances, Process.monitor(instance), instance)
    {:noreply, lend(%{state | instances: instances, free: state.free ++ [instance]})}
  end

  @impl true
  def handle_call(:checkout, {caller, _} = from, state) do
    ref = Process.monitor(caller)
    timer = Process.send_after(self(), {:give_up, ref}, state.timeout)
    {:noreply, lend(%{state | waiting: state.waiting ++ [{ref, from, timer}]})}
  end

  def handle_call({:hand_over, instance, holder}, _from, state) do
    case loan_of(state, instance) do
      # The instance died in the meantime.
      nil ->
        {:reply, :ok, state}

      ref ->
        Process.demonitor(ref, [:flush])
        loans = state.loans |> Map.delete(ref) |> Map.put(Process.monitor(holder), instance)
        {:reply, :ok, %{state | loans: loans}}
    end
  end

  def handle_call({:checkin, instance}, _from, state) do
    {:reply, :ok, end_loan(state, loan_of(state, instance))}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state) do
    {instance, instances} = Map.pop(state.instances, ref)

    cond do
      instance ->
        loan = loan_of(state, instance)
        if loan, do: Process.demonitor(loan, [:flush])

        {:noreply,
         %{
           state
           | instances: instances,
             free: List.delete(state.free, instance),
             loans: Map.delete(state.loans, loan)
         }}

      Map.has_key?(state.loans, ref) ->
        {:noreply, end_loan(state, ref)}

      true ->
        {_waiter, state} = drop_waiter(state, ref)
        {:noreply, state}
    end
  end

  def handle_info({:give_up, ref}, state) do
    case drop_waiter(state, ref) do
      # Served just as the timer fired.
      {nil, state} ->
        {:noreply, state}

      {{_ref, from, _timer}, state} ->
        Process.demonitor(ref, [:flush])
        GenServer.reply(from, {:error, :no_free_firefox})
        {:noreply, state}
    end
  end

  defp lend(%{free: [instance | free], waiting: [{ref, from, timer} | waiting]} = state) do
    Process.cancel_timer(timer)
    GenServer.reply(from, {:ok, instance})
    lend(%{state | free: free, waiting: waiting, loans: Map.put(state.loans, ref, instance)})
  end

  defp lend(state), do: state

  defp end_loan(state, nil), do: state

  # Goes to the front: it's connected already, a spare may not be.
  defp end_loan(state, ref) do
    Process.demonitor(ref, [:flush])
    {instance, loans} = Map.pop(state.loans, ref)
    lend(%{state | loans: loans, free: [instance | state.free]})
  end

  defp loan_of(state, instance) do
    Enum.find_value(state.loans, fn {ref, lent} -> lent == instance && ref end)
  end

  defp drop_waiter(state, ref) do
    case List.keytake(state.waiting, ref, 0) do
      {{_, _, timer} = waiter, waiting} ->
        Process.cancel_timer(timer)
        {waiter, %{state | waiting: waiting}}

      nil ->
        {nil, state}
    end
  end
end
