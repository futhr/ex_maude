# Runs in a disposable VM started with `+SDio 1`; see dispatch_expiry_test.exs.
# Draining is permanent for a VM, so it cannot run inside the main suite.
#
# Usage: nif_shutdown_probe.exs FAKE_MAUDE JOURNAL_DIR
#
# Prints one `PROBE <base64 term>` line. The parent checks the child PIDs after
# this VM has halted.

[fake, journal] = System.argv()
^journal = System.fetch_env!("FAKE_MAUDE_JOURNAL")
alias ExMaude.Backend.NIF

# Loading a module reads a file, which would wait for the occupied scheduler.
:ok = Application.load(:ex_maude)

for app <- [:kernel, :stdlib, :elixir, :logger, :poolboy, :ex_maude] do
  _ = Application.load(app)
  {:ok, modules} = :application.get_key(app, :modules)
  :code.ensure_modules_loaded(modules)
end

{:ok, _} = Application.ensure_all_started(:telemetry)

pool = fn name ->
  ExMaude.Pool.child_spec(
    name: name,
    worker_module: NIF,
    pool_size: 2,
    pool_max_overflow: 0,
    maude_path: fake,
    preload_modules: []
  )
end

{:ok, supervisor} = Supervisor.start_link([pool.(:shutdown_probe)], strategy: :one_for_one)
[busy, idle] = for {_, pid, _, _} <- GenServer.call(:shutdown_probe, :get_all_workers), do: pid
pids = for worker <- [busy, idle], do: NIF.Native.child_pid(:sys.get_state(worker).handle)

# Occupy the only dirty I/O scheduler far longer than this probe may take.
spawn(fn -> NIF.execute(busy, "hang", timeout: 60_000) end)

# Inspecting a process inside a dirty NIF waits for that NIF, and file reads
# need the occupied scheduler, so an external shell watches the journal.
script = ~S"""
i=0
while [ $i -lt 500 ]; do
  grep -q '^hang' "$1"/* 2>/dev/null && exit 0
  sleep 0.01
  i=$((i+1))
done
exit 1
"""

port =
  Port.open({:spawn_executable, ~c"/bin/sh"}, [
    :exit_status,
    args: ["-c", script, "sh", journal]
  ])

saturated? = receive do: ({^port, {:exit_status, status}} -> status == 0)

{:error, {:pending, owned_while_running}} = NIF.drain(50)

started = System.monotonic_time(:millisecond)
:ok = Supervisor.stop(supervisor)
drained = NIF.drain(5_000)
elapsed = System.monotonic_time(:millisecond) - started

Process.flag(:trap_exit, true)
refused = NIF.start_link(maude_path: fake, pool: :refused, preload_modules: [])

result = %{
  pids: pids,
  saturated?: saturated?,
  owned_while_running: owned_while_running,
  drained: drained,
  elapsed_ms: elapsed,
  refused: refused
}

IO.puts("PROBE " <> Base.encode64(:erlang.term_to_binary(result)))
