# Stops a VM while every pool worker is busy with a command that never ends;
# see test/ex_maude/pool_shutdown_test.exs.
#
# Usage: pool_shutdown_probe.exs BACKEND FAKE_MAUDE
#
# The pool sits in an application's supervision tree, as it does for a user.
# Prints `PROBE <base64 term>` and then stops the VM in an orderly way. The
# test checks afterwards that no interpreter outlived it.

[backend, fake] = System.argv()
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
    use_pty: false,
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

# A busy C-Node worker does not answer; read its bridge before the commands.
os_pids =
  for {_, worker, _, _} <- GenServer.call(:shutdown_probe, :get_all_workers),
      os_pid = Map.get(:sys.get_state(worker), :os_pid),
      do: os_pid

for number <- 1..4 do
  spawn(fn ->
    ExMaude.Maude.execute("hang #{number}", pool: :shutdown_probe, timeout: 60_000)
  end)
end

wedged = fn ->
  Enum.count(File.ls!(journal), &(File.read!(Path.join(journal, &1)) =~ "hang"))
end

Enum.find(1..500, fn _ -> wedged.() == 4 or (Process.sleep(10) && false) end)

report = %{
  wedged: wedged.(),
  os_pids: os_pids,
  status: ExMaude.Pool.status(pool: :shutdown_probe)
}

IO.puts("PROBE " <> Base.encode64(:erlang.term_to_binary(report)))
System.stop(0)
Process.sleep(:infinity)
