defmodule ExMaude.Backend.StressTest do
  @moduledoc """
  Randomized stress runs, each backend in its own VM.

  Twelve clients share a pool of four workers for two phases. The first mixes
  ordinary commands with tight timeouts, killed callers, expired deadlines,
  crashes and oversized output. The second also kills and suspends workers,
  and once leaves a command queued until its caller has given up.
  The fake interpreter journals what it receives, and each run is judged
  against that journal; see `test/support/backend_stress.exs`.

  Excluded by default. Run with `mix test.stress`. `STRESS_SECONDS` sets the
  length of a phase and `--seed` the workload.
  """

  use ExUnit.Case, async: false

  alias ExMaude.{Backend, DisposableVM, NIFCase}

  @moduletag :stress
  @moduletag :tmp_dir
  @moduletag timeout: 300_000

  @fake_maude Path.expand("../../support/fake_maude.sh", __DIR__)

  test "port", %{tmp_dir: dir} do
    assert_sound(stress("port", dir))
  end

  unless NIFCase.nif_available?(), do: @tag(skip: "NIF not built")

  test "nif", %{tmp_dir: dir} do
    assert_sound(stress("nif", dir))
  end

  unless NIFCase.nif_available?(), do: @tag(skip: "NIF not built")

  test "nif with fewer dirty I/O schedulers than workers", %{tmp_dir: dir} do
    result = stress("nif", dir, erl: "+SDio 3")
    assert result.dirty_io_schedulers == 3
    assert_sound(result)
  end

  unless Backend.available?(:cnode), do: @tag(skip: "maude_bridge not built")

  test "cnode", %{tmp_dir: dir} do
    name = "stress_#{System.pid()}_#{System.unique_integer([:positive])}"
    assert_sound(stress("cnode", dir, sname: name))
  end

  defp stress(backend, dir, opts \\ []) do
    seconds = String.to_integer(System.get_env("STRESS_SECONDS", "2"))
    seed = ExUnit.configuration()[:seed]
    args = [backend, to_string(seconds), to_string(seed), @fake_maude, dir]

    opts =
      Keyword.merge(
        [
          marker: "STRESS",
          erl: "+SDio 10",
          env: [{"FAKE_MAUDE_JOURNAL", dir}],
          watchdog: seconds * 2 + 75
        ],
        opts
      )

    assert {:ok, result} = DisposableVM.run("backend_stress.exs", args, opts)
    result
  end

  defp assert_sound(result) do
    report = inspect(Map.delete(result, :outcomes), pretty: true, limit: :infinity)
    %{"a" => quiet, "b" => chaotic} = result.operations
    assert quiet > 50 and chaotic > 50, report
    # A command was left on a stalled worker until its caller gave up. The
    # worker refused it on resuming, and the session stayed usable.
    assert %{abandoned: :timeout, follow_up: :ok} = result.phases.b.ambush, report
    assert Map.get(result.refused, :dispatch_expired, 0) > 0, report

    # Safety: what the interpreters received agrees with what callers were told.
    assert result.violations.count == 0, report

    # Liveness: the pool is whole again and every recovery command succeeded.
    assert result.recovery.a.pool_full? and result.recovery.b.pool_full?, report
    refute Enum.any?(result.collateral, &match?({{"r", _, _}, _}, &1)), report

    # Nothing is left behind.
    assert result.leaks.surviving_children == [], report
    assert_no_growth(result.leaks.threads, 4, report)
    assert_no_growth(result.leaks.processes, 4, report)

    if status = result.leaks.native[:status] do
      assert status == {0, 0}, report
    end

    # Without killed workers, one caller's failure stays its own. A caller
    # that dies frees its worker at once, so nobody queues behind it.
    assert innocent_failures(result, "a") <= quiet * 0.005, report
    assert result.normal_latency_ms["a"].p99 < 2_000, report
  end

  defp assert_no_growth({nil, _}, _, _), do: :ok

  defp assert_no_growth({before, later}, slack, report),
    do: assert(later <= before + slack, report)

  defp innocent_failures(result, phase) do
    Enum.sum(for {{^phase, _, _}, count} <- result.collateral, do: count)
  end
end
