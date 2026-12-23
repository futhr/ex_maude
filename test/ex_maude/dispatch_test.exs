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

    def handle_call({:retire, _, _}, _, state),
      do: {:stop, {:shutdown, :gone}, Dispatch.retiring(:last_reply), state}

    def handle_call(message, _, state), do: {:reply, message, state}

    @impl GenServer
    def terminate(_, _), do: Process.sleep(100)
  end

  defp from, do: {self(), make_ref()}

  # A process identifier of a node that does not exist, in the external
  # format: node name, id, serial and creation.
  defp remote_caller do
    name = "elsewhere@nowhere"

    pid =
      :erlang.binary_to_term(<<131, 88, 119, byte_size(name), name::binary, 7::32, 0::32, 1::32>>)

    true = node(pid) != node()
    {pid, make_ref()}
  end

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

  test "a caller on another node is charged for its wait inside a worker" do
    {:ok, request} = Dispatch.new(1_000)

    # Its clock cannot be read here, so admission starts its budget anew.
    assert {:ok, %{budget: 1_000, expires_at: expires_at}} =
             Dispatch.admit(request, remote_caller())

    assert_in_delta expires_at, System.monotonic_time(:millisecond) + 1_000, 50

    assert %{budget: 700} = waited = Dispatch.waited(request, remote_caller(), 300)
    assert {:ok, %{budget: 700}} = Dispatch.admit(waited, remote_caller())

    assert %{budget: 0} = spent = Dispatch.waited(request, remote_caller(), 1_000)
    assert {:error, :dispatch_expired} = Dispatch.admit(spent, remote_caller())
    assert %{budget: 0} = Dispatch.waited(request, remote_caller(), 5_000)

    # A local caller's expiry counts the wait already.
    assert Dispatch.waited(request, from(), 300) == request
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

    # A caller waits a second past the expiry. A worker stops accepting sooner,
    # so an accepted reply cannot cross the caller giving up.
    assert {:error, :late_completion} =
             Dispatch.settle(%{request | expires_at: now - 500}, from())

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

  test "a retiring worker's reply is returned only once the worker is gone" do
    child = %{id: Echo, start: {GenServer, :start_link, [Echo, nil]}, restart: :temporary}
    server = start_supervised!(child)

    assert :last_reply = Dispatch.call(server, :retire, nil, 1_000)
    refute Process.alive?(server)
  end

  test "an unseen result is reported to its caller as a timeout by a retiring worker" do
    {:ok, request} = Dispatch.new(250)

    assert {:retiring, {:error, %Error{type: :timeout, details: %{timeout_ms: 250}}}} =
             Dispatch.unseen(request)
  end

  describe "never_admitted?/1" do
    defp exit_reason(reason), do: {reason, {GenServer, :call, [self(), :message, 5_000]}}

    test "holds when the worker retired on its own or the call was not delivered" do
      for reason <- [
            {:worker_stopped, :caller_lost},
            {:worker_stopped, :command_timeout},
            {:worker_stopped, :late_completion},
            {:worker_stopped, :response_too_large},
            {:worker_stopped, :health_check_failed},
            {:worker_stopped, {:native_failure, :timeout}},
            {:worker_stopped, {:bridge_failure, :cnode_error}},
            exit_reason(:noproc),
            exit_reason(:nodedown),
            exit_reason({:maude_exit, 1}),
            exit_reason({:cnode_exit, 137}),
            exit_reason({:shutdown, :caller_lost})
          ] do
        assert Dispatch.never_admitted?(reason), inspect(reason)
      end
    end

    test "does not hold when the command may have run" do
      for reason <- [
            exit_reason(:killed),
            exit_reason(:shutdown),
            exit_reason(:normal),
            exit_reason({:nodedown, :other@host}),
            exit_reason({%RuntimeError{message: "crash"}, []}),
            exit_reason({:shutdown, :owner_lost}),
            {:worker_stopped, :owner_lost},
            {:worker_stopped, :gone},
            {:worker_stopped, {:other_failure, :timeout}},
            :timeout,
            :full,
            :noproc
          ] do
        refute Dispatch.never_admitted?(reason), inspect(reason)
      end
    end
  end

  describe "ExMaude.Maude with a worker that retires before admitting the command" do
    @fake_maude Path.expand("../support/fake_maude.sh", __DIR__)
    @retry_pool :dispatch_retry_pool

    setup do
      start_supervised!(
        ExMaude.Pool.child_spec(
          name: @retry_pool,
          worker_module: ExMaude.Backend.Port,
          pool_size: 1,
          pool_max_overflow: 0,
          maude_path: @fake_maude,
          preload_modules: []
        )
      )

      :ok
    end

    defp eventually(fun, attempts \\ 200) do
      cond do
        result = fun.() -> result
        attempts == 0 -> flunk("condition never held")
        true -> Process.sleep(5) && eventually(fun, attempts - 1)
      end
    end

    # Leaves the only worker back in the pool, suspended, and bound to retire
    # when it resumes: its caller died while a command was in flight.
    defp abandoned_worker do
      {caller, ref} =
        spawn_monitor(fn ->
          ExMaude.Maude.execute("hang first", pool: @retry_pool, timeout: 60_000)
        end)

      [{_, worker, _, _}] = GenServer.call(@retry_pool, :get_all_workers)
      eventually(fn -> :sys.get_state(worker).pending end)
      :ok = :sys.suspend(worker)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, _, _, :killed}
      eventually(fn -> match?(%{available: 1}, ExMaude.Pool.status(pool: @retry_pool)) end)
      worker
    end

    # The caller's death and the next command are both waiting in the mailbox.
    defp queued_behind(worker, opts) do
      task =
        Task.async(fn -> ExMaude.Maude.execute("second", [pool: @retry_pool] ++ opts) end)

      eventually(fn -> elem(Process.info(worker, :message_queue_len), 1) >= 2 end)
      task
    end

    test "the command runs once, on the replacement" do
      worker = abandoned_worker()
      task = queued_behind(worker, timeout: 5_000)
      :ok = :sys.resume(worker)

      assert {:ok, response} = Task.await(task)
      assert response =~ "echo:second"
      refute Process.alive?(worker)
      assert %{available: 1, in_use: 0} = ExMaude.Pool.status(pool: @retry_pool)
    end

    test "a retry still honors the deadline" do
      worker = abandoned_worker()
      deadline = System.monotonic_time(:millisecond) + 250
      task = queued_behind(worker, timeout: 5_000, deadline_ms: deadline)
      Process.sleep(400)
      :ok = :sys.resume(worker)

      assert {:error, %Error{type: :timeout, details: %{dispatched: false}}} = Task.await(task)
    end

    test "all attempts share one wait for a worker" do
      worker = abandoned_worker()
      started = System.monotonic_time(:millisecond)
      # May wait 1.2 seconds for a worker, however many attempts that takes.
      task = queued_behind(worker, timeout: 200)

      # Takes the replacement and keeps it, so the retry finds the pool empty.
      test = self()

      holder =
        spawn_link(fn ->
          replacement = ExMaude.Pool.checkout(pool: @retry_pool, timeout: 5_000)
          send(test, {:holding, replacement})
          receive do: (:release -> ExMaude.Pool.checkin(replacement, pool: @retry_pool))
        end)

      Process.sleep(700)
      :ok = :sys.resume(worker)

      assert_receive {:holding, replacement} when replacement != worker, 1_000
      assert {:error, %Error{type: :pool_error}} = Task.await(task)
      # A second full wait would end 1.9 seconds after the start.
      assert System.monotonic_time(:millisecond) - started < 1_550
      send(holder, :release)
    end

    test "a command whose worker was killed is not run again" do
      [{_, worker, _, _}] = GenServer.call(@retry_pool, :get_all_workers)

      task =
        Task.async(fn -> ExMaude.Maude.execute("hang", pool: @retry_pool, timeout: 5_000) end)

      eventually(fn -> :sys.get_state(worker).pending end)
      Process.exit(worker, :kill)

      assert {:error, %Error{type: :pool_error, details: %{reason: {:killed, _}}}} =
               Task.await(task)

      # Let the replacement finish starting before the pool is torn down.
      eventually(fn -> match?(%{available: 1}, ExMaude.Pool.status(pool: @retry_pool)) end)
    end
  end

  describe "ExMaude.Maude :deadline_ms" do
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
