# Runs in a disposable VM started with `+SDio 1`; see dispatch_expiry_test.exs.
#
# Usage: dispatch_expiry_probe.exs BACKEND BLOCK_MODE FAKE_MAUDE JOURNAL_DIR
#
#   saturate - worker A holds the only dirty I/O scheduler while B is called
#   suspend  - B's GenServer is suspended while B is called
#   control  - B is called with nothing in its way
#
# Prints one `PROBE <base64 term>` line after all commands have settled.
# Dirty I/O is unavailable while A blocks, so readiness is observed by an
# external shell and results are written only at the end.

[backend, mode, fake, journal] = System.argv()

module =
  Map.fetch!(%{"nif" => ExMaude.Backend.NIF, "port" => ExMaude.Backend.Port}, backend)

# Loading a module reads a file, which would wait for the occupied scheduler.
:ok = Application.load(:ex_maude)

for app <- [:kernel, :stdlib, :elixir, :logger, :poolboy, :ex_maude] do
  _ = Application.load(app)
  {:ok, modules} = :application.get_key(app, :modules)
  :code.ensure_modules_loaded(modules)
end

{:ok, _} = Application.ensure_all_started(:telemetry)

# Rust spawns children from the OS environment, which System.put_env/2 does not
# change, so the parent must set this before the VM starts.
^journal = System.fetch_env!("FAKE_MAUDE_JOURNAL")

start = fn ->
  {:ok, pid} =
    module.start_link(maude_path: fake, use_pty: false, pool: :expiry_probe, preload_modules: [])

  Process.unlink(pid)
  pid
end

wait_for_hang = ~S"""
i=0
while [ $i -lt 500 ]; do
  grep -q '^hang' "$1"/* 2>/dev/null && exit 0
  sleep 0.01
  i=$((i+1))
done
exit 1
"""

a = start.()
b = start.()

# Warm B so its interpreter has a journal and is known to be ready.
{:ok, _} = module.execute(b, "warm", timeout: 2_000)

blocker =
  case mode do
    "saturate" ->
      task = Task.async(fn -> module.execute(a, "hang", timeout: 2_000) end)

      port =
        Port.open({:spawn_executable, ~c"/bin/sh"}, [
          :exit_status,
          args: ["-c", wait_for_hang, "sh", journal]
        ])

      receive do
        {^port, {:exit_status, 0}} -> :ok
        {^port, {:exit_status, _}} -> raise "worker A never received its command"
      end

      task

    "suspend" ->
      :ok = :sys.suspend(b)
      nil

    "control" ->
      nil
  end

outcome = module.execute(b, "marker-expired", timeout: 100)

if blocker, do: {:error, %{type: :timeout}} = Task.await(blocker, 10_000)
if mode == "suspend", do: :ok = :sys.resume(b)

# The follow-up is a barrier: B handles its mailbox in order, so an accepted
# marker is journaled before this response returns.
follow_up = module.execute(b, "follow-up", timeout: 2_000)

commands =
  Enum.flat_map(File.ls!(journal), fn file ->
    String.split(File.read!(Path.join(journal, file)), "\n", trim: true)
  end)

result = %{
  outcome: outcome,
  follow_up: follow_up,
  marker_delivered?: Enum.any?(commands, &(&1 =~ "marker-expired")),
  worker_alive?: Process.alive?(b),
  dirty_io_schedulers: :erlang.system_info(:dirty_io_schedulers)
}

if Process.alive?(b), do: module.stop(b)
IO.puts("PROBE " <> Base.encode64(:erlang.term_to_binary(result)))
