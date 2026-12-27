defmodule ExMaude.Backend.CNodeIntegrationTest do
  @moduledoc false

  use ExUnit.Case, async: false

  alias ExMaude.Backend
  alias ExMaude.Backend.CNode
  alias ExMaude.{DisposableVM, OSProcess}

  @moduletag :cnode
  @moduletag :integration
  @moduletag timeout: 60_000

  unless Node.alive?() do
    @moduletag skip: "C-Node tests require distribution. Run mix test.cnode"
  end

  setup_all do
    assert Backend.available?(:cnode), "C-Node tests require a compiled maude_bridge"
    :ok
  end

  defp start_worker(_) do
    {:ok, pid: start_supervised!({CNode, []}, restart: :temporary)}
  end

  @fake_drip Path.expand("../../support/fake_drip_maude.sh", __DIR__)
  @fake_maude Path.expand("../../support/fake_maude.sh", __DIR__)

  @tag :tmp_dir
  test "load diagnostics distinguish result text from warnings", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "quoted.maude")
    File.write!(path, ~s|reduce in STRING : "Warning and Error" .|)
    pid = start_supervised!({CNode, preload_modules: [path]})
    assert :ok = CNode.load_file(pid, path)

    File.write!(path, "fmod INVALID-IMPORT is protecting ABSENT-MODULE . endfm")
    assert {:error, %ExMaude.Error{}} = CNode.load_file(pid, path)
    assert {:ok, "3"} = CNode.execute(pid, "reduce in NAT : 1 + 2 .")
  end

  describe "abandoned commands" do
    test "a command that expired before the worker saw it leaves the session unchanged" do
      pid = start_supervised!({CNode, []}, restart: :temporary)

      :ok = :sys.suspend(pid)

      assert {:error, %{type: :timeout}} =
               CNode.execute(pid, "fmod EXPIRED-MARKER is endfm", timeout: 50)

      :ok = :sys.resume(pid)
      assert {:error, _} = CNode.execute(pid, "reduce in EXPIRED-MARKER : true")
      assert {:ok, "2"} = CNode.execute(pid, "reduce in NAT : 1 + 1")
    end
  end

  describe "start_link/1" do
    test "returns only after the C-Node worker is connected" do
      assert {:ok, pid} = CNode.start_link([])
      assert Process.alive?(pid)
      assert CNode.alive?(pid)
      assert {:ok, "3"} = CNode.execute(pid, "reduce in NAT : 1 + 2")

      CNode.stop(pid)
    end

    test "does not expose the distribution cookie in process arguments" do
      assert {:ok, pid} = CNode.start_link([])
      state = :sys.get_state(pid)
      cookie = Node.get_cookie() |> Atom.to_string()

      {command, 0} =
        System.cmd("ps", ["-o", "command=", "-p", Integer.to_string(state.os_pid)],
          stderr_to_stdout: true
        )

      refute command =~ cookie
      CNode.stop(pid)
    end

    @tag :tmp_dir
    test "loads configured modules before returning", %{tmp_dir: dir} do
      path = Path.join(dir, "preload.maude")
      File.write!(path, "fmod CNODE-PRELOAD is sort Answer . op answer : -> Answer . endfm")

      pid = start_supervised!({CNode, preload_modules: [path]})
      assert {:ok, "answer"} = CNode.execute(pid, "reduce in CNODE-PRELOAD : answer")
    end

    test "fails gracefully with invalid maude path" do
      Process.flag(:trap_exit, true)

      assert {:error, {:cnode_start_failed, _}} =
               CNode.start_link(maude_path: "/nonexistent/maude")
    end
  end

  describe "execute/3" do
    setup :start_worker

    test "executes simple reduce command", %{pid: pid} do
      assert {:ok, "3"} = CNode.execute(pid, "reduce in NAT : 1 + 2")
    end

    test "emits redacted command-start telemetry", %{pid: pid} do
      test_pid = self()
      handler = "cnode-command-start-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:ex_maude, :server, :command_start],
        fn _, measurements, metadata, _ -> send(test_pid, {measurements, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      assert {:ok, "3"} = CNode.execute(pid, "reduce in NAT : 1 + 2")

      assert_receive {%{command_bytes: bytes}, %{backend: :cnode} = metadata}
      assert bytes == byte_size("reduce in NAT : 1 + 2 .")
      refute Map.has_key?(metadata, :command)
    end

    test "a syntax error leaves the session ready for the next command", %{pid: pid} do
      assert {:error, %ExMaude.Error{}} = CNode.execute(pid, "reduce in NAT : 1 + .")
      assert {:ok, "2"} = CNode.execute(pid, "reduce in NAT : 1 + 1 .")
    end

    test "handles multiple sequential commands", %{pid: pid} do
      for i <- 1..10 do
        assert {:ok, result} = CNode.execute(pid, "reduce in NAT : #{i} + #{i} .")
        assert result == Integer.to_string(i * 2)
      end
    end

    test "preserves quoted diagnostic words in string results", %{pid: pid} do
      assert {:ok, ~s("Warning: text")} =
               CNode.execute(pid, ~s(reduce in STRING : "Warning: text" .))
    end

    test "returns responses larger than the former 64 KiB bridge buffer", %{pid: pid} do
      payload = String.duplicate("x", 100_000)

      assert {:ok, result} =
               CNode.execute(pid, ~s|reduce in STRING : "#{payload}"|, timeout: 10_000)

      assert result == ~s("#{payload}")
    end
  end

  describe "load_file/2" do
    setup :start_worker

    @tag :tmp_dir
    test "loads a usable module from a path with spaces", %{pid: pid, tmp_dir: dir} do
      path = Path.join(dir, "module with spaces.maude")
      File.write!(path, "fmod SPACED is protecting NAT . op n : -> Nat . eq n = 7 . endfm")
      assert :ok = CNode.load_file(pid, path)
      assert {:ok, "7"} = CNode.execute(pid, "reduce in SPACED : n .")
    end

    @tag :tmp_dir
    test "a missing file leaves the worker available", %{pid: pid, tmp_dir: dir} do
      assert {:error, %ExMaude.Error{}} = CNode.load_file(pid, Path.join(dir, "missing.maude"))
      assert {:ok, "3"} = CNode.execute(pid, "reduce in NAT : 1 + 2 .")
    end
  end

  @tag :tmp_dir
  test "a timeout retires the worker and a replacement starts a fresh session", %{tmp_dir: dir} do
    path = Path.join(dir, "loop.maude")
    File.write!(path, "mod CNODE-LOOP is sort S . op a : -> S . rl a => a . endm")
    pid = start_supervised!({CNode, []}, restart: :temporary)
    assert :ok = CNode.load_file(pid, path)
    ref = Process.monitor(pid)

    assert {:error, %ExMaude.Error{type: :timeout}} =
             CNode.execute(pid, "rewrite in CNODE-LOOP : a .", timeout: 300)

    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, {:bridge_failure, :timeout}}},
                   2_000

    replacement = start_supervised!({CNode, []}, id: :replacement, restart: :temporary)
    assert {:ok, "42"} = CNode.execute(replacement, "reduce in NAT : 40 + 2 .")
  end

  describe "protocol fixtures" do
    test "continuous partial output cannot extend the command deadline" do
      pid = start_supervised!({CNode, maude_path: @fake_drip}, restart: :temporary)

      started_at = System.monotonic_time(:millisecond)
      assert {:error, %ExMaude.Error{type: :timeout}} = CNode.execute(pid, "drip", timeout: 150)
      elapsed = System.monotonic_time(:millisecond) - started_at

      assert elapsed < 700
    end

    test "prompt-like payload text is preserved without leaking into the next frame" do
      pid = start_supervised!({CNode, maude_path: @fake_maude}, restart: :temporary)

      assert {:ok, response} = CNode.execute(pid, "payload Maude> marker")
      assert response =~ "echo:payload Maude> marker"

      assert {:ok, next_response} = CNode.execute(pid, "marker-b")
      assert next_response =~ "echo:marker-b"
      refute next_response =~ "payload"
    end

    test "an oversized response returns a structured error and retires the worker" do
      pid =
        start_supervised!({CNode, maude_path: @fake_maude, max_response_bytes: 64},
          restart: :temporary
        )

      ref = Process.monitor(pid)

      assert {:error, %ExMaude.Error{type: :response_too_large} = error} =
               CNode.execute(pid, "oversized")

      assert error.details == %{max_response_bytes: 64}

      assert_receive {:DOWN, ^ref, :process, ^pid,
                      {:shutdown, {:bridge_failure, :response_too_large}}},
                     2_000
    end
  end

  describe "bridge ownership" do
    defp bridge(worker), do: Integer.to_string(:sys.get_state(worker).os_pid)

    # The bridge and the interpreter it started.
    defp bridge_tree(worker) do
      tree = OSProcess.tree(:sys.get_state(worker).os_pid)
      assert length(tree) >= 2
      tree
    end

    defp assert_exits(os_pid, attempts) do
      case System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true) do
        {_, 0} when attempts > 0 -> Process.sleep(10) && assert_exits(os_pid, attempts - 1)
        {_, 0} -> flunk("bridge #{os_pid} is still running")
        _ -> :ok
      end
    end

    test "a killed worker takes its bridge and interpreter with it" do
      {:ok, pid} = GenServer.start(CNode, maude_path: @fake_maude)
      tree = bridge_tree(pid)
      Process.exit(pid, :kill)
      assert OSProcess.await_gone(tree) == []
    end

    @tag :tmp_dir
    test "a worker killed during a command leaves no descendant", %{tmp_dir: dir} do
      # The worker's port is the bridge's lifeline, so nothing has to signal it.
      fake = OSProcess.with_env(dir, @fake_maude, "FAKE_MAUDE_JOURNAL", dir)
      {:ok, pid} = GenServer.start(CNode, maude_path: fake)

      # A busy worker does not answer, so its bridge is read first.
      bridge = :sys.get_state(pid).os_pid
      spawn(fn -> CNode.execute(pid, "brood", timeout: 60_000) end)

      brood =
        Enum.find_value(1..300, fn _ ->
          case Path.wildcard(Path.join(dir, "*.brood")) do
            [file] -> Integer.parse(String.trim(File.read!(file)))
            _ -> Process.sleep(10) && nil
          end
        end)

      assert {child, ""} = brood
      tree = OSProcess.tree(bridge)
      assert length(tree) == 3
      assert child in tree

      killed = System.monotonic_time(:millisecond)
      Process.exit(pid, :kill)
      assert OSProcess.await_gone(tree) == []
      assert System.monotonic_time(:millisecond) - killed < 2_000
    end

    test "a supervisor shutdown stops the bridge and its interpreter" do
      {:ok, supervisor} =
        Supervisor.start_link([{CNode, maude_path: @fake_maude}], strategy: :one_for_one)

      [{_, pid, _, _}] = Supervisor.which_children(supervisor)
      tree = bridge_tree(pid)
      :ok = Supervisor.stop(supervisor)
      assert OSProcess.await_gone(tree, 0) == []
    end

    test "a command that outlasts the node's tick time keeps its connection" do
      name = "tick_#{System.pid()}_#{System.unique_integer([:positive])}"

      assert {:ok, report} =
               DisposableVM.run("cnode_tick_probe.exs", [@fake_maude, "9"],
                 sname: name,
                 erl: "-kernel net_ticktime 4"
               )

      assert report.ticktime == 4
      assert report.elapsed >= 9_000
      assert {:ok, answer} = report.result
      assert answer =~ "echo:delay 9 tick"
      assert {:ok, again} = report.again
      assert again =~ "echo:after"
      refute report.lost
    end

    test "a worker retires when its caller dies, long before the command timeout" do
      pid = start_supervised!({CNode, maude_path: @fake_maude}, restart: :temporary)
      os_pid = bridge(pid)
      ref = Process.monitor(pid)
      {caller, caller_ref} = spawn_monitor(fn -> CNode.execute(pid, "hang", timeout: 60_000) end)
      Process.sleep(200)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_ref, _, _, :killed}
      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :caller_lost}}, 5_000
      assert_exits(os_pid, 0)
    end

    test "a failed caller returns only after its worker is gone" do
      pid = start_supervised!({CNode, maude_path: @fake_maude}, restart: :temporary)
      assert {:error, %ExMaude.Error{type: :timeout}} = CNode.execute(pid, "hang", timeout: 100)
      refute Process.alive?(pid)
    end
  end

  test "stopping a connected worker ends its session" do
    pid = start_supervised!({CNode, []}, restart: :temporary)
    assert CNode.alive?(pid)
    assert :ok = CNode.stop(pid)
    refute Process.alive?(pid)
    refute CNode.alive?(pid)
  end

  test "blocked writes respect the command timeout" do
    path = Path.expand("../../support/fake_blocked_input.sh", __DIR__)
    pid = start_supervised!({CNode, maude_path: path}, restart: :temporary)
    ref = Process.monitor(pid)

    assert {:error, %ExMaude.Error{type: :timeout}} =
             CNode.execute(pid, String.duplicate("x", 1_000_000), timeout: 50)

    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
  end

  @tag :integration
  @tag timeout: 120_000
  test "Maude preserves quotes and UTF-8 across consecutive commands" do
    pid = start_supervised!({CNode, []}, restart: :temporary)
    ExMaude.StringCorpus.round_trip!(CNode, pid)
  end
end
