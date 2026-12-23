defmodule ExMaude.RealMaudeShutdownTest do
  @moduledoc """
  Checks against a real Maude that nothing is left behind when the VM ends.

  `ExMaude.PoolShutdownTest` makes the same check with a shell script in
  place of Maude. A script cannot show how Maude itself behaves: what it does
  while it rewrites, while it waits for a timer, and what becomes of the
  processes it starts. Here every worker holds a real interpreter in one of
  four states that the end of its input does not end:

    * `spin` - a reduction that never ends
    * `sleep` - an erewrite that waits for a timer, idle
    * `meta` - an erewrite that waits for a second Maude process it started
    * `shell` - the `ls` directive, waiting for the shell command it ran

  Each case runs in its own VM, which then stops in an orderly way, halts,
  crashes or is killed. Afterwards neither a worker's guard or bridge, nor
  Maude, nor anything Maude started may exist.

  This runs only where Maude is installed: `mix test --include integration`.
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

    name = "real_#{System.pid()}_#{System.unique_integer([:positive])}"
    distribution = if backend == "cnode", do: [sname: name], else: []

    opts =
      [erl: "+SDio 10", env: [{"ERL_CRASH_DUMP", "/dev/null"}], status: status, watchdog: 90] ++
        distribution

    args = [backend, maude, @states, journal, state, to_string(exit)]
    {exit, DisposableVM.run("real_maude_probe.exs", args, opts)}
  end
end
