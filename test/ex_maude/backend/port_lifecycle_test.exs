defmodule ExMaude.Backend.PortLifecycleTest do
  @moduledoc """
  Tests Port backend timeout and restart semantics with protocol-compatible
  fake Maude executables.

  The fake shell scripts speak the prompt protocol, which makes lifecycle
  behavior deterministic without requiring a real Maude installation.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ExMaude.Backend.Port
  alias ExMaude.{Error, Guard, OSProcess}

  @fake_maude Path.expand("../../support/fake_maude.sh", __DIR__)
  @fake_silent Path.expand("../../support/fake_silent.sh", __DIR__)

  defp start_fake_worker(opts \\ []) do
    opts = Keyword.merge([maude_path: @fake_maude, use_pty: false], opts)
    start_supervised!({Port, opts}, restart: :temporary)
  end

  test "a blocked input pipe cannot outlive its command deadline" do
    path = Path.expand("../../support/fake_blocked_input.sh", __DIR__)
    pid = start_supervised!({Port, maude_path: path}, restart: :temporary)
    ref = Process.monitor(pid)

    assert {:error, %Error{type: :timeout}} =
             Port.execute(pid, String.duplicate("x", 1_000_000), timeout: 50)

    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
  end

  describe "command timeout" do
    test "reports the requested timeout value in the error" do
      pid = start_fake_worker()
      ref = Process.monitor(pid)

      assert {:error, %Error{type: :timeout} = error} =
               Port.execute(pid, "hang", timeout: 80)

      assert error.details.timeout_ms == 80
      assert error.message =~ "80ms"
      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :command_timeout}}, 1_000
    end

    test "stops the worker so the pool can replace it" do
      pid = start_fake_worker()
      ref = Process.monitor(pid)

      assert {:error, %Error{type: :timeout}} = Port.execute(pid, "hang", timeout: 50)
      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :command_timeout}}, 1_000
    end

    test "emits a timeout telemetry event with the actual timeout" do
      handler_id = "port-lifecycle-timeout-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:ex_maude, :server, :timeout],
        fn _, measurements, _, _ ->
          send(test_pid, {:timeout_event, measurements})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      pid = start_fake_worker()
      ref = Process.monitor(pid)
      Port.execute(pid, "hang", timeout: 60)

      assert_receive {:timeout_event, %{timeout_ms: 60}}, 1_000
      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :command_timeout}}, 1_000
    end
  end

  describe "stale timeout messages" do
    test "a timer whose command already completed is ignored" do
      state = %Port{}

      assert {:noreply, ^state} = Port.handle_info({:command_timeout, make_ref()}, state)
    end

    test "a timer for a previous command does not cut into the current one" do
      pending = %{from: {self(), make_ref()}, ref: make_ref(), timer: make_ref(), timeout: 100}
      state = %Port{pending: pending}

      assert {:noreply, %Port{pending: ^pending}} =
               Port.handle_info({:command_timeout, make_ref()}, state)
    end
  end

  describe "retirement" do
    test "a failed caller returns only after its worker is gone" do
      for {command, opts, type} <- [
            {"hang", [], :timeout},
            {"oversized", [max_response_bytes: 64], :response_too_large},
            {"die", [], :maude_crash}
          ] do
        pid = start_fake_worker(opts)

        # A crash is logged.
        capture_log(fn ->
          assert {:error, %Error{type: ^type}} = Port.execute(pid, command, timeout: 100)
          # No waiting: capacity must not be restored while the worker lingers.
          refute Process.alive?(pid)
        end)
      end
    end

    test "a result that arrives too late is reported as a timeout" do
      pid = start_fake_worker()
      ref = Process.monitor(pid)
      task = Task.async(fn -> Port.execute(pid, "delay 0.050 late", timeout: 2_000) end)
      wait_until_pending(pid)

      # The worker sleeps through the response, the expiry and the grace.
      :ok = :sys.suspend(pid)
      :sys.replace_state(pid, &expire_pending/1, 1)
      Process.sleep(100)
      :ok = :sys.resume(pid)

      assert {:error, %Error{type: :timeout}} = Task.await(task)
      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :late_completion}}, 1_000
    end
  end

  describe "caller loss" do
    test "a worker retires when its caller dies during a command" do
      pid = start_fake_worker()
      ref = Process.monitor(pid)
      {caller, caller_ref} = spawn_monitor(fn -> Port.execute(pid, "hang", timeout: 60_000) end)
      Process.sleep(100)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_ref, _, _, :killed}
      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :caller_lost}}, 1_000
    end

    test "a caller that exits after its reply leaves the worker in use" do
      pid = start_fake_worker()
      {_, ref} = spawn_monitor(fn -> {:ok, _} = Port.execute(pid, "first") end)
      assert_receive {:DOWN, ^ref, _, _, :normal}, 1_000
      assert {:ok, response} = Port.execute(pid, "second")
      assert response =~ "echo:second"
    end
  end

  describe "absolute deadline" do
    test "shortens the command timeout" do
      pid = start_fake_worker()
      started = System.monotonic_time(:millisecond)

      assert {:error, %Error{type: :timeout, details: %{timeout_ms: 60_000}}} =
               Port.execute(pid, "hang", timeout: 60_000, deadline_ms: started + 100)

      assert System.monotonic_time(:millisecond) - started < 2_000
    end
  end

  describe "response framing and limits" do
    test "preserves prompt-like text inside a response and frames the next command" do
      pid = start_fake_worker()

      assert {:ok, response} = Port.execute(pid, "payload Maude> marker")
      assert response =~ "echo:payload Maude> marker"

      assert {:ok, next_response} = Port.execute(pid, "marker-b")
      assert next_response =~ "echo:marker-b"
      refute next_response =~ "payload"
    end

    test "unclaimed bytes after a prompt retire the worker without a successful reply" do
      pid = start_fake_worker()
      ref = Process.monitor(pid)
      task = Task.async(fn -> Port.execute(pid, "hang", timeout: 5_000) end)
      wait_until_pending(pid)
      port = :sys.get_state(pid).port
      send(pid, {port, {:data, "result Nat: 1\nMaude> result Nat: 2\nMaude> "}})

      assert {:error, %Error{type: :parse_error, raw_output: nil}} = Task.await(task)
      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :unexpected_output}}, 1_000
    end

    test "refuses a broken prompt at the limit even if the interpreter stays silent" do
      pid = start_fake_worker(max_response_bytes: 4)
      task = Task.async(fn -> Port.execute(pid, "hang", timeout: 5_000) end)
      wait_until_pending(pid)
      port = :sys.get_state(pid).port
      send(pid, {port, {:data, "abc\nMaude>"}})
      assert :sys.get_state(pid).reply.size == 10
      send(pid, {port, {:data, "!"}})
      assert {:error, %Error{type: :response_too_large}} = Task.await(task, 1_000)
    end

    test "an oversized response returns a structured error and retires the worker" do
      pid = start_fake_worker(max_response_bytes: 64)
      ref = Process.monitor(pid)

      assert {:error, %Error{type: :response_too_large} = error} =
               Port.execute(pid, "oversized")

      assert error.details == %{max_response_bytes: 64}
      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :response_too_large}}, 1_000
    end
  end

  describe "response isolation across worker restarts" do
    test "a command after a timeout never receives the timed-out command's output" do
      pool_name = :port_lifecycle_pool

      {:ok, pool} =
        :poolboy.start_link(
          [name: {:local, pool_name}, worker_module: Port, size: 1, max_overflow: 0],
          maude_path: @fake_maude,
          use_pty: false
        )

      {worker_ref, {:error, %Error{type: :timeout}}} =
        :poolboy.transaction(pool_name, fn worker ->
          {Process.monitor(worker), Port.execute(worker, "hang", timeout: 50)}
        end)

      # Wait for the timed-out worker to die and for poolboy to replace it —
      # checkouts in that window race the reaping and get the dying pid.
      assert_receive {:DOWN, ^worker_ref, :process, _, {:shutdown, :command_timeout}}, 1_000
      wait_for_available_worker(pool_name)

      # The replacement must answer with the new command's payload, not
      # anything from the hung session.
      assert {:ok, response} =
               :poolboy.transaction(pool_name, fn worker ->
                 Port.execute(worker, "marker-b", timeout: 1_000)
               end)

      assert response =~ "marker-b"
      refute response =~ "hang"

      :poolboy.stop(pool)
    end
  end

  describe "startup failures" do
    @tag :tmp_dir
    test "startup and preloads use the same byte limit as commands", %{tmp_dir: dir} do
      Process.flag(:trap_exit, true)
      path = Path.join(dir, "framed")
      file = Path.join(dir, "sample.maude")
      File.write!(file, "")

      File.write!(path, ~S"""
      #!/bin/sh
      printf 'abc\nMaude> '
      read -r line || exit 1
      printf 'abc\nMaude> '
      read -r line
      """)

      File.chmod!(path, 0o700)

      assert {:error, {:maude_start_failed, :response_too_large}} =
               Port.start_link(maude_path: path, max_response_bytes: 3)

      {:ok, pid} =
        Port.start_link(maude_path: path, max_response_bytes: 4, preload_modules: [file])

      assert :ok = Port.stop(pid)
    end

    test "init fails fast when the binary never prints a prompt" do
      Process.flag(:trap_exit, true)

      assert capture_log(fn ->
               assert {:error, {:maude_start_failed, :no_prompt}} =
                        Port.start_link(
                          maude_path: @fake_silent,
                          use_pty: false,
                          startup_timeout_ms: 150
                        )
             end) =~ "Timeout waiting for Maude prompt"
    end

    test "init reports a binary that exits before becoming ready" do
      Process.flag(:trap_exit, true)
      false_path = System.find_executable("false")

      assert {:error, {:maude_start_failed, {:exited_during_startup, _}}} =
               Port.start_link(
                 maude_path: false_path,
                 use_pty: false,
                 startup_timeout_ms: 1_000
               )
    end
  end

  describe "launcher resolution" do
    test "explicit pipes mode always uses -interactive" do
      assert {"/bin/maude", ["-interactive" | _]} =
               Port.resolve_launcher(false, {:unix, :darwin}, "/bin/maude", fn _ -> nil end)
    end

    test "darwin uses script when available" do
      finder = fn "script" -> "/usr/bin/script" end

      assert {"/usr/bin/script", ["-q", "/dev/null", "/bin/maude" | _]} =
               Port.resolve_launcher(true, {:unix, :darwin}, "/bin/maude", finder)
    end

    test "darwin falls back to -interactive when script is missing" do
      assert {"/bin/maude", ["-interactive" | _]} =
               Port.resolve_launcher(true, {:unix, :darwin}, "/bin/maude", fn _ -> nil end)
    end

    test "linux prefers unbuffer, then script, then -interactive" do
      unbuffer_finder = fn
        "unbuffer" -> "/usr/bin/unbuffer"
        _ -> nil
      end

      assert {"/usr/bin/unbuffer", ["/bin/maude" | _]} =
               Port.resolve_launcher(true, {:unix, :linux}, "/bin/maude", unbuffer_finder)

      script_finder = fn
        "script" -> "/usr/bin/script"
        _ -> nil
      end

      assert {"/usr/bin/script", ["-qc", cmd, "/dev/null"]} =
               Port.resolve_launcher(true, {:unix, :linux}, "/bin/maude", script_finder)

      assert cmd =~ "/bin/maude"

      assert {"/bin/maude", ["-interactive" | _]} =
               Port.resolve_launcher(true, {:unix, :linux}, "/bin/maude", fn _ -> nil end)
    end

    test "linux script preserves shell metacharacters in executable paths" do
      executable = "/tmp/Maude's $(printf injected); executable"

      finder = fn
        "script" -> "/usr/bin/script"
        _ -> nil
      end

      {_, ["-qc", command, _]} = Port.resolve_launcher(true, {:unix, :linux}, executable, finder)

      # Let the shell parse the generated arguments without executing them.
      {parsed, 0} = System.cmd("sh", ["-c", "set -- " <> command <> "; printf '%s' \"$1\""])
      assert parsed == executable
    end

    test "non-unix platforms use -interactive" do
      assert {"maude.exe", ["-interactive" | _]} =
               Port.resolve_launcher(true, {:win32, :nt}, "maude.exe", fn _ -> nil end)
    end
  end

  # Guarded workers end their interpreter by closing the port. Unguarded
  # ones, used where the guard is not built, signal its process id.
  for guard <- [true, false] do
    describe "os process cleanup with guard: #{guard}" do
      @describetag guard: guard

      test "supervisor shutdown kills a wedged native process", %{guard: guard} do
        {pid, os_pids, caller} = start_wedged_worker(guard)

        assert :ok = stop_supervised(Port)
        assert Task.await(caller) == :worker_stopped
        refute Process.alive?(pid)
        assert OSProcess.await_gone(os_pids) == []
      end

      test "an untrappable worker exit kills a wedged native process", %{guard: guard} do
        {pid, os_pids, caller} = start_wedged_worker(guard)

        Process.exit(pid, :kill)
        assert Task.await(caller) == :worker_stopped
        assert OSProcess.await_gone(os_pids) == []
      end

      test "the fake maude OS process is killed when the worker times out", %{guard: guard} do
        pid = start_fake_worker(guard: guard)
        os_pids = worker_processes(pid, guard)

        ref = Process.monitor(pid)
        Port.execute(pid, "hang", timeout: 50)
        assert_receive {:DOWN, ^ref, :process, _, {:shutdown, :command_timeout}}, 1_000

        assert OSProcess.await_gone(os_pids) == []
      end
    end
  end

  describe "commands that arrive during a command" do
    # The pool hands a worker to one caller at a time, but a load sent to
    # every worker also reaches the workers that are checked out.
    test "wait their turn and receive their own answers" do
      pid = start_fake_worker()

      # All three are submitted before the first one answers.
      tasks =
        for command <- ["slow first", "second", "third"] do
          task = Task.async(fn -> Port.execute(pid, command, timeout: 5_000) end)
          Process.sleep(50)
          {command, task}
        end

      for {command, task} <- tasks do
        assert {:ok, text} = Task.await(task)
        assert text =~ "echo:#{command}"
      end

      assert Process.alive?(pid)
    end

    @tag :tmp_dir
    test "are never written once their deadline has passed", %{tmp_dir: dir} do
      fake = OSProcess.with_env(dir, @fake_maude, "FAKE_MAUDE_JOURNAL", dir)
      pid = start_fake_worker(maude_path: fake)

      first = Task.async(fn -> Port.execute(pid, "slow first", timeout: 5_000) end)
      Process.sleep(50)

      assert {:error, %Error{type: :timeout}} = Port.execute(pid, "late", timeout: 100)
      assert {:ok, _} = Task.await(first)
      assert {:ok, _} = Port.execute(pid, "after", timeout: 5_000)

      [journal] = Path.wildcard(Path.join(dir, "*")) -- [fake]
      written = File.read!(journal)
      assert written =~ "slow first"
      assert written =~ "after"
      refute written =~ "late"
    end

    test "end with the worker when the command before them fails" do
      pid = start_fake_worker()

      first = Task.async(fn -> Port.execute(pid, "hang", timeout: 150) end)
      Process.sleep(50)
      waiting = Task.async(fn -> Port.execute(pid, "second", timeout: 5_000) end)

      assert {:error, %Error{type: :timeout}} = Task.await(first)
      # The same report as from a backend whose callers wait in its mailbox.
      assert {:error, %Error{type: :pool_error} = error} = Task.await(waiting)
      assert error.message =~ "worker_stopped"
    end
  end

  describe "guard" do
    test "a worker is guarded when the guard is built" do
      pid = start_fake_worker()
      assert :sys.get_state(pid).guarded == Guard.available?()
    end

    @tag capture_log: true
    test "a worker refuses to start unguarded when the guard is required" do
      Process.flag(:trap_exit, true)
      missing = Path.join(System.tmp_dir!(), "no_guard_#{System.unique_integer([:positive])}")
      opts = [maude_path: @fake_maude, use_pty: false, guard_path: missing]

      assert {:error, {:maude_start_failed, {:guard_unavailable, ^missing}}} =
               Port.start_link([guard: :required] ++ opts)

      assert {:ok, pid} = Port.start_link([guard: true] ++ opts)
      refute :sys.get_state(pid).guarded
      GenServer.stop(pid)
    end

    @tag :tmp_dir
    @tag capture_log: true
    test "a guard that cannot run here counts as missing", %{tmp_dir: dir} do
      Process.flag(:trap_exit, true)

      # A regular, executable file that is not the guard.
      foreign = Path.join(dir, "maude_guard")
      File.write!(foreign, "#!/bin/sh\nexit 1\n")
      File.chmod!(foreign, 0o755)
      opts = [maude_path: @fake_maude, use_pty: false, guard_path: foreign]

      assert {:error, {:maude_start_failed, {:guard_unavailable, ^foreign}}} =
               Port.start_link([guard: :required] ++ opts)

      assert {:ok, pid} = Port.start_link([guard: true] ++ opts)
      refute :sys.get_state(pid).guarded
      assert {:ok, _} = Port.execute(pid, "still works", timeout: 5_000)
      GenServer.stop(pid)
    end

    test "an invalid guard setting is rejected" do
      Process.flag(:trap_exit, true)

      assert {:error, {%ArgumentError{}, _}} =
               Port.start_link(maude_path: @fake_maude, use_pty: false, guard: :sometimes)
    end
  end

  defp wait_until_pending(pid, attempts \\ 200) do
    cond do
      :sys.get_state(pid).pending -> :ok
      attempts == 0 -> flunk("command never became pending")
      true -> Process.sleep(5) && wait_until_pending(pid, attempts - 1)
    end
  end

  defp expire_pending(state) do
    request = %{state.pending.request | expires_at: System.monotonic_time(:millisecond) - 600}
    %{state | pending: %{state.pending | request: request}}
  end

  # The worker's own process and, behind a guard, the interpreter.
  defp worker_processes(pid, guard) do
    %Port{os_pid: os_pid, guarded: guarded} = :sys.get_state(pid)
    assert guarded == (guard and Guard.available?())

    os_pids = OSProcess.tree(os_pid)
    assert length(os_pids) == if(guarded, do: 2, else: 1)
    os_pids
  end

  defp start_wedged_worker(guard) do
    pid = start_fake_worker(guard: guard)
    os_pids = worker_processes(pid, guard)

    on_exit(fn ->
      for os_pid <- os_pids do
        System.cmd("kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
      end
    end)

    caller = Task.async(fn -> execute_until_stopped(pid) end)
    wait_until_stopped(List.last(os_pids))
    {pid, os_pids, caller}
  end

  defp execute_until_stopped(pid) do
    Port.execute(pid, "hang", timeout: 5000)
  catch
    :exit, _ -> :worker_stopped
  end

  defp wait_until_stopped(os_pid) do
    Enum.find(1..100, fn _ ->
      String.starts_with?(OSProcess.state(os_pid), "T") or (Process.sleep(10) && false)
    end) || flunk("native process did not reach the wedged state")
  end

  describe "real Maude integration" do
    @tag :integration
    test "an unbounded rewrite times out, restarts the worker, and kills the interpreter" do
      # The worker stops with {:shutdown, _} on timeout; trap the linked exit
      # so it doesn't take the test process down with it.
      Process.flag(:trap_exit, true)

      loop_module =
        Path.join(System.tmp_dir!(), "ex_maude_loop_#{System.unique_integer([:positive])}.maude")

      File.write!(loop_module, "mod LOOP is sort S . op a : -> S . rl a => a . endm\n")
      on_exit(fn -> File.rm(loop_module) end)

      {:ok, pid} = Port.start_link(use_pty: false, preload_modules: [loop_module])
      os_pids = OSProcess.tree(:sys.get_state(pid).os_pid)
      ref = Process.monitor(pid)

      assert {:error, %Error{type: :timeout}} =
               Port.execute(pid, "rewrite in LOOP : a .", timeout: 300)

      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :command_timeout}}, 1_000
      assert OSProcess.await_gone(os_pids) == []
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

  describe "startup preloads" do
    @tag :integration
    test "rejects invalid Maude source instead of recording success" do
      Process.flag(:trap_exit, true)

      path =
        Path.join(
          System.tmp_dir!(),
          "invalid-preload-#{System.unique_integer([:positive])}.maude"
        )

      File.write!(path, "fmod INVALID-PRELOAD is protecting NONEXISTENT-PRELOAD . endfm")
      on_exit(fn -> File.rm(path) end)

      assert {:error, {:maude_start_failed, {:preload_failed, ^path, %Error{}}}} =
               Port.start_link(maude_path: ExMaude.Binary.path(), preload_modules: [path])
    end

    test "rejects missing preload files" do
      Process.flag(:trap_exit, true)
      path = "/nonexistent/ex-maude-preload.maude"

      assert {:error,
              {:maude_start_failed, {:preload_failed, ^path, %Error{type: :file_not_found}}}} =
               Port.start_link(maude_path: @fake_maude, preload_modules: [path])
    end
  end
end
