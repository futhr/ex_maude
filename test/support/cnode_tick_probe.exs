# Runs one command that takes longer than the node's tick time through a
# C-Node worker; see test/ex_maude/backend/cnode_integration_test.exs.
#
# Usage: cnode_tick_probe.exs FAKE_MAUDE SECONDS
#
# The VM is started with a short `net_ticktime`. A node that does not answer
# ticks for that long is disconnected, and a bridge that only looked at its
# connection between commands lost it during every command longer than that.
# Prints `PROBE <base64 term>`.

[fake, seconds] = System.argv()

Logger.configure(level: :emergency)
{:ok, _} = Application.ensure_all_started(:telemetry)

{:ok, worker} = ExMaude.Backend.CNode.start_link(maude_path: fake, preload_modules: [])
bridge = :sys.get_state(worker).cnode_name
:ok = :net_kernel.monitor_nodes(true, node_type: :hidden)

started = System.monotonic_time(:millisecond)
result = ExMaude.Backend.CNode.execute(worker, "delay #{seconds} tick", timeout: 60_000)
elapsed = System.monotonic_time(:millisecond) - started

lost =
  receive do
    {:nodedown, ^bridge, _} -> true
  after
    0 -> false
  end

# A second command shows that the session is still the same one.
again =
  if Process.alive?(worker),
    do: ExMaude.Backend.CNode.execute(worker, "after", timeout: 5_000),
    else: :worker_gone

report = %{
  result: result,
  again: again,
  elapsed: elapsed,
  lost: lost,
  ticktime: :net_kernel.get_net_ticktime()
}

IO.puts("PROBE " <> Base.encode64(:erlang.term_to_binary(report)))
System.halt(0)
