# Ends a VM while every pool worker is busy with a command that never ends;
# see test/ex_maude/pool_shutdown_test.exs.
#
# Usage: pool_shutdown_probe.exs BACKEND FAKE_MAUDE COMMAND EXIT GUARD
#
#   COMMAND  `hang`, or `brood` for interpreters that also leave a child
#   EXIT     how the VM ends:
#              stop   System.stop/1, the orderly way
#              halt   System.halt/1, which runs no shutdown callback
#              crash  a halt with a slogan, as after an internal error
#              kill   SIGKILL, which runs nothing at all
#   GUARD    `true` or `false`, the pool's `:guard` option
#
# The pool sits in an application's supervision tree, as it does for a user.
# Prints `PROBE <base64 term>` and then ends the VM. The test checks
# afterwards that no interpreter outlived it.

[backend, fake, command, exit, guard] = System.argv()
journal = System.fetch_env!("FAKE_MAUDE_JOURNAL")

module =
  Map.fetch!(
    %{
      "port" => ExMaude.Backend.Port,
      "nif" => ExMaude.Backend.NIF,
      "cnode" => ExMaude.Backend.CNode
    },
    backend
  )

Logger.configure(level: :emergency)
{:ok, _} = Application.ensure_all_started(:telemetry)

spec =
  ExMaude.Pool.child_spec(
    name: :shutdown_probe,
    worker_module: module,
    pool_size: 4,
    pool_max_overflow: 0,
    maude_path: fake,
    use_pty: System.get_env("PROBE_PTY") == "1",
    guard: guard == "true",
    preload_modules: []
  )

defmodule ShutdownProbe.Application do
  @moduledoc false
  use Application

  @impl Application
  def start(_, spec), do: Supervisor.start_link([spec], strategy: :one_for_one)
end

:ok =
  :application.load(
    {:application, :shutdown_probe,
     [
       description: ~c"pool shutdown probe",
       vsn: ~c"1",
       modules: [],
       registered: [],
       applications: [:kernel, :stdlib],
       mod: {ShutdownProbe.Application, spec}
     ]}
  )

:ok = Application.start(:shutdown_probe)

# The process each worker started: a guard, a bridge or the interpreter. A
# busy worker does not answer, so they are read before the commands.
os_pids =
  for {_, worker, _, _} <- GenServer.call(:shutdown_probe, :get_all_workers) do
    case :sys.get_state(worker) do
      %{handle: handle} -> ExMaude.Backend.NIF.Native.child_pid(handle)
      %{os_pid: os_pid} -> os_pid
    end
  end

for number <- 1..4 do
  spawn(fn ->
    ExMaude.Maude.execute("#{command} #{number}", pool: :shutdown_probe, timeout: 60_000)
  end)
end

wedged = fn ->
  journal
  |> File.ls!()
  |> Enum.reject(&String.ends_with?(&1, ".brood"))
  |> Enum.count(&(File.read!(Path.join(journal, &1)) =~ command))
end

Enum.find(1..500, fn _ -> wedged.() == 4 or (Process.sleep(10) && false) end)

# A brood is recorded just after its command.
if command == "brood" do
  Enum.find(1..500, fn _ ->
    Enum.count(File.ls!(journal), &String.ends_with?(&1, ".brood")) == 4 or
      (Process.sleep(10) && false)
  end)
end

report = %{
  wedged: wedged.(),
  os_pids: Enum.filter(os_pids, &is_integer/1),
  status: ExMaude.Pool.status(pool: :shutdown_probe)
}

IO.puts("PROBE " <> Base.encode64(:erlang.term_to_binary(report)))

# Only an orderly stop and a plain halt wait for the report to be written.
if exit in ["crash", "kill"], do: Process.sleep(300)

case exit do
  "stop" -> System.stop(0)
  "halt" -> System.halt(0)
  "crash" -> :erlang.halt(~c"shutdown probe crash")
  "kill" -> System.cmd("kill", ["-KILL", System.pid()])
end

Process.sleep(:infinity)
