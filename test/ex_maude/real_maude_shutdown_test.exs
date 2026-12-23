defmodule ExMaude.RealMaudeShutdownTest do
  @moduledoc """
  Checks process trees after a disposable VM stops, halts, crashes or receives
  `SIGKILL`. Real Maude workers are rewriting or waiting for a timer, another
  interpreter or a shell command when the VM exits.
  """

  use ExUnit.Case, async: true

  alias ExMaude.{Backend, Binary, DisposableVM, Guard, NIFCase, OSProcess}

  @states Path.expand("../support/real_maude_states.maude", __DIR__)

  # How the VM ends and the exit status that gives it.
  @exits [stop: 0, halt: 0, crash: 1, kill: 137]

  @moduletag :integration
  @moduletag :tmp_dir
  @moduletag timeout: 120_000

  unless Guard.available?(), do: @moduletag(skip: "maude_guard not built")

  for state <- ~w(spin sleep meta shell) do
    describe "a real Maude in state #{state} is not left behind by" do
      @describetag state: state

      test "port", %{tmp_dir: dir, state: state} do
        assert_nothing_left("port", state, dir)
      end

      @tag :nif
      unless NIFCase.nif_available?(), do: @tag(skip: "NIF not built")

      test "nif", %{tmp_dir: dir, state: state} do
        assert_nothing_left("nif", state, dir)
      end

      @tag :cnode
      unless Backend.available?(:cnode), do: @tag(skip: "maude_bridge not built")

      test "cnode", %{tmp_dir: dir, state: state} do
        assert_nothing_left("cnode", state, dir)
      end
    end
  end

  # The four ways to end the VM run side by side, each in its own VM.
  defp assert_nothing_left(backend, state, dir) do
    maude = Binary.find() || flunk("these tests require a Maude executable")

    @exits
    |> Task.async_stream(&end_while_busy(backend, maude, state, dir, &1), timeout: 100_000)
    |> Enum.each(fn {:ok, {exit, outcome}} ->
      assert {:ok, report} = outcome, "#{backend}, #{state}, #{exit}: no report"
      assert report.ready, "#{backend}, #{state}, #{exit}: #{inspect(report)}"
      assert %{in_use: 2} = report.status

      left = OSProcess.await_gone(List.flatten(report.trees), 3_000)

      assert left == [],
             "#{backend}, #{state}, #{exit}: #{inspect(left)} outlived the VM, " <>
               "of #{inspect(report.trees)}"
    end)
  end

  defp end_while_busy(backend, maude, state, dir, {exit, status}) do
    journal = Path.join(dir, to_string(exit))
    File.mkdir_p!(journal)
    File.chmod!(journal, 0o700)

    # Parallel distributed VMs must not race to create the same Erlang cookie.
    env = [{"HOME", journal}, {"ERL_CRASH_DUMP", "/dev/null"}]

    name = "real_#{System.pid()}_#{System.unique_integer([:positive])}"
    # Exercise an explicit node host even on machines with a different OS name.
    distribution = if backend == "cnode", do: [sname: "#{name}@localhost"], else: []

    opts = [erl: "+SDio 10", env: env, status: status, watchdog: 90] ++ distribution

    args = [backend, maude, @states, journal, state, to_string(exit)]
    {exit, DisposableVM.run("real_maude_probe.exs", args, opts)}
  end
end
