defmodule ExMaude.Backend.NIFLifecycleTest do
  @moduledoc """
  Tests NIF backend timeout and EOF restart semantics with protocol-compatible
  fake Maude executables.

  The NIF only needs an executable that speaks the prompt protocol, so these
  cases do not require a real Maude installation. They do require the compiled
  NIF, hence the module tags.
  """

  use ExMaude.NIFCase, async: false

  @moduletag :nif
  @moduletag :integration

  alias ExMaude.Backend.NIF
  alias ExMaude.{Error, Guard, OSProcess}

  @fake_maude Path.expand("../../support/fake_maude.sh", __DIR__)
  @fake_silent Path.expand("../../support/fake_silent.sh", __DIR__)

  defp start_fake_worker(opts \\ []) do
    # A dedicated pool name keeps runtime preloads remembered by other tests
    # (against the default pool) out of these protocol-level workers: replaying
    # a leaked preload through the fake's echo protocol would trip tight
    # max_response_bytes limits during init.
    opts =
      Keyword.merge(
        [maude_path: @fake_maude, pool: :nif_lifecycle_test_pool, preload_modules: []],
        opts
      )

    start_supervised!({NIF, opts}, restart: :temporary)
  end

  test "a blocked input pipe cannot outlive its command deadline" do
    path = Path.expand("../../support/fake_blocked_input.sh", __DIR__)
    pid = start_supervised!({NIF, maude_path: path}, restart: :temporary)
    ref = Process.monitor(pid)

    assert {:error, %Error{type: :timeout}} =
             NIF.execute(pid, String.duplicate("x", 1_000_000), timeout: 50)

    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
  end

  describe "native timeout" do
    test "replies with a timeout error and stops the worker" do
      pid = start_fake_worker()
      ref = Process.monitor(pid)

      assert {:error, %Error{type: :timeout} = error} =
               NIF.execute(pid, "hang", timeout: 80)

      assert error.details.timeout_ms == 80

      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, {:native_failure, :timeout}}},
                     1_000
    end

    test "emits a timeout telemetry event" do
      handler_id = "nif-lifecycle-timeout-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:ex_maude, :server, :timeout],
        fn _, measurements, metadata, _ ->
          send(test_pid, {:timeout_event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      pid = start_fake_worker()
      NIF.execute(pid, "hang", timeout: 60)

      assert_receive {:timeout_event, %{timeout_ms: 60}, %{backend: :nif}}, 1_000
    end
  end

  describe "native EOF" do
    test "a crashed interpreter stops the worker with a crash error" do
      pid = start_fake_worker()
      ref = Process.monitor(pid)

      assert {:error, %Error{type: :maude_crash}} = NIF.execute(pid, "die", timeout: 1_000)

      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, {:native_failure, :maude_crash}}},
                     1_000
    end
  end

  describe "response framing and limits" do
    test "invalid UTF-8 returns an error and retires the worker" do
      pid = start_fake_worker()
      ref = Process.monitor(pid)

      assert {:error, %Error{type: :nif_error} = error} = NIF.execute(pid, "invalid_utf8")
      assert error.message =~ "invalid UTF-8"
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
    end

    test "preserves prompt-like text inside a response and frames the next command" do
      pid = start_fake_worker()

      assert {:ok, response} = NIF.execute(pid, "payload Maude> marker")
      assert response =~ "echo:payload Maude> marker"

      assert {:ok, next_response} = NIF.execute(pid, "marker-b")
      assert next_response =~ "echo:marker-b"
      refute next_response =~ "payload"
    end

    test "an oversized response returns a structured error and retires the worker" do
      pid = start_fake_worker(max_response_bytes: 64)
      ref = Process.monitor(pid)

      assert {:error, %Error{type: :response_too_large} = error} =
               NIF.execute(pid, "oversized")

      assert error.details == %{max_response_bytes: 64}

      assert_receive {:DOWN, ^ref, :process, ^pid,
                      {:shutdown, {:native_failure, :response_too_large}}},
                     1_000
    end
  end

  describe "native process ownership" do
    test "failed startup kills and reaps the spawned process" do
      assert {:error, {:timeout, 100}} = NIF.Native.start_with_timeout(@fake_silent, 100)
      os_pid = NIF.Native.last_spawned_pid()
      os_pid = Integer.to_string(os_pid)
      assert_process_gone(os_pid)
    end

    test "dropping the final resource reference reaps the child" do
      handle = NIF.Native.start(@fake_maude)
      os_pid = NIF.Native.child_pid(handle)
      os_pid = Integer.to_string(os_pid)

      handle = nil
      assert is_nil(handle)
      :erlang.garbage_collect(self())
      assert_process_gone(os_pid)
    end
  end

  # Guarded workers end their interpreter by closing a pipe that only the
  # library holds. Unguarded ones, used where the guard is not built, signal
  # its process id.
  for guard <- [true, false] do
    describe "interpreter ownership with guard: #{guard}" do
      @describetag guard: guard

      test "killing a worker ends its native call and child long before the timeout",
           %{guard: guard} do
        pid = start_fake_worker(guard: guard)
        os_pids = worker_processes(pid, guard)
        ref = Process.monitor(pid)
        test_pid = self()

        spawn(fn ->
          send(test_pid, :calling)
          NIF.execute(pid, "hang", timeout: 60_000)
        end)

        assert_receive :calling
        Process.sleep(100)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
        assert OSProcess.await_gone(os_pids) == []
        assert_no_pending_cleanup()
      end

      test "a caller's death ends its native call and child long before the timeout",
           %{guard: guard} do
        pid = start_fake_worker(guard: guard)
        os_pids = worker_processes(pid, guard)
        ref = Process.monitor(pid)
        {caller, caller_ref} = spawn_monitor(fn -> NIF.execute(pid, "hang", timeout: 60_000) end)
        Process.sleep(100)
        Process.exit(caller, :kill)
        assert_receive {:DOWN, ^caller_ref, _, _, :killed}
        assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :caller_lost}}, 2_000
        assert OSProcess.await_gone(os_pids) == []
        assert_no_pending_cleanup()
      end

      test "a timed-out command ends the interpreter", %{guard: guard} do
        pid = start_fake_worker(guard: guard)
        os_pids = worker_processes(pid, guard)
        ref = Process.monitor(pid)

        assert {:error, %Error{type: :timeout}} = NIF.execute(pid, "hang", timeout: 100)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
        assert OSProcess.await_gone(os_pids) == []
        assert_no_pending_cleanup()
      end
    end
  end

  describe "guard" do
    @tag :tmp_dir
    test "a guarded interpreter's descendants end with it", %{tmp_dir: dir} do
      fake = OSProcess.with_env(dir, @fake_maude, "FAKE_MAUDE_JOURNAL", dir)
      pid = start_fake_worker(guard: true, maude_path: fake)
      ref = Process.monitor(pid)

      assert {:error, %Error{type: :timeout}} = NIF.execute(pid, "brood", timeout: 300)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000

      assert [file] = Path.wildcard(Path.join(dir, "*.brood"))
      {child, ""} = Integer.parse(String.trim(File.read!(file)))
      assert OSProcess.await_gone([child]) == []
      assert_no_pending_cleanup()
    end

    @tag capture_log: true
    test "a worker refuses to start unguarded when the guard is required" do
      Process.flag(:trap_exit, true)
      missing = Path.join(System.tmp_dir!(), "no_guard_#{System.unique_integer([:positive])}")
      opts = [maude_path: @fake_maude, preload_modules: [], guard_path: missing]

      assert {:error, {:guard_unavailable, ^missing}} = NIF.start_link([guard: :required] ++ opts)

      assert {:ok, pid} = NIF.start_link([guard: true] ++ opts)
      assert [_] = worker_processes(pid, false)
      GenServer.stop(pid)
    end
  end

  describe "owner loss" do
    test "a worker retires when its caller dies during a command" do
      pid = start_fake_worker()
      ref = Process.monitor(pid)
      {caller, caller_ref} = spawn_monitor(fn -> NIF.execute(pid, "slow", timeout: 5_000) end)
      Process.sleep(100)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_ref, _, _, :killed}
      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :caller_lost}}, 3_000
    end

    test "the native call writes nothing for a caller that is already gone" do
      handle = NIF.Native.start(@fake_maude)
      {gone, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, _, _, _}
      deadline = System.monotonic_time(:millisecond) + 1_000

      assert {:error, :abandoned} =
               NIF.Native.execute_before(handle, gone, "never", {1_000, deadline, 1_024})

      # The session is untouched and still usable.
      assert {_, output} =
               NIF.Native.execute_before(handle, self(), "next", {1_000, deadline, 1_024})

      assert output =~ "echo:next"
      assert :ok = NIF.Native.stop(handle)
    end

    test "a command queued by a dead caller is dropped without retiring the worker" do
      pid = start_fake_worker()
      :ok = :sys.suspend(pid)
      {caller, ref} = spawn_monitor(fn -> NIF.execute(pid, "never", timeout: 5_000) end)
      Process.sleep(50)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, _, _, :killed}
      :ok = :sys.resume(pid)
      assert {:ok, response} = NIF.execute(pid, "next", timeout: 1_000)
      assert response =~ "echo:next"
    end
  end

  describe "deadlines" do
    test "an expired startup deadline spawns nothing" do
      before = NIF.Native.last_spawned_pid()
      deadline = System.monotonic_time(:millisecond)
      assert {:error, :expired} = NIF.Native.start_before(@fake_maude, 1_000, deadline)
      assert NIF.Native.last_spawned_pid() == before
    end

    test "one startup deadline bounds the prompt and every preload" do
      Process.flag(:trap_exit, true)
      started = System.monotonic_time(:millisecond)

      assert {:error, {:nif_start_failed, %Error{type: :timeout}}} =
               NIF.start_link(
                 maude_path: @fake_silent,
                 pool: :nif_lifecycle_test_pool,
                 preload_modules: [],
                 startup_deadline_ms: started + 100
               )

      assert System.monotonic_time(:millisecond) - started < 2_000
    end

    test "negative and distant deadlines use the VM clock domain" do
      handle = NIF.Native.start(@fake_maude)
      now = System.monotonic_time(:millisecond)
      execute = &NIF.Native.execute_before(handle, self(), &1, {1_000, &2, 1_024})
      assert {entered, output} = execute.("a", now + 1_000)
      assert output =~ "echo:a"
      assert_in_delta System.convert_time_unit(entered, :nanosecond, :millisecond), now, 1_000

      assert {_, _} = execute.("b", 9_000_000_000_000_000)
      assert {:error, :expired} = execute.("c", now - 1)
      assert :ok = NIF.Native.stop(handle)
    end
  end

  describe "telemetry" do
    test "separates queueing from execution and reports cleanup" do
      attach([:command_complete, :cleanup])
      pid = start_fake_worker()
      assert {:ok, _} = NIF.execute(pid, "x", timeout: 1_000)

      assert_receive {:command_complete, measurements, %{outcome: :ok, result: :ok, pid: ^pid}}
      assert measurements.queue_time >= 0
      assert measurements.duration > 0
      assert measurements.response_size > 0

      NIF.execute(pid, "hang", timeout: 50)
      assert_receive {:command_complete, _, %{outcome: :timeout, result: :error, pid: ^pid}}
      assert_receive {:cleanup, %{duration: _, pending_cleanups: _}, %{outcome: :ok, pid: ^pid}}
    end
  end

  describe "response isolation across worker restarts" do
    test "a command after a timeout never receives the timed-out command's output" do
      pool_name = :nif_lifecycle_pool

      {:ok, pool} =
        :poolboy.start_link(
          [name: {:local, pool_name}, worker_module: NIF, size: 1, max_overflow: 0],
          maude_path: @fake_maude
        )

      {worker_ref, {:error, %Error{type: :timeout}}} =
        :poolboy.transaction(pool_name, fn worker ->
          {Process.monitor(worker), NIF.execute(worker, "hang", timeout: 50)}
        end)

      assert_receive {:DOWN, ^worker_ref, :process, _, {:shutdown, {:native_failure, :timeout}}},
                     1_000

      wait_for_available_worker(pool_name)

      assert {:ok, response} =
               :poolboy.transaction(pool_name, fn worker ->
                 NIF.execute(worker, "marker-b", timeout: 1_000)
               end)

      assert response =~ "marker-b"
      refute response =~ "hang"

      :poolboy.stop(pool)
    end
  end

  describe "semantic Maude errors" do
    test "a parse-level error keeps the worker alive" do
      pid = start_fake_worker()
      ref = Process.monitor(pid)

      # The fake echoes the command; "Warning: ..." in the echoed payload is
      # classified as a Maude error by the parser, not a native failure.
      assert {:error, %Error{}} = NIF.execute(pid, "Warning: no module FOO", timeout: 1_000)

      refute_receive {:DOWN, ^ref, :process, ^pid, _}, 200
      assert NIF.alive?(pid)
    end
  end

  defp wait_for_available_worker(pool_name, attempts \\ 100) do
    Enum.reduce_while(1..attempts, nil, fn _, _ ->
      case :poolboy.status(pool_name) do
        {:ready, available, _, _} when available > 0 ->
          {:halt, :ok}

        _ ->
          Process.sleep(10)
          {:cont, nil}
      end
    end) || flunk("pool never recovered an available worker")
  end

  # The worker's own child and, behind a guard, the interpreter.
  defp worker_processes(worker, guard) do
    os_pids = OSProcess.tree(NIF.Native.child_pid(:sys.get_state(worker).handle))
    assert length(os_pids) == if(guard and Guard.available?(), do: 2, else: 1)
    os_pids
  end

  defp assert_no_pending_cleanup do
    Enum.reduce_while(1..100, nil, fn _, _ ->
      case NIF.Native.cleanup_status() do
        {_, 0} -> {:halt, :ok}
        _ -> {:cont, Process.sleep(10) && nil}
      end
    end) || flunk("native cleanup did not finish")
  end

  defp attach(events) do
    test_pid = self()
    handler = "nif-lifecycle-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      Enum.map(events, &[:ex_maude, :server, &1]),
      fn [_, _, event], measurements, metadata, _ ->
        send(test_pid, {event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp assert_process_gone(os_pid) do
    Enum.reduce_while(1..100, nil, fn _, _ ->
      case System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true) do
        {_, 0} ->
          Process.sleep(10)
          {:cont, nil}

        _ ->
          {:halt, :ok}
      end
    end) || flunk("native Maude process #{os_pid} was not reaped")
  end
end
