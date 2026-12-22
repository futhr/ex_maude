defmodule ExMaude.Bench.NIFContention do
  @moduledoc """
  Compares Port and NIF at equal worker counts while unrelated file reads run.

  Every running NIF command occupies a dirty I/O scheduler, which the VM also
  uses for file operations. Each cell keeps `workers` callers busy, one per
  independent worker, and samples an unrelated file read every two
  milliseconds. Samples stay in memory until the cell ends. Failed or
  mismatched commands abort the run.

  Set `BENCH_CELL_MS` to change the time per cell (default: 3000) and
  `BENCH_OUTPUT_DIR` for the JSON report.
  """

  alias ExMaude.Backend

  @workers [1, 4, 6, 12]
  @model """
  fmod BENCH-FIB is
    protecting NAT .
    op fib : Nat -> Nat .
    var N : Nat .
    eq fib(0) = 0 .
    eq fib(1) = 1 .
    eq fib(s s N) = fib(s N) + fib(N) .
  endfm
  """

  @spec run() :: :ok
  def run do
    dir = Path.join(System.tmp_dir!(), "ex_maude_bench_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    model = Path.join(dir, "fib.maude")
    probe = Path.join(dir, "probe")
    File.write!(model, @model)
    File.write!(probe, String.duplicate("x", 4_096))

    try do
      report(measure(model, probe))
    after
      File.rm_rf!(dir)
    end
  end

  defp measure(model, probe) do
    unless Backend.available?(:nif), do: raise("the NIF is not built; set EX_MAUDE_BUILD=1")

    workloads = %{
      "short" => {"reduce in NAT : 1 + 1", "2"},
      "long" => {"reduce in BENCH-FIB : fib(26)", "121393"}
    }

    baseline = cell(ExMaude.Backend.Port, 0, nil, model, probe)

    cells =
      for {name, workload} <- workloads,
          workers <- @workers,
          backend <- [ExMaude.Backend.Port, ExMaude.Backend.NIF] do
        backend
        |> cell(workers, workload, model, probe)
        |> Map.merge(%{workload: name, backend: inspect(backend), workers: workers})
      end

    [Map.merge(baseline, %{workload: "none", backend: "-", workers: 0}) | cells]
  end

  defp cell(module, count, workload, model, probe) do
    workers =
      for _ <- 1..count//1 do
        {:ok, pid} =
          module.start_link(pool: :contention_bench, preload_modules: [model], use_pty: false)

        pid
      end

    stop_at = now() + cell_ms() * 1_000
    file_task = Task.async(fn -> sample_file(probe, stop_at, []) end)

    commands =
      workers
      |> Enum.map(&Task.async(fn -> sample_commands(module, &1, workload, stop_at, []) end))
      |> Enum.flat_map(&Task.await(&1, :infinity))

    file = Task.await(file_task, :infinity)
    Enum.each(workers, &module.stop/1)

    %{
      commands_per_second: Float.round(length(commands) / (cell_ms() / 1_000), 1),
      command_us: percentiles(commands),
      file_read_us: percentiles(file)
    }
  end

  defp sample_commands(module, worker, {command, expected} = workload, stop_at, samples) do
    started = now()

    if started >= stop_at do
      samples
    else
      {:ok, ^expected} = module.execute(worker, command, timeout: 30_000)
      sample_commands(module, worker, workload, stop_at, [now() - started | samples])
    end
  end

  defp sample_file(path, stop_at, samples) do
    started = now()

    if started >= stop_at do
      samples
    else
      {:ok, _} = File.read(path)
      elapsed = now() - started
      Process.sleep(2)
      sample_file(path, stop_at, [elapsed | samples])
    end
  end

  defp percentiles([]), do: nil

  defp percentiles(samples) do
    sorted = samples |> Enum.sort() |> List.to_tuple()
    size = tuple_size(sorted)
    at = fn percent -> elem(sorted, min(div(size * percent, 100), size - 1)) end
    %{samples: size, p50: at.(50), p95: at.(95), p99: at.(99), max: elem(sorted, size - 1)}
  end

  defp report(cells) do
    IO.puts("workload backend workers     cmd/s | command p50/p95/p99 us | file read p50/p95/p99/max us")

    for cell <- cells do
      backend = cell.backend |> String.split(".") |> List.last()

      IO.puts(
        String.pad_trailing(cell.workload, 9) <>
          String.pad_trailing(backend, 8) <>
          String.pad_leading("#{cell.workers}", 7) <>
          String.pad_leading("#{cell.commands_per_second}", 10) <>
          " | " <>
          format(cell.command_us, [:p50, :p95, :p99]) <>
          " | " <> format(cell.file_read_us, [:p50, :p95, :p99, :max])
      )
    end

    path = Path.join(System.get_env("BENCH_OUTPUT_DIR", "bench/output"), "nif_contention.json")
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      Jason.encode!(
        %{
          schema: "ex_maude.nif-contention-benchmark.v1",
          ex_maude: to_string(Application.spec(:ex_maude, :vsn)),
          elixir: System.version(),
          otp: System.otp_release(),
          erts: to_string(:erlang.system_info(:version)),
          architecture: to_string(:erlang.system_info(:system_architecture)),
          schedulers: System.schedulers_online(),
          dirty_io_schedulers: :erlang.system_info(:dirty_io_schedulers),
          cell_ms: cell_ms(),
          cells: cells
        },
        pretty: true
      )
    )

    IO.puts("Report: #{path}")
  end

  defp format(nil, _), do: "-"
  defp format(values, keys), do: Enum.map_join(keys, "/", &to_string(values[&1]))

  defp now, do: System.monotonic_time(:microsecond)
  defp cell_ms, do: String.to_integer(System.get_env("BENCH_CELL_MS", "3000"))
end

ExMaude.Bench.NIFContention.run()
