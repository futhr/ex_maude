defmodule ExMaude.PoolTest do
  @moduledoc false

  use ExMaude.MaudeCase

  alias ExMaude.Error
  alias ExMaude.Pool
  alias ExMaude.PoolTest.Worker

  doctest ExMaude.Pool

  describe "child_spec/1" do
    test "falls back to the library defaults without application configuration" do
      for key <- [:pool_size, :pool_max_overflow, :backend] do
        restore_config_on_exit(key)
        Application.delete_env(:ex_maude, key)
      end

      spec = Pool.child_spec()
      assert %{id: :ex_maude_pool, start: {ExMaude.Pool.Owner, :start_link, [config, _]}} = spec
      assert Supervisor.child_spec(spec, []) == spec
      assert config[:size] == 4
      assert config[:max_overflow] == 2
      assert config[:worker_module] == ExMaude.Backend.Port
    end

    test "reads pool limits and backend at spec creation, with explicit options taking precedence" do
      for {key, value} <- [pool_size: 10, pool_max_overflow: 8, backend: :nif] do
        restore_config_on_exit(key)
        Application.put_env(:ex_maude, key, value)
      end

      {_, _, [config, _]} = Pool.child_spec().start
      assert config[:size] == 10
      assert config[:max_overflow] == 8
      assert config[:worker_module] == ExMaude.Backend.NIF

      spec = Pool.child_spec(pool_size: 1, pool_max_overflow: 0, worker_module: Worker)
      {_, _, [custom, _]} = spec.start
      assert custom[:size] == 1
      assert custom[:max_overflow] == 0
      assert custom[:worker_module] == Worker
    end

    test "accepts a caller-owned pool name" do
      %{id: id, start: {ExMaude.Pool.Owner, :start_link, [pool_config, _]}} =
        Pool.child_spec(name: :secondary_maude_pool)

      assert id == :secondary_maude_pool
      assert pool_config[:name] == {:local, :secondary_maude_pool}
    end

    test "rejects a non-atom pool name" do
      assert_raise ArgumentError, fn -> Pool.child_spec(name: "invalid") end
    end

    test "passes worker options through" do
      spec = Pool.child_spec(pool_size: 2, maude_path: "/custom/path")
      assert %{start: {ExMaude.Pool.Owner, :start_link, [_, worker_opts]}} = spec
      assert worker_opts[:maude_path] == "/custom/path"
    end
  end

  defp restore_config_on_exit(key) do
    original = Application.fetch_env(:ex_maude, key)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ex_maude, key, value)
        :error -> Application.delete_env(:ex_maude, key)
      end
    end)
  end

  defp start_pool(name, overflow) do
    start_maude_pool!(
      name: name,
      worker_module: Worker,
      pool_size: 1,
      pool_max_overflow: overflow
    )
  end

  describe "broadcast/1" do
    test "returns a structured error when the pool is not running" do
      pool = :missing_ex_maude_pool

      assert {:error, %Error{type: :pool_error, details: %{reason: :not_started}}} =
               Pool.broadcast(fn _ -> :ok end, pool: pool)
    end

    test "uses the actual workers in a custom-sized pool" do
      pool = :ex_maude_broadcast_test_pool

      start_pool(pool, 0)
      assert {:ok, [worker]} = Pool.broadcast(& &1, pool: pool)
      assert is_pid(worker)
    end
  end

  @tag capture_log: true
  test "broadcast callback failures cannot take down the caller" do
    start_pool(:broadcast_failure_pool, 0)

    for fun <- [
          fn _ -> exit(:boom) end,
          fn _ -> raise "boom" end,
          fn _ -> Process.exit(self(), :kill) end
        ] do
      assert {:ok, [{:error, %Error{type: :pool_error}}]} =
               Pool.broadcast(fun, pool: :broadcast_failure_pool)
    end

    assert {:ok, [:ok]} = Pool.broadcast(fn _ -> :ok end, pool: :broadcast_failure_pool)
  end

  test "a broadcast reaches workers that are busy with a caller's command" do
    pool = :broadcast_during_commands_pool

    start_maude_pool!(
      name: pool,
      worker_module: ExMaude.Backend.Port,
      pool_size: 2,
      pool_max_overflow: 0,
      maude_path: Path.expand("../support/fake_maude.sh", __DIR__)
    )

    parent = self()

    callers =
      for n <- 1..2 do
        Task.async(fn ->
          Pool.transaction(
            fn worker ->
              send(parent, {:holding, worker})
              ExMaude.Backend.Port.execute(worker, "delay 0.3 caller #{n}", timeout: 5_000)
            end,
            pool: pool
          )
        end)
      end

    assert_receive {:holding, first}, 5_000
    assert_receive {:holding, second}, 5_000
    assert first != second

    # Every worker is checked out and inside a command. The broadcast's
    # command waits behind it instead of being refused.
    assert {:ok, results} =
             Pool.broadcast(
               &ExMaude.Backend.Port.execute(&1, "broadcast", timeout: 5_000),
               pool: pool
             )

    assert [{:ok, "\"echo:broadcast .\""}, {:ok, "\"echo:broadcast .\""}] = results

    for {caller, n} <- Enum.with_index(callers, 1) do
      assert {:ok, answer} = Task.await(caller, 5_000)
      assert answer =~ "caller"
      assert n in 1..2
    end
  end

  test "checkout telemetry completes before executing the transaction" do
    name = :checkout_telemetry_pool

    start_maude_pool!(
      name: name,
      worker_module: ExMaude.Backend.Port,
      pool_size: 1,
      pool_max_overflow: 0,
      maude_path: Path.expand("../support/fake_maude.sh", __DIR__)
    )

    restore_config_on_exit(:backend)
    Application.put_env(:ex_maude, :backend, :nif)

    handler = "checkout-order-#{System.unique_integer([:positive])}"
    parent = self()

    :ok =
      :telemetry.attach_many(
        handler,
        [[:ex_maude, :pool, :checkout, :start], [:ex_maude, :pool, :checkout, :stop]],
        fn event, measurements, metadata, _ -> send(parent, {event, measurements, metadata}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert :ok =
             Pool.transaction(
               fn _ ->
                 assert_received {[:ex_maude, :pool, :checkout, :start], %{system_time: _},
                                  %{backend: :unknown, pool: ^name}}

                 assert_received {[:ex_maude, :pool, :checkout, :stop], %{duration: duration},
                                  %{backend: :port, pool: ^name, result: :ok}}

                 assert is_integer(duration) and duration >= 0
                 :ok
               end,
               pool: name
             )
  end

  describe "checkout/1" do
    test "returns a structured error when the pool is not running" do
      assert {:error, %Error{type: :pool_error}} =
               Pool.checkout(pool: :missing_checkout_pool, timeout: 10)
    end
  end

  describe "status/1" do
    test "reports a missing pool explicitly" do
      assert Pool.status(pool: :missing_status_pool) ==
               %{size: 0, overflow: 0, available: 0, in_use: 0, state: :not_started}
    end

    test "counts overflow separately and broadcasts to checked-out workers" do
      pool = :ex_maude_status_test_pool
      start_pool(pool, 1)

      assert %{size: 1, available: 1, in_use: 0, overflow: 0, state: :ready} =
               Pool.status(pool: pool)

      first = Pool.checkout(pool: pool)
      second = Pool.checkout(pool: pool)
      assert is_pid(first) and is_pid(second) and first != second
      assert Pool.checkout(pool: pool, block: false) == :full

      assert %{size: 1, available: 0, in_use: 2, overflow: 1, state: :full} =
               Pool.status(pool: pool)

      assert {:ok, workers} = Pool.broadcast(& &1, pool: pool)
      assert Enum.sort(workers) == Enum.sort([first, second])
      :ok = Pool.checkin(second, pool: pool)
      :ok = Pool.checkin(first, pool: pool)

      assert %{size: 1, available: 1, in_use: 0, overflow: 0, state: :ready} =
               Pool.status(pool: pool)
    end

    test "a raised callback returns its worker to the same pool" do
      pool = :callback_pool
      start_pool(pool, 0)

      assert_raise RuntimeError, "failed transaction", fn ->
        Pool.transaction(fn _ -> raise "failed transaction" end, pool: pool)
      end

      assert %{available: 1, in_use: 0} = Pool.status(pool: pool)
      assert :ok = Pool.transaction(fn _ -> :ok end, pool: pool)
    end
  end

  defmodule StartingWorker do
    @moduledoc false
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl GenServer
    def init(opts) do
      send(opts[:observer], {:starting, self()})
      receive do: (:ready -> {:ok, nil})
    end
  end

  describe "shutdown" do
    @tag capture_log: true
    test "an overflow worker blocked in init cannot prevent a clean restart" do
      name = :blocked_overflow_pool

      spec =
        Pool.child_spec(
          name: name,
          worker_module: StartingWorker,
          observer: self(),
          pool_size: 0,
          pool_max_overflow: 1
        )

      start_supervised!(spec)
      pool = Process.whereis(name)
      checkout = Task.async(fn -> Pool.checkout(pool: name, timeout: 10_000) end)
      assert_receive {:starting, worker}, 1_000

      assert :ok = stop_supervised(name)
      refute Process.alive?(pool)
      refute Process.alive?(worker)
      assert {:error, %Error{type: :pool_error}} = Task.await(checkout)
      assert is_pid(start_supervised!(spec))
    end

    defp workers(pool) do
      for {_, pid, _, _} <- GenServer.call(pool, :get_all_workers), is_pid(pid), do: pid
    end

    test "stopping the pool returns only after its workers are gone" do
      pool = :stopping_pool
      start_pool(pool, 1)
      # Both stay checked out, which keeps them linked to the pool.
      all = [Pool.checkout(pool: pool), Pool.checkout(pool: pool)]
      assert Enum.sort(all) == Enum.sort(workers(pool))
      server = Process.whereis(pool)

      :ok = stop_supervised(pool)

      # No waiting: the supervisor above moves on only after this.
      refute Enum.any?([server | all], &Process.alive?/1)
    end

    test "a pool that dies is restarted with its owner" do
      pool = :restarting_pool
      owner = start_pool(pool, 0)
      server = Process.whereis(pool)
      assert owner != server
      ref = Process.monitor(owner)

      Process.exit(server, :kill)
      assert_receive {:DOWN, ^ref, :process, ^owner, :killed}, 1_000

      replacement =
        Enum.find_value(1..200, fn _ ->
          pid = Process.whereis(pool)
          if pid && pid != server, do: pid, else: Process.sleep(10) && nil
        end)

      assert is_pid(replacement)
      assert :ok = Pool.transaction(fn _ -> :ok end, pool: pool)
    end
  end

  test "a worker that died during a transaction is replaced, not checked in" do
    pool = :dead_worker_pool
    start_pool(pool, 0)

    dead =
      Pool.transaction(
        fn worker ->
          ref = Process.monitor(worker)
          Process.exit(worker, :kill)
          receive do: ({:DOWN, ^ref, _, _, _} -> worker)
        end,
        pool: pool
      )

    for _ <- 1..20 do
      assert {live, true} = Pool.transaction(&{&1, Process.alive?(&1)}, pool: pool)
      assert live != dead
    end

    assert %{available: 1, in_use: 0, overflow: 0} = Pool.status(pool: pool)
  end

  describe "integration tests" do
    @describetag :integration

    test "a transaction returns the worker's result and releases the checkout" do
      assert {:ok, "3"} =
               Pool.transaction(fn worker ->
                 assert Pool.status().in_use == 1
                 ExMaude.Server.execute(worker, "reduce in NAT : 1 + 2 .")
               end)

      assert Pool.status().in_use == 0
    end

    test "broadcast reaches each Maude worker once" do
      assert {:ok, results} =
               Pool.broadcast(fn worker ->
                 assert {:ok, "3"} = ExMaude.Server.execute(worker, "reduce in NAT : 1 + 2 .")
                 worker
               end)

      assert length(results) == Pool.status().size
      assert Enum.all?(results, &is_pid/1)
      assert Enum.uniq(results) == results
    end

    test "non-blocking checkout returns a worker when one is available" do
      worker = Pool.checkout(block: false)
      assert is_pid(worker)
      assert :ok = Pool.checkin(worker)
      assert Pool.status().in_use == 0
    end

    test "concurrent transactions return the correct reply to each caller" do
      tasks =
        for i <- 1..10 do
          Task.async(fn ->
            Pool.transaction(fn worker ->
              ExMaude.Server.execute(worker, "reduce in NAT : #{i} + #{i} .")
            end)
          end)
        end

      for {task, i} <- Enum.with_index(tasks, 1) do
        assert Task.await(task) == {:ok, Integer.to_string(i * 2)}
      end

      assert Pool.status().in_use == 0
    end
  end

  test "a timed-out broadcast reports every slow worker and leaves the pool usable" do
    pool = :slow_broadcast_pool
    start_pool(pool, 0)

    assert {:ok,
            [
              {:error,
               %Error{type: :pool_error, details: %{reason: {:broadcast_failed, :timeout}}}}
            ]} =
             Pool.broadcast(fn _ -> Process.sleep(:infinity) end, pool: pool, timeout: 100)

    assert {:ok, [worker]} = Pool.broadcast(& &1, pool: pool)
    assert Pool.transaction(& &1, pool: pool) == worker
  end

  defmodule Worker do
    @moduledoc false
    use GenServer

    @spec start_link(keyword()) :: GenServer.on_start()
    def start_link(_), do: GenServer.start_link(__MODULE__, :ok)
    @impl GenServer
    def init(:ok), do: {:ok, :ok}
  end
end
