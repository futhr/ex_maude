# Ends a VM while every pool worker holds a real Maude in a state that the end
# of its input does not end; see test/ex_maude/real_maude_shutdown_test.exs.
#
# Usage: real_maude_probe.exs BACKEND MAUDE STATES_FILE JOURNAL STATE EXIT
#
#   MAUDE   the Maude executable
#   STATE   spin   a reduction that never ends and keeps a processor busy
#           sleep  an erewrite that waits ten minutes for a timer, idle
#           meta   an erewrite that waits for a second Maude process, which
#                  it started and which never ends
#           shell  the `ls` directive, waiting for the shell command it ran
#   EXIT    stop, halt, crash or kill, as in pool_shutdown_probe.exs
#
# Each interpreter writes Maude's own XML log into JOURNAL, named after its
# process id. Maude records a command there before it starts on it and the
# result after it, so an entry without a result is a command in progress.
# Prints `PROBE <base64 term>` and then ends the VM. The test checks
# afterwards that no process of any worker outlived it.

[backend, maude, states, journal, state, exit] = System.argv()

module =
  Map.fetch!(
    %{
      "port" => ExMaude.Backend.Port,
      "nif" => ExMaude.Backend.NIF,
      "cnode" => ExMaude.Backend.CNode
    },
    backend
  )

{command, descendants} =
  Map.fetch!(
    %{
      "spin" => {"reduce in SHUTDOWN-SPIN : spin(t) .", 0},
      "sleep" => {"erewrite in SHUTDOWN-SLEEP : sleep(600000000000) .", 0},
      "meta" => {"erewrite in SHUTDOWN-META : go('spin['t.B]) .", 1},
      # The library ends every command with a period, which the comment keeps
      # away from `sleep`.
      "shell" => {"ls /dev/null ; exec sleep 600 #", 1}
    },
    state
  )

# `exec` keeps the process id, so Maude stays the process the worker started.
launcher = Path.join(journal, "maude.sh")
File.write!(launcher, "#!/bin/sh\nexec '#{maude}' -xml-log='#{journal}'/$$.xml \"$@\"\n")
File.chmod!(launcher, 0o755)

Logger.configure(level: :emergency)
{:ok, _} = Application.ensure_all_started(:telemetry)

size = 2

{:ok, _} =
  Supervisor.start_link(
    [
      ExMaude.Pool.child_spec(
        name: :real_probe,
        worker_module: module,
        pool_size: size,
        pool_max_overflow: 0,
        maude_path: launcher,
        use_pty: false,
        guard: :required,
        preload_modules: [states]
      )
    ],
    strategy: :one_for_one
  )

# The process each worker started: a guard or a bridge. A busy worker does
# not answer, so they are read before the commands.
roots =
  for {_, worker, _, _} <- GenServer.call(:real_probe, :get_all_workers) do
    case :sys.get_state(worker) do
      %{handle: handle} -> ExMaude.Backend.NIF.Native.child_pid(handle)
      %{os_pid: os_pid} -> os_pid
    end
  end

for _ <- 1..size do
  spawn(fn -> ExMaude.Maude.execute(command, pool: :real_probe, timeout: 600_000) end)
end

children = fn os_pid ->
  case System.cmd("pgrep", ["-P", Integer.to_string(os_pid)], stderr_to_stdout: true) do
    {output, 0} -> Enum.map(String.split(output), &String.to_integer/1)
    _ -> []
  end
end

tree = fn tree, os_pid -> [os_pid | Enum.flat_map(children.(os_pid), &tree.(tree, &1))] end

# Commands Maude has started on and not finished. The `ls` directive is not
# a logged command, so there only the shell's process shows the state.
in_progress = fn ->
  journal
  |> Path.join("*.xml")
  |> Path.wildcard()
  |> Enum.count(fn log ->
    text = File.read!(log)
    started = length(Regex.scan(~r/<(reduce|rewrite|erewrite)[ >]/, text))
    started > length(Regex.scan(~r/<result[ >]/, text))
  end)
end

# A worker's processes are its root, Maude and what Maude started.
ready? = fn trees ->
  Enum.all?(trees, &(length(&1) == 2 + descendants)) and
    (state == "shell" or in_progress.() == size)
end

trees =
  Enum.reduce_while(1..500, [], fn _, _ ->
    trees = Enum.map(roots, &tree.(tree, &1))

    if ready?.(trees) do
      {:halt, trees}
    else
      Process.sleep(20)
      {:cont, trees}
    end
  end)

# Long enough that a busy interpreter has used measurable processor time.
Process.sleep(200)

report = %{
  trees: trees,
  ready: ready?.(trees),
  in_progress: in_progress.(),
  status: ExMaude.Pool.status(pool: :real_probe)
}

IO.puts("PROBE " <> Base.encode64(:erlang.term_to_binary(report)))

# Only an orderly stop and a plain halt wait for the report to be written.
if exit in ["crash", "kill"], do: Process.sleep(300)

case exit do
  "stop" -> System.stop(0)
  "halt" -> System.halt(0)
  "crash" -> :erlang.halt(~c"real maude probe crash")
  "kill" -> System.cmd("kill", ["-KILL", System.pid()])
end

Process.sleep(:infinity)
