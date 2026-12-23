# R.02 · Interpreter ownership on VM exit

Maude can keep rewriting without reading its input. Closing stdin alone
cannot stop a busy interpreter. The guard or C-Node bridge watches the VM
connection independently of Maude and kills the interpreter's process group
when the connection closes.

| Backend | Signal monitored | Cleanup process |
|---|---|---|
| Port | Port input closes | `maude_guard` |
| NIF | The native resource closes its dedicated pipe | `maude_guard --lifeline-stderr` |
| C-Node | The port or distribution connection closes | `maude_bridge` |

## Startup and shutdown

`make -C c_src` builds the guard and, when OTP's `erl_interface` is present,
the bridge. [ExMaude.Guard](../../lib/ex_maude/guard.ex) probes the helper
without arguments and expects exit status 64. An inconclusive probe can be
retried. Use `guard: :required` when an unguarded fallback is unacceptable.

The [guard](../../c_src/maude_guard.c) starts Maude in a new process group.
In Port mode it forwards input, buffering up to 64 MiB. At the limit it
continues checking for hangup every 100 ms. A worker closing a port can still
wait for queued output to flush. In NIF mode the dedicated pipe lets the guard
detect shutdown even while native threads hold the interpreter's input open.

The [bridge](../../c_src/maude_bridge.c) polls its port, distribution socket
and Maude output together. It answers ticks during long commands. With
`net_ticktime 4` a nine-second command previously lost the connection and
completed in 9,008 ms after this change.

[Pool.Owner](../../lib/ex_maude/pool/owner.ex) waits for poolboy and its worker
supervisor. If an overflow worker is still starting after 5.5 seconds, the owner
forces termination and waits for process exits. Its supervisor allows 6.5
seconds in total. After stopping NIF pools, call `ExMaude.Backend.NIF.drain/1`
to wait for native cleanup. See [R.01](R.01-nif-lifecycle.md).

## Limits

- Unguarded Port and NIF workers target only the direct child during an
  orderly stop. In a separate VM test with four workers, four child processes
  per backend survived `System.stop/1` without the guard. With the guard,
  none survived. A busy interpreter can itself survive an abrupt VM exit.
- Unguarded NIF interpreters may inherit open pipe descriptors, delaying
  detection of VM exit by other helpers.
- On Linux, [shared child management](../../c_src/maude_child.h) uses a
  parent-death signal for the direct child and adopts orphaned descendants.
  On macOS, killing the guard can leave the interpreter alive. Descendants
  that leave the process group can survive. PTY cleanup relies on terminal
  hangup in that case.
- A crash dump can delay pipe closure. Windows has no guard.

## Evidence

These observations were recorded during development on arm64. The Linux
tests used containers and cross-built helpers. Real Maude evidence below is
from macOS.

| Check | Observation |
|---|---|
| [Native guard tests](../../c_src/maude_guard_test.c) | 12 checks on macOS and 15 on Linux. Linux also covers guard death, a detached descendant and reaping adopted children. |
| [Disposable VM tests](../../test/ex_maude/pool_shutdown_test.exs) | Guarded Port, PTY, NIF and C-Node each ran four busy fake interpreters with children. No survivors after stop, halt, crash or VM `SIGKILL` on macOS and Linux. |
| [Maude 3.5.1](../../test/ex_maude/real_maude_shutdown_test.exs) | Three backends × four exit modes × four states. The tests observed process trees during rewriting and waits for a timer, a second interpreter or a shell. No survivors across 48 VM exits. |
| Two host applications | Forced VM exit left four and six interpreters respectively without the guard and zero with it. Queuing loads behind busy Port commands changed one host's concurrent result from 23/24 to 24/24 across three subsequent runs. |

The native checks include regressions for a hangup with more than 64 MiB of
backlogged input on macOS and accumulation of adopted zombies on Linux.
The process-group boundary controls lifetime only. Raw Maude source still
executes with the host's permissions. See [usage rules](../../usage-rules.md).

## Research basis

- [Port: orphan operating system processes](https://hexdocs.pm/elixir/Port.html#module-orphan-operating-system-processes)
  and the [Erlang port guide](https://www.erlang.org/doc/system/ports.html) for
  what closing a port does.
- ERTS sources for [the forked child's setup](https://github.com/erlang/otp/blob/OTP-29.0.4/erts/emulator/sys/unix/erl_child_setup.c#L347-L353)
  and [the spawn driver's flush](https://github.com/erlang/otp/blob/OTP-29.0.4/erts/emulator/sys/unix/sys_drivers.c#L1036-L1052).
- [erl_interface receive](https://github.com/erlang/otp/blob/OTP-29.0/lib/erl_interface/src/connect/eirecv.c#L85-L104)
  for tick handling in a C node.
- Maude 3.5.1 sources for [the shell directive](https://github.com/maude-lang/Maude/blob/Maude3.5.1/src/Mixfix/top.yy#L392-L401),
  [process creation](https://github.com/maude-lang/Maude/blob/Maude3.5.1/src/ObjectSystem/processStuff.cc#L27-L73)
  and [remote meta-interpreters](https://github.com/maude-lang/Maude/blob/Maude3.5.1/src/Meta/remoteInterpreter.cc#L115-L148).
- [pid_namespaces(7)](https://man7.org/linux/man-pages/man7/pid_namespaces.7.html)
  and [systemd.kill(5)](https://www.freedesktop.org/software/systemd/man/latest/systemd.kill.html)
  for what a container or unit ends on its own.
