defmodule ExMaude.Backend.PortTest do
  @moduledoc false

  use ExUnit.Case, async: false

  alias ExMaude.Backend.Port
  alias ExMaude.Error

  @tag :tmp_dir
  test "startup fails when the configured executable does not exist", %{tmp_dir: dir} do
    Process.flag(:trap_exit, true)
    path = Path.join(dir, "no-maude-here")
    assert {:error, {%RuntimeError{message: message}, _}} = Port.start_link(maude_path: path)
    assert message =~ path
  end

  test "a stopped server cannot accept commands" do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000

    refute Port.alive?(pid)
    assert {:noproc, _} = catch_exit(Port.execute(pid, "test", timeout: 100))
  end

  describe "Maude session" do
    @describetag :integration

    test "stop ends a live interpreter session" do
      pid = start_supervised!({Port, []}, restart: :temporary)
      assert Port.alive?(pid)
      assert :ok = Port.stop(pid)
      refute Process.alive?(pid)
      refute Port.alive?(pid)
    end

    test "keeps successive results separate across modules" do
      pid = start_supervised!({Port, []})
      assert {:ok, "10"} = Port.execute(pid, "reduce in NAT : 10 .")
      assert {:ok, "20"} = Port.execute(pid, "reduce in NAT : 20 .")
      assert {:ok, "false"} = Port.execute(pid, "reduce in BOOL : true and false .")
    end

    @tag :tmp_dir
    test "recovers from a syntax error and a missing file", %{tmp_dir: dir} do
      pid = start_supervised!({Port, []})
      assert {:error, %Error{}} = Port.execute(pid, "reduce in NAT : invalid$$syntax .")
      assert {:error, %Error{}} = Port.load_file(pid, Path.join(dir, "missing.maude"))
      assert {:ok, "3"} = Port.execute(pid, "reduce in NAT : 1 + 2 .")
    end

    @tag :tmp_dir
    test "loads a usable module from a path with spaces", %{tmp_dir: dir} do
      path = Path.join(dir, "module with spaces.maude")
      File.write!(path, "fmod SPACED is protecting NAT . op n : -> Nat . eq n = 7 . endfm")
      pid = start_supervised!({Port, []})

      assert :ok = Port.load_file(pid, path)
      assert {:ok, "7"} = Port.execute(pid, "reduce in SPACED : n .")
    end

    test "reports startup and command completion for the same worker" do
      handler = make_ref()
      start = [:ex_maude, :server, :start]
      complete = [:ex_maude, :server, :command_complete]

      :ok =
        :telemetry.attach_many(
          handler,
          [start, complete],
          fn event, measurements, metadata, recipient ->
            send(recipient, {event, measurements, metadata})
          end,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      pid = start_supervised!({Port, []})
      assert_received {^start, _, %{pid: ^pid, backend: :port}}
      assert {:ok, "2"} = Port.execute(pid, "reduce in NAT : 1 + 1 .")

      # The worker replies before emitting the completion event.
      assert_receive {^complete, %{response_size: bytes, system_time: timestamp},
                      %{pid: ^pid, backend: :port, result: :ok}},
                     1_000

      assert is_integer(bytes) and bytes > 0
      assert is_integer(timestamp)
    end
  end

  @tag :integration
  @tag timeout: 120_000
  test "Maude preserves quotes and UTF-8 across consecutive commands" do
    pid = start_supervised!({Port, []}, restart: :temporary)
    ExMaude.StringCorpus.round_trip!(Port, pid)
  end
end
