# R.02 · Interpreter ownership when the VM goes away

**Implemented 2026-12-23** · follows [R.01](R.01-nif-lifecycle.md) · Source review, native tests, fake interpreter, Maude 3.5.1

R.01 ended with four open items. A busy interpreter survived an abrupt VM exit
on Port and NIF. The C bridge noticed a lost VM only between commands. Only the
direct child was ended, never its descendants. All of the evidence came from a
fake interpreter. This note records what was built for each and what was
observed.

## 1. Why the VM cannot do this itself

The Erlang VM does not signal the programs it starts. Closing a port closes the
VM's ends of two pipes, and the same happens to every port when the VM halts,
crashes or is killed. The
[port documentation](https://hexdocs.pm/elixir/Port.html#module-orphan-operating-system-processes)
says so and proposes a wrapper script that watches its input. A program that
reads its input sees the end of it and exits. Maude reads input between
commands. While it rewrites, sleeps on a timer, waits for a child of its own or
waits for a shell, it does not, so nothing ends it.

Three more facts shaped the design.

- **A port's pipe stays open while its queue is not empty.** A program that has
  stopped reading leaves bytes in the VM's queue for that port. `Port.close/1`
  then does not close the descriptor, and a `System.halt/1` that flushes waits.
  A first version of the guard watched the pipe without reading it. One test VM
  hung at exit for this reason.
- **A pid is not a handle.** Once a process has been reaped, its number can
  belong to another process. The VM does not reap a port's program in a way
  that Elixir code can order against a `kill`.
- **macOS has no parent-death signal and no way to adopt orphans.** Linux has
  both ([PR_SET_PDEATHSIG](https://man7.org/linux/man-pages/man2/PR_SET_PDEATHSIG.2const.html),
  `PR_SET_CHILD_SUBREAPER`).

## 2. The rule

A process is ended only by the parent that still holds it unreaped, and only
because a descriptor closed. The VM no longer signals an interpreter by pid
when a guard is in place.

Closing a descriptor is the one thing the kernel does for a VM on every way
out: stop, halt, crash, `SIGKILL`, out-of-memory kill. The parent that holds
the child as its own can signal it without a reuse window, because the pid and
the process group stay reserved until that parent reaps them.

## 3. What was built

### The guard

[maude_guard](../../c_src/maude_guard.c) is a single-threaded C program of under
300 lines, with [helpers](../../c_src/maude_child.h) it shares with the bridge.
The package's Makefile builds it. `maude_guard PROGRAM [ARG...]`:

1. closes every descriptor above 2,
2. starts the program as the leader of a new process group,
3. reads its own input and passes every byte on to the program,
4. kills the group with `SIGKILL` when its input ends or hangs up, when it
   receives `SIGTERM`, `SIGINT` or `SIGHUP`, or when the program exits,
5. reaps the program and exits with its status, or 128 plus the signal number.

Reading the input is what makes a close visible at once, for the reason given in
section 1. Input that the program has not read yet is held in memory up to
64 MiB. Past that the guard stops reading until the program catches up and only
asks, every 100 ms, whether the starter's end is still open. A VM that is gone
is still noticed then. A worker that merely stops is not, because the VM keeps
the pipe open until its own queue is written. A Port worker writes one command
at a time, so this takes a single string of more than 64 MiB that holds several
commands. The kill is immediate. An interpreter that lost its VM has no caller
left to answer.

On Linux the kernel also kills the program if the guard itself is killed, and
the guard adopts descendants that left the process group, so that it can end
them after the group.

With `--lifeline-stderr` the lifeline arrives as descriptor 2 and the program
reads the starter's input directly. The NIF uses this form, because its
interpreter's pipes are held by threads that outlive a worker.

### Per backend

| Backend | Lifeline | Who ends Maude |
|---|---|---|
| Port | The port's pipe to the guard | The guard |
| NIF | A pipe whose write end only the interpreter's resource holds | The guard |
| C-Node | The bridge's port, and the distribution socket | The bridge |

The [C bridge](../../c_src/maude_bridge.c) already was Maude's parent. Its loop
used to block in a read from Maude during a command. It now waits in one `poll`
over its port, the distribution socket and Maude's pipe, so it ends Maude in the
middle of a command and answers the node's ticks while a command runs. Before
this change a command longer than the tick time lost its connection: at
`net_ticktime 4` a nine second command failed with
`{:bridge_failure, :maude_crash}` on the old bridge and returned after 9008 ms
on the new one.

Workers stop by closing the lifeline and then waiting, with `kill -0` probes for
up to half a second, until the guard is gone. `ExMaude.Guard` documents the
configuration: `guard: true | false | :required`.

### Found on the way

- **macOS reports a stopped child to `waitid(WEXITED)`** with `WNOWAIT`. The
  guard took a stopped interpreter for an exited one. It now checks `si_code`.
- **A Port worker refused a second command with `:busy`.** `load_module/2` and
  `load_file/2` reach every worker, including one that a caller has checked out.
  A host that loaded a module per request and ran 12 requests at once got one
  failure in 24. Port workers now queue such a command, as NIF and C-Node
  workers always did through their mailbox. The queued command's deadline keeps
  running and is checked again before the command is written.
- **The bridge passed its port and its distribution sockets on to Maude.** The
  child now closes every descriptor above 2 before it runs Maude.
- **A guard binary can exist and not run**, for example after a release moves
  between images with different C libraries. `ExMaude.Guard.available?/0` runs
  the helper once, for at most two seconds, and reports that case as not
  available.

### Found by an independent review

A second reviewer read the native code without my conclusions and ran its own
experiments. Seven findings, all acted on:

| Finding | Evidence | Resolution |
|---|---|---|
| On macOS the guard did not see a hang-up once its buffer was at the limit: `poll` reports none for a descriptor it was not asked to watch for input | Reproduced: 80 MiB offered, guard and program alive 5 s after the close | The guard asks about the lifeline separately. A native check covers it and fails on the old code |
| The buffer grew to twice the limit and was never released | 135 MiB resident after one burst | Growth stops at the limit and an emptied buffer over 1 MiB is freed |
| Two overlapping releases of a NIF interpreter could signal the guard by pid | Read from source | Whether the child is a guard is fixed at spawn |
| The orphan sweep signalled pids read from `/proc` without asking the kernel whose children they are | Read from source | Each one is confirmed with `waitid` first, and only a delivered signal is waited for |
| Adopted orphans that exited stayed as zombies while the guard or bridge ran | Reproduced on Linux: 200 zombies | Both collect them, never the group leader. A native check covers it |
| A queued Port command from a caller on another node got a full budget when its turn came | Read from source | The wait is charged to its budget |
| A failed probe of the helper was remembered | Read from source | Only an answer from the file itself is kept |

One finding was documented and not changed. Without the guard, a NIF
interpreter inherits the VM's descriptors, so it also holds the pipes that a
C-Node bridge in the same VM watches. Closing them in the child needs a hook
between fork and exec, which makes the standard library fork the whole VM
instead of spawning. The guard is the fix, and `ExMaude.Guard` says so.

## 4. Guarantees

"Nothing left" means the interpreter and every process it started.

| The VM ends by | Linux, guarded | macOS, guarded | Unguarded |
|---|---|---|---|
| `System.stop/1` | Nothing left | Nothing left | Nothing left |
| `System.halt/1` | Nothing left | Nothing left | Busy interpreters stay |
| `erlang:halt/1` with a crash dump | Nothing left, after the dump | Nothing left, after the dump | Busy interpreters stay |
| `SIGKILL` | Nothing left | Nothing left | Busy interpreters stay |

Two cases differ by platform. They concern the guard and not the VM.

| Case | Linux | macOS |
|---|---|---|
| The guard itself is killed with `SIGKILL` | The program is killed with it | The program stays |
| A descendant leaves the process group (`setsid`) | Adopted and ended | Stays, unless it exits on its own |

A PTY wrapper puts Maude in a session of its own. On macOS Maude then ends
because its terminal closes when the wrapper is killed, which is the wrapper's
doing and not the guard's.

There is no guard on Windows. The NIF's count of pending cleanups stays above
zero while any descendant holds the interpreter's output pipe, which is the
truthful answer to "is it gone". On Linux, if the guard itself is killed, the
kernel ends the interpreter but not what the interpreter started.

## 5. Evidence

Kept apart by kind, as the repository's review rules ask.

**Native tests of the guard.** [maude_guard_test.c](../../c_src/maude_guard_test.c)
runs 12 checks on macOS 27.2 (arm64) and 15 on Linux (aarch64, kernel 6.12),
both as a static musl binary in Alpine 3.22 and against glibc 2.41 in Debian
trixie. The three extra checks are the two platform cases in the table above
and the collection of adopted orphans. Among the others: a tree that ignores `SIGTERM` and never reads is ended by the
hang-up, 4 MiB are accepted within a second while the program reads nothing,
1 MiB arrives complete and in order, a stopped program is kept until the
hang-up, and a hang-up is seen with more than 64 MiB held back.

**Fake interpreter, every exit.** [pool_shutdown_test.exs](../../test/ex_maude/pool_shutdown_test.exs)
starts a VM with a pool of four workers, each inside a command that never
returns and each with a child of its own, and ends the VM by stop, halt, crash
and `SIGKILL`. Port, Port behind a PTY, NIF and C-Node leave nothing in all 16
cases on macOS. The same 16 cases leave nothing in a Linux container (aarch64,
glibc 2.41) with cross-built helpers. Without the guard a `SIGKILL` leaves four
interpreters and four children on both systems, which shows that the test can
fail.

**Maude 3.5.1.** [real_maude_shutdown_test.exs](../../test/ex_maude/real_maude_shutdown_test.exs)
holds two real interpreters per pool in one of four states and then ends the VM
in each of the four ways, for each backend: 48 VM deaths. Nothing was left in
any of them on macOS arm64.

| State | Command |
|---|---|
| Rewriting | `reduce in SHUTDOWN-SPIN : spin(t) .` |
| Waiting for a timer | `erewrite in SHUTDOWN-SLEEP : sleep(600000000000) .` |
| Waiting for a second Maude | a meta-interpreter created with `newProcess` |
| Waiting for a shell | `ls /dev/null ; exec sleep 600 #` |

**Host applications.** Two applications that use ExMaude were compiled from
their sources, unchanged, against this tree. Each ran its own verification
module with real Maude, and its VM was then killed in the middle of the work.
With the guard off, 4 interpreters stayed in one and 6 in the other. With the
default settings none did. The `:busy` failure above came from one of these runs: 23 of
24 concurrent verifications succeeded before the change, 24 of 24 in three runs
after it.

**Structured inputs.** Text that would start an `ls` directive was placed in
each of the 16 string positions of an `ExMaude.AI` and an `ExMaude.IoT` rule,
in four spellings without control characters. All 64 reached Maude as string
literals and no shell ran. The same text with a newline is rejected by
validation. A term passed to `ExMaude.reduce/3` that ends its command and
continues on the next line does run the directive, which is the documented
contract for terms.

**Not observed.** No x86-64 Linux run and no real Maude on Linux: the bundled
Linux interpreter is x86-64 and the local containers are aarch64. CI runs the
integration tests on x86-64 Linux. No result from it is recorded here.

## 6. Decisions

- **A helper process, not a NIF hook.** An on-halt callback needs NIF 2.17 and
  covers neither a crash nor a kill. A process outside the VM covers all exits
  and serves Port and NIF alike.
- **On by default, with a fallback.** A package that needs a C compiler to
  install would break hosts that have none. `guard: :required` turns the
  fallback into a start failure for hosts that want the guarantee.
- **`SIGKILL` without a grace period.** The session has no state worth saving,
  and a grace period is one more wait that a stuck interpreter can use up.
- **No dependency.** `erlexec` adds a shared C++ port program and a runtime
  dependency. MuonTrap gives the child `/dev/null` as its input, which an
  interactive interpreter cannot use. Neither covers a child that the NIF
  starts.
- **The shell directive is documented, not blocked.** Maude has no flag for it,
  and filtering Maude source in Elixir would need Maude's lexer. `usage-rules.md`
  states which inputs are code.

## 7. For hosts

- Check `ExMaude.Guard.available?/0` at boot, or set `guard: :required`. Build
  stages need a C compiler and Make. Build and runtime images need the same C
  library.
- Give the VM more than the pool's 6.5 seconds between the stop signal and the
  kill: Kubernetes `terminationGracePeriodSeconds`, Fly `kill_timeout`, systemd
  `TimeoutStopSec`.
- With systemd, prefer `KillMode=mixed`. The default sends the stop signal to
  every process of the unit, so guards end their interpreters while the workers
  are still stopping in order. Nothing leaks either way.
- A crash dump delays the close of the VM's pipes until it is written.
  `ERL_CRASH_DUMP_SECONDS` bounds that.
- A command that times out still retires its worker. Size timeouts for the
  largest input you accept, or bound the input.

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
