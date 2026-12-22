defmodule ExMaude.Backend.DispatchExpiryTest do
  @moduledoc """
  Checks that a command whose caller has given up never reaches Maude.

  Each scenario runs in its own VM with a single dirty I/O scheduler, so one
  blocked NIF command saturates it. The fake interpreter journals every command
  it receives, which observes delivery independently of any reply.
  """

  use ExMaude.NIFCase, async: true

  alias ExMaude.Error

  @fake_maude Path.expand("../../support/fake_maude.sh", __DIR__)
  @support Path.expand("../../support", __DIR__)

  @moduletag :tmp_dir
  @moduletag timeout: 60_000

  describe "Port" do
    @describetag skip: false

    test "delivers the marker when nothing delays the worker", %{tmp_dir: dir} do
      assert %{outcome: {:ok, _}, marker_delivered?: true} = expiry("port", "control", dir)
    end

    test "completes while every dirty I/O scheduler is busy", %{tmp_dir: dir} do
      result = expiry("port", "saturate", dir)
      assert {:ok, _} = result.outcome
      assert_clean_follow_up(result)
    end

    test "refuses a command that expired before the worker saw it", %{tmp_dir: dir} do
      assert_never_delivered(expiry("port", "suspend", dir))
    end
  end

  describe "NIF" do
    @describetag :nif
    @describetag :integration

    test "delivers the marker when nothing delays the worker", %{tmp_dir: dir} do
      assert %{outcome: {:ok, _}, marker_delivered?: true} = expiry("nif", "control", dir)
    end

    test "refuses a command that expired waiting for a scheduler", %{tmp_dir: dir} do
      result = expiry("nif", "saturate", dir)
      assert result.dirty_io_schedulers == 1
      assert_never_delivered(result)
    end

    test "refuses a command that expired before the worker saw it", %{tmp_dir: dir} do
      assert_never_delivered(expiry("nif", "suspend", dir))
    end

    test "shutdown and drain finish while the only scheduler is occupied", %{tmp_dir: dir} do
      result =
        probe("nif_shutdown_probe.exs", [@fake_maude, dir], [{"FAKE_MAUDE_JOURNAL", dir}])

      assert result.saturated?
      assert result.owned_while_running == 2
      assert result.drained == :ok
      # The blocked command had a 60 second timeout.
      assert result.elapsed_ms < 5_000
      assert {:error, {:nif_start_failed, %Error{message: message}}} = result.refused
      assert message =~ "draining"

      for pid <- result.pids do
        assert {_, status} =
                 System.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true)

        assert status != 0
      end
    end
  end

  defp assert_never_delivered(result) do
    assert {:error, %Error{type: :timeout}} = result.outcome
    refute result.marker_delivered?
    assert_clean_follow_up(result)
  end

  defp assert_clean_follow_up(result) do
    assert result.worker_alive?
    assert {:ok, response} = result.follow_up
    assert response =~ "echo:follow-up"
    refute response =~ "marker"
  end

  defp expiry(backend, mode, dir) do
    probe("dispatch_expiry_probe.exs", [backend, mode, @fake_maude, dir], [
      {"FAKE_MAUDE_JOURNAL", dir}
    ])
  end

  defp probe(script, args, env) do
    paths = Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)])

    # The perl alarm is a watchdog outside the VM under test.
    args =
      Enum.concat([
        ["-e", "alarm 45; exec @ARGV or die", System.find_executable("elixir")],
        ["--erl", "+SDio 1"],
        paths,
        [Path.join(@support, script)],
        args
      ])

    {output, status} =
      System.cmd(System.find_executable("perl"), args, stderr_to_stdout: true, env: env)

    assert status == 0, output
    assert [_, encoded] = Regex.run(~r/^PROBE (\S+)$/m, output), output
    :erlang.binary_to_term(Base.decode64!(encoded))
  end
end
