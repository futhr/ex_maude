defmodule ExMaude.DispatchTest do
  @moduledoc false

  use ExUnit.Case, async: true

  alias ExMaude.{Dispatch, Error}

  defmodule Echo do
    @moduledoc false
    use GenServer

    @impl GenServer
    def init(state), do: {:ok, state}

    @impl GenServer
    def handle_call({:stop, _, _}, _, state), do: {:stop, {:shutdown, :gone}, state}
    def handle_call(message, _, state), do: {:reply, message, state}
  end

  defp from, do: {self(), make_ref()}

  defp dead_caller do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    receive do: ({:DOWN, ^ref, _, _, _} -> {pid, make_ref()})
  end

  test "the budget is the smaller of the timeout and the remaining deadline" do
    now = System.monotonic_time(:millisecond)
    assert {:ok, %{budget: 100, timeout: 100}} = Dispatch.new(100)
    assert {:ok, %{budget: 100}} = Dispatch.new(100, now + 60_000)
    assert {:ok, %{budget: budget, timeout: 60_000}} = Dispatch.new(60_000, now + 1_000)
    assert budget in 900..1_000
  end

  test "an expired deadline is reported as never dispatched" do
    now = System.monotonic_time(:millisecond)

    for {timeout, deadline} <- [{50, now}, {50, now - 10}, {0, :none}] do
      assert {:error, %Error{type: :timeout, details: details}} = Dispatch.new(timeout, deadline)
      assert details == %{timeout_ms: timeout, dispatched: false}
    end
  end

  test "a malformed deadline is a validation error" do
    for deadline <- [nil, 1.5, "soon", :infinity] do
      assert {:error, %Error{type: :validation}} = Dispatch.new(50, deadline)
    end
  end

  test "admission narrows the budget and refuses expired or abandoned requests" do
    {:ok, request} = Dispatch.new(5_000)
    assert {:ok, %{budget: budget}} = Dispatch.admit(request, from())
    assert budget in 1..5_000

    expired = %{request | expires_at: System.monotonic_time(:millisecond)}
    assert {:error, :dispatch_expired} = Dispatch.admit(expired, from())
    assert {:error, :caller_lost} = Dispatch.admit(request, dead_caller())
  end

  test "settlement accepts a result only while the caller can still see it" do
    {:ok, request} = Dispatch.new(5_000)
    now = System.monotonic_time(:millisecond)
    assert :ok = Dispatch.settle(request, from())
    # Expired, but the caller is still inside its grace period.
    assert :ok = Dispatch.settle(%{request | expires_at: now}, from())

    assert {:error, :late_completion} =
             Dispatch.settle(%{request | expires_at: now - 1_000}, from())

    assert {:error, :caller_lost} = Dispatch.settle(request, dead_caller())
  end

  test "refusals reply only to a caller that is still there" do
    {:ok, request} = Dispatch.new(50)
    state = %ExMaude.Backend.Port{}

    assert {:reply, {:error, %Error{details: %{dispatched: false}}}, ^state} =
             Dispatch.refuse(:dispatch_expired, request, :port, state)

    assert {:noreply, ^state} = Dispatch.refuse(:caller_lost, request, :port, state)
  end

  test "calls carry the request and translate a stopping worker" do
    child = %{id: Echo, start: {GenServer, :start_link, [Echo, nil]}, restart: :temporary}
    server = start_supervised!(child)
    assert {:execute, "x", %{timeout: 100}} = Dispatch.call(server, :execute, "x", 100)
    assert {:error, %Error{type: :pool_error}} = Dispatch.call(server, :stop, nil, 100)
  end

  describe "ExMaude.Maude :deadline_ms" do
    @fake_maude Path.expand("../support/fake_maude.sh", __DIR__)

    setup do
      start_supervised!(
        ExMaude.Pool.child_spec(
          name: :dispatch_deadline_pool,
          worker_module: ExMaude.Backend.Port,
          pool_size: 1,
          pool_max_overflow: 0,
          maude_path: @fake_maude,
          preload_modules: []
        )
      )

      :ok
    end

    defp run(command, deadline, timeout \\ 30_000) do
      ExMaude.Maude.execute(command,
        pool: :dispatch_deadline_pool,
        timeout: timeout,
        deadline_ms: deadline
      )
    end

    test "bounds execution and leaves an expired command unsent" do
      now = System.monotonic_time(:millisecond)
      assert {:ok, _} = run("ok", now + 5_000)

      assert {:error, %Error{type: :timeout, details: %{dispatched: false}}} = run("no", now)
      assert {:error, %Error{type: :timeout}} = run("hang", now + 200)
      assert System.monotonic_time(:millisecond) - now < 3_000
    end

    test "bounds the wait for a worker" do
      worker = ExMaude.Pool.checkout(pool: :dispatch_deadline_pool)
      now = System.monotonic_time(:millisecond)
      assert {:error, %Error{type: :pool_error}} = run("waiting", now + 100)
      assert System.monotonic_time(:millisecond) - now < 2_000
      ExMaude.Pool.checkin(worker, pool: :dispatch_deadline_pool)
    end
  end
end
