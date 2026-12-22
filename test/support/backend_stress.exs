# Randomized stress run for one backend; see test/ex_maude/backend/stress_test.exs.
#
# Usage: backend_stress.exs BACKEND SECONDS SEED FAKE_MAUDE JOURNAL_DIR
#
# Runs in a disposable VM so that thread and process counts are meaningful.
# Phase `a` mixes ordinary commands with tight timeouts, killed callers,
# expired deadlines, crashes and oversized output. Phase `b` adds killed and
# suspended workers, and once leaves a command queued on a suspended worker
# until its caller has given up. Prints one `STRESS <base64 term>` line.
#
# The fake interpreter journals every command it receives, one file per
# interpreter. That is the ground truth the invariants are checked against:
#
#   * a command reported as never dispatched is in no journal
#   * no command follows one whose caller did not see it succeed
#   * every response belongs to its own command, delivered exactly once

defmodule Stress do
  @moduledoc false

  @pool :stress
  @size 4
  @overflow 2
  @clients 12
  @id ~r/[abr]\d+-\d+/

  @kinds [
    normal: 40,
    race: 20,
    hang: 8,
    kill: 10,
    kill_hang: 2,
    expired: 8,
    die: 4,
    big: 4,
    utf8: 4
  ]
  @commands ~w(ping delay hang die oversized invalid_utf8)

  # What a caller may see for each kind without anything else having failed.
  @expected %{
    normal: [:ok],
    race: [:ok, :timeout, :not_dispatched],
    hang: [:timeout, :not_dispatched],
    kill: [:ok, :killed],
    kill_hang: [:killed],
    expired: [:ok, :timeout, :not_dispatched, {:pool, :timeout}],
    die: [{:error, :maude_crash}],
    big: [{:error, :response_too_large}],
    utf8: [:ok, {:error, :nif_error}],
    recovery: [:ok],
    abandoned: [:timeout],
    follow_up: [:ok]
  }

  @spec run([String.t()]) :: map()
  def run([backend, seconds, seed, fake, journal]) do
    module =
      Map.fetch!(
        %{
          "port" => ExMaude.Backend.Port,
          "nif" => ExMaude.Backend.NIF,
          "cnode" => ExMaude.Backend.CNode
        },
        backend
      )

    ^journal = System.fetch_env!("FAKE_MAUDE_JOURNAL")
    seed = String.to_integer(seed)
    millis = String.to_integer(seconds) * 1_000

    # Loading a module reads a file, which can wait for a saturated scheduler.
    for app <- [:kernel, :stdlib, :elixir, :logger, :telemetry, :poolboy, :ex_maude] do
      _ = Application.load(app)
      {:ok, modules} = :application.get_key(app, :modules)
      :code.ensure_modules_loaded(modules)
    end

    {:ok, _} = Application.ensure_all_started(:telemetry)
    Application.put_env(:ex_maude, :telemetry_include_commands, true)
    Logger.configure(level: :emergency)

    :ets.new(:stress_outcomes, [:named_table, :public, :set])
    :ets.new(:stress_events, [:named_table, :public, :ordered_set])
    :ets.new(:stress_stalls, [:named_table, :public, :set])

    :telemetry.attach_many(
      "stress",
      [[:ex_maude, :server, :command_start], [:ex_maude, :server, :command_complete]],
      &__MODULE__.handle/4,
      nil
    )

    spec =
      ExMaude.Pool.child_spec(
        name: @pool,
        worker_module: module,
        pool_size: @size,
        pool_max_overflow: @overflow,
        maude_path: fake,
        use_pty: false,
        preload_modules: [],
        max_response_bytes: 200
      )

    # Warm up once so lazily created threads and processes are in the baseline.
    {:ok, warm} = Supervisor.start_link([spec], strategy: :one_for_one)
    {:ok, _} = ExMaude.Maude.execute("ping r0-0", pool: @pool)
    :ok = Supervisor.stop(warm)
    settle_native(backend)
    baseline = %{threads: threads(), processes: length(Process.list())}

    {:ok, supervisor} =
      Supervisor.start_link([spec], strategy: :one_for_one, max_restarts: 10_000)

    phase_a = phase("a", millis, seed, false)
    recovery_a = recover("r1")
    phase_b = phase("b", millis, seed, true)
    recovery_b = recover("r2")

    :ok = Supervisor.stop(supervisor)
    native = settle_native(backend)
    Process.sleep(200)

    journals = read_journals(journal)

    %{
      backend: backend,
      seed: seed,
      dirty_io_schedulers: :erlang.system_info(:dirty_io_schedulers),
      interpreters: length(journals),
      operations: operations(),
      phases: %{a: phase_a, b: phase_b},
      recovery: %{a: recovery_a, b: recovery_b},
      stalls: %{short: stalls(false), long: stalls(true)},
      refused: refused(),
      outcomes: tally(),
      normal_latency_ms: latency(),
      collateral: collateral(),
      violations: violations(journals),
      leaks: leaks(journals, baseline, native)
    }
  end

  # Telemetry

  @spec handle([atom()], map(), map(), term()) :: true
  def handle([:ex_maude, :server, event], _, metadata, _) do
    data = if event == :command_start, do: metadata[:command], else: metadata[:outcome]
    key = {System.unique_integer([:monotonic]), metadata.pid}
    :ets.insert(:stress_events, {key, event, data})
  end

  # Workload

  defp phase(name, millis, seed, chaos?) do
    started = now()
    stop_at = started + millis
    chaos = if chaos?, do: spawn(fn -> chaos(stop_at) end)
    ambush = if chaos?, do: Task.async(&ambush/0)

    1..@clients
    |> Enum.map(&Task.async(fn -> client(name, &1, stop_at, seed) end))
    |> Task.await_many(millis + 60_000)

    if chaos, do: Process.exit(chaos, :kill)
    %{wall_ms: now() - started, ambush: ambush && Task.await(ambush, 60_000)}
  end

  defp client(phase, number, stop_at, seed) do
    :rand.seed(:exsss, {seed, number, :erlang.phash2(phase)})
    loop(phase, number, stop_at, 0)
  end

  defp loop(phase, number, stop_at, sequence) do
    if now() < stop_at do
      id = "#{phase}#{number}-#{sequence}"
      kind = pick(:rand.uniform(100), @kinds)
      started = now()
      outcome = operate(kind, id)
      :ets.insert(:stress_outcomes, {id, kind, outcome, now() - started})
      loop(phase, number, stop_at, sequence + 1)
    end
  end

  defp pick(roll, [{kind, weight} | rest]) do
    if roll <= weight, do: kind, else: pick(roll - weight, rest)
  end

  defp operate(:normal, id) do
    case :rand.uniform(2) do
      1 -> execute("ping #{id}", timeout: 5_000)
      2 -> execute("delay 0.00#{:rand.uniform(5)} #{id}", timeout: 5_000)
    end
  end

  defp operate(:race, id) do
    delay = 10 + :rand.uniform(50)
    timeout = max(delay + :rand.uniform(31) - 16, 1)
    execute("delay #{seconds(delay)} #{id}", timeout: timeout)
  end

  defp operate(:hang, id), do: execute("hang #{id}", timeout: 30 + :rand.uniform(50))

  defp operate(:kill, id) do
    delay = 5 + :rand.uniform(75)
    command = "delay #{seconds(delay)} #{id}"
    killed(fn -> execute(command, timeout: 2_000) end, :rand.uniform(delay + 10) - 1)
  end

  # The worker would otherwise stay busy for the whole timeout.
  defp operate(:kill_hang, id) do
    killed(fn -> execute("hang #{id}", timeout: 3_000) end, 10 + :rand.uniform(20))
  end

  defp operate(:expired, id) do
    deadline = now() + :rand.uniform(5) - 3
    execute("ping #{id}", timeout: 1_000, deadline_ms: deadline)
  end

  defp operate(:die, id), do: execute("die #{id}", timeout: 1_000)
  defp operate(:big, id), do: execute("oversized #{id}", timeout: 1_000)
  defp operate(:utf8, id), do: execute("invalid_utf8 #{id}", timeout: 1_000)

  defp seconds(millis), do: :erlang.float_to_binary(millis / 1_000, decimals: 3)

  defp execute(command, opts) do
    case ExMaude.Maude.execute(command, [pool: @pool] ++ opts) do
      {:ok, response} -> {:ok, response}
      {:error, %{type: :timeout, details: %{dispatched: false}}} -> :not_dispatched
      {:error, %{type: :timeout}} -> :timeout
      {:error, %{type: :pool_error, details: details}} -> {:pool, simplify(details[:reason])}
      {:error, %{type: type}} -> {:error, type}
    end
  end

  defp simplify({:worker_stopped, reason}), do: {:worker_stopped, simplify(reason)}
  defp simplify({reason, {GenServer, :call, _}}), do: simplify(reason)
  defp simplify({kind, detail}) when is_atom(kind) and is_atom(detail), do: {kind, detail}
  defp simplify({kind, _}) when is_atom(kind), do: kind
  defp simplify(reason) when is_atom(reason), do: reason
  defp simplify(_), do: :other

  # Runs `fun` in a process that is killed after `after_ms`, unless it reported first.
  defp killed(fun, after_ms) do
    parent = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        send(parent, {ref, fun.()})
        Process.sleep(:infinity)
      end)

    timer = Process.send_after(self(), {:kill, ref}, after_ms)

    outcome =
      receive do
        {^ref, outcome} -> outcome
        {:kill, ^ref} -> nil
      end

    Process.cancel_timer(timer)
    Process.exit(pid, :kill)
    receive do: ({:DOWN, ^monitor, _, _, _} -> :ok)

    # A result sent just before the kill precedes the DOWN message.
    outcome =
      outcome ||
        receive do
          {^ref, outcome} -> outcome
        after
          0 -> :killed
        end

    receive do: ({:kill, ^ref} -> :ok), after: (0 -> :ok)
    outcome
  end

  defp chaos(stop_at) do
    Process.sleep(100 + :rand.uniform(250))

    if now() < stop_at do
      # The ambushed worker is left alone so that its queue is seen through.
      disturb(workers() -- ambushed(), stop_at)
      chaos(stop_at)
    end
  end

  defp disturb([], _), do: :ok

  defp disturb(workers, stop_at) do
    worker = Enum.random(workers)
    # A long stall has to end inside the phase.
    long = if stop_at - now() > 2_000, do: [:long_stall], else: []

    case Enum.random([:kill, :kill, :kill, :stall, :stall, :stall, :stall] ++ long) do
      :kill -> Process.exit(worker, :kill)
      :stall -> spawn(fn -> stall(worker, 30 + :rand.uniform(90)) end)
      # Longer than the second a caller waits past a short timeout.
      :long_stall -> spawn(fn -> stall(worker, 1_100 + :rand.uniform(300)) end)
    end
  end

  # A suspend that times out still takes effect later, so always resume.
  defp stall(worker, millis) do
    try do
      :sys.suspend(worker, 1_000)
      :ets.update_counter(:stress_stalls, millis > 1_000, 1, {millis > 1_000, 0})
      Process.sleep(millis)
    catch
      :exit, _ -> :ok
    after
      try do
        :sys.resume(worker, 5_000)
      catch
        :exit, _ -> :ok
      end
    end
  end

  # Holds a worker as a slow client would, stalls it, and leaves a command on
  # it whose caller gives up before the stall ends. The worker must refuse that
  # command when it resumes. The follow-up shares its session, so the journal
  # shows whether it did.
  defp ambush(attempts \\ 50) do
    if attempts == 50, do: Process.sleep(100)

    case ExMaude.Pool.transaction(&ambush_worker/1, pool: @pool, checkout_timeout: 10_000) do
      # The pool handed out a worker that was already stopping.
      :stopping when attempts > 1 -> ambush(attempts - 1)
      result -> result
    end
  end

  defp ambush_worker(worker) do
    :ets.insert(:stress_stalls, {:ambushed, worker})
    :ok = :sys.suspend(worker, 5_000)
    abandoned = direct(worker, :abandoned, 100)
    :ok = :sys.resume(worker, 5_000)
    # Long enough for a worker that wrongly ran the command to finish it.
    Process.sleep(50)
    %{abandoned: abandoned, follow_up: brief(direct(worker, :follow_up, 5_000))}
  catch
    :exit, _ -> :stopping
  after
    :ets.delete(:stress_stalls, :ambushed)
  end

  defp ambushed, do: for({:ambushed, worker} <- :ets.tab2list(:stress_stalls), do: worker)

  defp direct(worker, kind, timeout) do
    id = "b0-#{System.unique_integer([:positive])}"

    outcome =
      try do
        case ExMaude.Server.execute(worker, "ping #{id}", timeout: timeout) do
          {:ok, response} -> {:ok, response}
          {:error, %{type: :timeout}} -> :timeout
          {:error, %{type: type}} -> {:error, type}
        end
      catch
        :exit, _ -> :exit
      end

    :ets.insert(:stress_outcomes, {id, kind, outcome, 0})
    outcome
  end

  defp workers do
    for {_, pid, _, _} <- GenServer.call(@pool, :get_all_workers, 1_000), is_pid(pid), do: pid
  catch
    :exit, _ -> []
  end

  # Liveness

  defp recover(prefix) do
    started = now()

    full? =
      eventually(10_000, fn ->
        match?(%{available: @size, overflow: 0, in_use: 0}, ExMaude.Pool.status(pool: @pool))
      end)

    for sequence <- 1..(@size * 3) do
      id = "#{prefix}-#{sequence}"
      :ets.insert(:stress_outcomes, {id, :recovery, execute("ping #{id}", timeout: 5_000), 0})
    end

    %{pool_full?: full?, ms: now() - started}
  end

  defp settle_native("nif") do
    drained? = eventually(5_000, fn -> ExMaude.Backend.NIF.Native.cleanup_status() == {0, 0} end)
    %{drained?: drained?, status: ExMaude.Backend.NIF.Native.cleanup_status()}
  end

  defp settle_native(_), do: %{}

  defp leaks(journals, baseline, native) do
    pids = Enum.map(journals, fn {file, _} -> hd(String.split(file, ".")) end)

    gone? = fn pid ->
      match?(
        {_, status} when status != 0,
        System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
      )
    end

    eventually(5_000, fn -> Enum.all?(pids, gone?) end)
    eventually(2_000, fn -> (threads() || 0) <= (baseline.threads || 0) end)

    %{
      surviving_children: Enum.reject(pids, gone?),
      threads: {baseline.threads, threads()},
      processes: {baseline.processes, length(Process.list())},
      native: native
    }
  end

  defp threads do
    pid = System.pid()

    case :os.type() do
      {:unix, :darwin} ->
        {output, 0} = System.cmd("ps", ["-M", "-p", pid])
        length(String.split(output, "\n", trim: true)) - 1

      _ ->
        case File.ls("/proc/#{pid}/task") do
          {:ok, tasks} -> length(tasks)
          # No portable way to count threads here; the check is skipped.
          {:error, _} -> nil
        end
    end
  end

  # Invariants

  defp read_journals(directory) do
    for file <- File.ls!(directory) do
      {file,
       directory
       |> Path.join(file)
       |> File.read!()
       |> String.split("\n")
       |> Enum.flat_map(&command_id/1)}
    end
  end

  # After its output pipe closes, the shell flushes unsent responses into the
  # journal with the next entry. Only lines that start with a command count.
  defp command_id("Maude> " <> line), do: command_id(line)

  defp command_id(line) do
    if String.starts_with?(line, @commands), do: List.flatten(Regex.scan(@id, line)), else: []
  end

  defp violations(journals) do
    outcomes =
      Map.new(:ets.tab2list(:stress_outcomes), fn {id, _, outcome, _} -> {id, outcome} end)

    echoless = MapSet.new(for {id, :utf8, _, _} <- :ets.tab2list(:stress_outcomes), do: id)

    worker = worker_outcomes()
    delivered = Enum.frequencies(Enum.flat_map(journals, &elem(&1, 1)))

    reused =
      for {file, ids} <- journals,
          [id, next] <- Enum.chunk_every(ids, 2, 1, :discard),
          not settled?(outcomes[id], worker[id]) do
        {:session_reused, file, id, brief(outcomes[id]), worker[id], next}
      end

    per_command =
      Enum.flat_map(outcomes, fn {id, outcome} ->
        command = %{id: id, worker: worker[id], echoless?: id in echoless}
        judge(outcome, Map.get(delivered, id, 0), command)
      end)

    %{count: length(reused) + length(per_command), sample: Enum.take(reused ++ per_command, 12)}
  end

  # What one command's outcome and its number of deliveries say together.
  defp judge(unsent, count, command)
       when unsent in [:not_dispatched, {:pool, :timeout}] and count > 0,
       do: [{:undispatched_but_delivered, command.id, unsent}]

  defp judge({:ok, _}, count, command) when count != 1,
    do: [{:ok_but_delivered, count, command.id}]

  defp judge({:ok, response}, _, command) do
    own? = command.echoless? or List.flatten(Regex.scan(@id, response)) == [command.id]

    if own? and command.worker == :ok,
      do: [],
      else: [{:wrong_response, command.id, response, command.worker}]
  end

  defp judge(_, count, command) when count > 1, do: [{:delivered_twice, command.id}]
  defp judge(_, _, _), do: []

  # A later command may share a session only with commands that visibly succeeded.
  defp settled?({:ok, _}, _), do: true
  # The caller may have died holding a reply; then the worker saw it alive.
  defp settled?(:killed, worker) when worker in [:ok, :error], do: true
  defp settled?(_, _), do: false

  defp worker_outcomes do
    :stress_events
    |> :ets.tab2list()
    |> Enum.group_by(fn {{_, pid}, _, _} -> pid end)
    |> Enum.flat_map(fn {_, events} ->
      {done, current} =
        Enum.reduce(events, {[], nil}, fn
          {_, :command_start, command}, {done, current} ->
            {close(done, current, :unfinished),
             List.first(List.flatten(Regex.scan(@id, command)))}

          {_, :command_complete, outcome}, {done, current} ->
            {close(done, current, outcome), nil}
        end)

      close(done, current, :unfinished)
    end)
    |> Map.new()
  end

  defp close(done, nil, _), do: done
  defp close(done, id, outcome), do: [{id, outcome} | done]

  defp operations do
    :stress_outcomes
    |> :ets.tab2list()
    |> Enum.frequencies_by(fn {id, _, _, _} -> String.first(id) end)
  end

  defp stalls(long?) do
    case :ets.lookup(:stress_stalls, long?) do
      [{_, count}] -> count
      [] -> 0
    end
  end

  # Commands a worker refused because their caller had given up or was gone.
  defp refused do
    :stress_events
    |> :ets.tab2list()
    |> Enum.frequencies_by(fn {_, _, data} -> data end)
    |> Map.take([:dispatch_expired, :caller_lost, :late_completion])
  end

  defp tally do
    :stress_outcomes
    |> :ets.tab2list()
    |> Enum.frequencies_by(fn {_, kind, outcome, _} -> {kind, brief(outcome)} end)
    |> Enum.sort()
  end

  defp latency do
    for phase <- ["a", "b"], into: %{} do
      sorted =
        Enum.sort(
          for {id, :normal, _, ms} <- :ets.tab2list(:stress_outcomes),
              String.first(id) == phase,
              do: ms
        )

      at = fn percent ->
        Enum.at(sorted, min(div(length(sorted) * percent, 100), length(sorted) - 1))
      end

      {phase, %{p50: at.(50), p99: at.(99), max: List.last(sorted)}}
    end
  end

  defp collateral do
    :stress_outcomes
    |> :ets.tab2list()
    |> Enum.reject(fn {_, kind, outcome, _} -> brief(outcome) in @expected[kind] end)
    |> Enum.frequencies_by(fn {id, kind, outcome, _} ->
      {String.first(id), kind, brief(outcome)}
    end)
    |> Enum.sort()
  end

  defp brief({:ok, _}), do: :ok
  defp brief(outcome), do: outcome

  defp eventually(millis, check) do
    stop_at = now() + millis

    Stream.repeatedly(fn ->
      check.() or (Process.sleep(10) && now() >= stop_at && :timeout)
    end)
    |> Enum.find(& &1) == true
  end

  defp now, do: System.monotonic_time(:millisecond)
end

IO.puts("STRESS " <> Base.encode64(:erlang.term_to_binary(Stress.run(System.argv()))))
