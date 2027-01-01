defmodule SurfBoard.Driver.Firefox.PoolTest do
  use ExUnit.Case, async: true

  alias SurfBoard.Driver.Firefox.Pool

  # Instances are only pids to the pool, so plain processes stand in.

  test "lends each instance once, then waits" do
    pool = pool()
    [a, b] = [instance(pool), instance(pool)]
    {h1, {:ok, x}} = borrow(pool)
    {_h2, {:ok, y}} = borrow(pool)
    assert Enum.sort([x, y]) == Enum.sort([a, b])

    waiter = ask(pool)
    refute_receive {^waiter, _}, 50
    stop(h1)
    assert_receive {^waiter, {:ok, ^x}}
  end

  test "serves waiters in order" do
    pool = pool()
    a = instance(pool)
    {h, {:ok, ^a}} = borrow(pool)
    w1 = ask(pool)
    w2 = ask(pool)

    stop(h)
    assert_receive {^w1, {:ok, ^a}}
    refute_receive {^w2, _}, 50
    stop(w1)
    assert_receive {^w2, {:ok, ^a}}
  end

  test "times out, and doesn't lend to a caller that gave up" do
    pool = pool(50)
    a = instance(pool)
    {h, _} = borrow(pool)
    waiter = ask(pool)
    assert_receive {^waiter, {:error, :no_free_firefox}}, 500

    stop(h)
    assert {_, {:ok, ^a}} = borrow(pool)
  end

  test "a waiter that exits loses its place" do
    pool = pool()
    a = instance(pool)
    {h, _} = borrow(pool)
    gone = ask(pool)
    stop(gone)
    next = ask(pool)

    stop(h)
    assert_receive {^next, {:ok, ^a}}
  end

  test "hand_over ties the loan to the new holder" do
    pool = pool()
    a = instance(pool)
    session = spawn(fn -> Process.sleep(:infinity) end)
    {h, _} = borrow(pool)
    :ok = Pool.hand_over(pool, a, session)

    stop(h)
    waiter = ask(pool)
    refute_receive {^waiter, _}, 50
    stop(session)
    assert_receive {^waiter, {:ok, ^a}}
  end

  test "handing over to a process that's already gone returns the instance" do
    pool = pool()
    a = instance(pool)
    dead = spawn(fn -> :ok end)
    stop(dead)
    {_h, _} = borrow(pool)
    :ok = Pool.hand_over(pool, a, dead)
    assert {_, {:ok, ^a}} = borrow(pool)
  end

  test "checkin returns the instance while its holder lives on" do
    pool = pool()
    a = instance(pool)
    {_h, _} = borrow(pool)
    :ok = Pool.checkin(pool, a)
    assert {_, {:ok, ^a}} = borrow(pool)
  end

  test "drops a dead instance, free or lent, and serves waiters from its replacement" do
    pool = pool()
    idle = instance(pool)
    stop(idle)
    lent = instance(pool)
    {h, {:ok, ^lent}} = borrow(pool)
    stop(lent)
    waiter = ask(pool)
    # The dead instance's holder exiting mustn't put it back.
    stop(h)
    refute_receive {^waiter, _}, 50

    replacement = instance(pool)
    assert_receive {^waiter, {:ok, ^replacement}}
  end

  defp pool(timeout \\ 5_000) do
    name = :"pool#{System.unique_integer([:positive])}"
    start_supervised!({Pool, {name, timeout}}, id: name)
    name
  end

  defp instance(pool) do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    Pool.ready(pool, pid)
    pid
  end

  # Asks from a process of its own, which then holds on to the loan.
  defp ask(pool) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {self(), Pool.checkout(pool)})
        Process.sleep(:infinity)
      end)

    # So that successive asks queue in order.
    wait_until_asked(pool, pid)
    pid
  end

  defp borrow(pool) do
    pid = ask(pool)
    assert_receive {^pid, result}, 1_000
    {pid, result}
  end

  defp wait_until_asked(pool, pid) do
    state = :sys.get_state(pool)
    waiting? = Enum.any?(state.waiting, fn {_, {caller, _}, _} -> caller == pid end)

    unless waiting? or
             (match?({:status, :waiting}, Process.info(pid, :status)) and
                asked?(pid)) do
      wait_until_asked(pool, pid)
    end
  end

  # Asleep for good means it has its answer.
  defp asked?(pid) do
    match?({:current_function, {Process, :sleep, 1}}, Process.info(pid, :current_function))
  end

  defp stop(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}
  end
end
