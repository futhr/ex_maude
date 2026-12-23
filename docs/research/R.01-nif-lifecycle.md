# R.01 · NIF lifecycle, deadlines and scheduler contention

**Decision proposed 2026-12-22** · [ExMaude 0.5.2 at 09acd06](https://github.com/futhr/ex_maude/tree/09acd066d101209229ce1423b5d549b0d69e5309) · Source review

Keep Port as the default. Keep verification with evidence on its isolated Port path. First test whether queued NIF work can start after expiry and whether unrelated file I/O slows down. Fix deadline and cleanup ownership independently of any performance rewrite. Prototype asynchronous execution only if it improves a measured workload over Port while preserving the same outcomes and resource bounds.

> **Outcome, 2026-12-22.** The expiry defect in section 1 was reproduced and
> fixed, and cleanup ownership was repaired. The asynchronous design in
> section 4 was not built because Port matched or beat the NIF in every measured
> cell. See [section 6](#6-outcome). Sections 1 to 5 describe 0.5.2 as reviewed.
>
> **Second pass, 2026-12-23.** A randomized stress test found that the first
> pass had left "confirm retirement before restoring capacity" undone, and that
> busy Port and C-Node interpreters outlived an orderly shutdown. Both are fixed;
> see [the stress test](#stress-test).
>
> **Third pass, 2026-12-23.** The abrupt-halt, descendant and real-Maude items
> under [Not done](#not-done) are closed in
> [R.02](R.02-interpreter-ownership.md).

This is a research proposal. No benchmark, scheduler trace, native test or solver run was performed for this review. A source observation identifies code that exists today. Each proposed experiment below names the outcome that would confirm or disprove the concern.

## 1. Where time is spent

All three backends run Maude in a child OS process. The [C-Node bridge](../../lib/ex_maude/backend/cnode.ex) runs outside the VM. The [Port worker](../../lib/ex_maude/backend/port.ex#L246-L358) submits input with `:nosuspend`, tracks one pending request and handles output in messages. The [Rustler worker](../../lib/ex_maude/backend/nif.ex#L272-L307) calls Rust synchronously. A Maude crash and a fault in Rust have different consequences. The latter can terminate the BEAM.

| Stage | Current behavior | Implication |
| --- | --- | --- |
| [Checkout](../../lib/ex_maude/maude.ex#L294-L306) | Public commands use a separate checkout allowance of command timeout plus 1,000 ms. [Pool.transaction/2](../../lib/ex_maude/pool.ex#L124-L155) checks the worker back in from an `after` block. | A caller returning to its application is insufficient evidence of an idle native interpreter. |
| [Dispatch](../../lib/ex_maude/backend/nif.ex#L183-L216) | The call to the worker waits for the configured timeout plus 1,000 ms. On caller timeout the wrapper returns a typed error. | The worker can still be queued or executing. Distinguish this path from a timeout returned by Rust. |
| [Start and preload](../../native/ex_maude_nif/src/lib.rs#L130-L177) | Child creation and thread setup precede the first prompt wait. [Preloads](../../lib/ex_maude/backend/nif.ex#L418-L435) each get a fresh timeout. | A per-wait cap does not bound total preparation. |
| [Execute](../../native/ex_maude_nif/src/lib.rs#L287-L313) | Rust creates a deadline on entry. Queueing the write, acknowledging it and reading the response share that deadline. | Time spent waiting for the worker and dirty scheduler is outside this clock. |
| [Frame](../../native/ex_maude_nif/src/response.rs#L24-L95) | Rust scans incrementally, preserves the suffix, checks the byte limit and converts UTF-8 before returning. | Large responses also cost CPU and allocations on the dirty I/O path. |
| [Settle](../../lib/ex_maude/backend/nif.ex#L324-L348) | Native failures retire the worker. A complete response with a semantic Maude error can leave it usable. | Preserve this distinction in any replacement. |

### Why extra native threads do not release the scheduler

The [reader and writer](../../native/ex_maude_nif/src/lib.rs#L244-L285) block on OS pipes. The NIF still waits on their channels. Each executing command therefore occupies one dirty I/O scheduler until Rust returns. Maude computes in another process. Moving these waits to dirty CPU would consume a different shared resource.

[OTP defaults to ten dirty I/O schedulers](https://www.erlang.org/doc/apps/erts/erl_cmd.html) and shares them with file operations. Record the actual capacity with `:erlang.system_info(:dirty_io_schedulers)`. The [pool defaults](../../lib/ex_maude/pool.ex#L54-L88) allow four base workers and two overflow workers.

| Active NIF workload | Concurrent waits requested | At ten available slots, with no other users |
| --- | ---: | --- |
| One base pool | 4 | Up to four occupied |
| One pool with overflow | 6 | Up to six occupied |
| Two pools with overflow | 12 | At most ten executing, at least two waiting if all overlap |

These examples describe potential demand. Actual utilization requires measurement. Idle workers do not hold scheduler slots. Startup, liveness checks and explicit stop also use dirty I/O. Counting only busy commands understates demand during churn. Changing `+SDio` shifts the point of contention and cannot enforce fairness between libraries.

### The ordering to test first

1. A long command occupies the available dirty I/O capacity.
2. A second worker enters the NIF dispatch queue. Its caller times out, returning the worker to the pool.
3. Capacity becomes available. The second command can now enter Rust with a fresh relative timeout.
4. A stateful command could change the interpreter after its caller saw failure. A later borrower could inherit that state even when protocol framing is perfect.

This ordering needs a controlled reproduction. [OTP discards late call replies](https://www.erlang.org/doc/apps/stdlib/gen_server.html#call/3). That does not revoke work. Even a monitor reporting worker death does not prove a running [dirty NIF](https://www.erlang.org/doc/apps/erts/erl_nif.html) has returned. Caller death, worker death, native completion and child reaping are four separate observations.

## 2. Deadline and cancellation contract

Reuse [Budget.remaining/3](../../lib/ex_maude/verification/budget.ex), the [absolute deadline specification](../specs/search-run-deadline.md) and the [cancellation race rules](../specs/search-run-cancellation.md). [SearchRun](../../lib/ex_maude/verification/search_run.ex#L184-L217) currently selects Port explicitly. Its guarantees should remain scoped to that API until equivalent evidence exists.

- Preserve existing independent checkout and per-operation limits when no overall deadline is supplied. For a new optional absolute deadline, clamp every wait to the smaller remaining budget. If a caller has already abandoned its request, reject any future handoff even in legacy mode.
- Record an absolute command expiry before submitting the worker call. Recheck at worker admission, native entry, before committing a queued write and before accepting a result. An expired request that never reached stdin is distinguishable from a request with an uncertain write.
- Use signed BEAM monotonic milliseconds. On a scheduler thread, [enif_monotonic_time](https://www.erlang.org/doc/apps/erts/erl_nif.html#enif_monotonic_time) uses that clock. At native entry sample Rust's monotonic clock and translate the remaining duration conservatively. Never compare the absolute numeric value with a Rust `Instant` or call this ERTS clock API from a private worker thread. Use checked arithmetic and refuse expired or invalid budgets.
- Once a write might have occurred, timeout, cancellation, uncertain delivery or owner loss retires that interpreter. Do not retry stateful commands automatically. Confirm retirement before restoring capacity. Reject stale replies from prior generations.
- Keep one settlement point for completion, cancellation and timeout. Accepted cancellation before closure wins. After closure a late event cannot change the result. Preserve the existing incomplete-evidence rules. Empty solutions cannot stand in for an interrupted search.

A deadline constrains dispatch and admissible results. Reaping, parsing and scheduler delays can still extend observed return latency.

## 3. Resource ownership and shutdown

[MaudeProcess](../../native/ex_maude_nif/src/lib.rs#L43-L102) is a Rustler resource containing a child, writer, bounded reader channel, thread handles and pending bytes. [Explicit stop](../../native/ex_maude_nif/src/lib.rs#L351-L393) closes the writer, kills and polls the child, then polls the joins. The last-reference fallback requests a kill and spawns a reaper. It avoids a synchronous wait in the destructor, but the result of creating that thread is discarded.

| Source observation | Consequence to check | Proposed invariant |
| --- | --- | --- |
| The reaper is created on demand in `Drop`. | Concurrent GC could cause a burst of threads. A failed spawn loses the cleanup handoff. | Reserve a cleanup owner before admitting a child. A destructor signals that owner without waiting or spawning. Stop admission when no owner is available. |
| Polling has a 200 ms allowance per child wait and per join. Timeout returns without retaining the handle. | A bounded return does not prove a reap or join. A full output channel can leave the reader waiting on send even after child exit. | Cancel blocked sends, disconnect channels and keep ownership of unfinished cleanup. Count timeouts separately from successful cleanup. |
| Thread creation follows OS spawn and precedes construction of the resource. | A setup failure can occur before normal resource cleanup is available. | Install a child cleanup guard immediately after spawn. Use fallible thread creation and unwind partial startup in reverse order. |
| The GenServer calls native stop in `terminate/2`. Forced exit and VM halt have different paths. | A worker monitor alone cannot establish that the child and native threads have exited. | Test supervised shutdown, forced worker loss, final-reference GC and graceful VM halt independently, with an external observer. |

Rust documents that dropping a [JoinHandle](https://doc.rust-lang.org/std/thread/struct.JoinHandle.html) detaches its thread and dropping a [Child](https://doc.rust-lang.org/std/process/struct.Child.html) does not wait for it. ERTS [does not guarantee destructor timing or thread](https://www.erlang.org/doc/apps/erts/erl_nif.html#enif_release_resource). Keep explicit close idempotent and GC work bounded. Track the direct child and any wrapper descendants separately.

### Upgrades and the release ABI

The [native lock](../../native/ex_maude_nif/Cargo.lock#L95-L110) selects Rustler 0.39.0. Its [initialization macro](https://github.com/rusterlium/rustler/blob/rustler-0.39.0/rustler_codegen/src/init.rs#L88-L92) uses an [entry with no upgrade or unload callbacks](https://github.com/rusterlium/rustler/blob/rustler-0.39.0/rustler/src/sys/types.rs#L88-L115). A normal in-place NIF upgrade therefore fails. Document rolling replacement of the VM for native changes. Do not use manual purge and reload with live resources or native threads. A resource pin alone cannot account for detached work after its destructor returns.

There is a concrete compatibility decision before adding halt hooks. The [release matrix](../../.github/workflows/release.yml#L15-L55) targets NIF 2.15 across eight targets. The [OTP header](https://github.com/erlang/otp/blob/OTP-29.0.4/erts/emulator/beam/erl_nif.h) introduces `enif_set_option` in 2.17. The current [Rustler feature default](https://github.com/rusterlium/rustler/blob/rustler-0.39.0/rustler/Cargo.toml) is 2.15. An installed OTP 27+ runtime does not change how an artifact was compiled.

1. Implement explicit host drain and bounded cleanup first. Keep native loading optional for Port users.
2. Before adding an [on-halt callback](https://www.erlang.org/doc/apps/erts/erl_nif.html#enif_set_option), verify Rustler bindings and load integration, the compiled ABI, loader selection, checksums and a clean installed consumer for each claimed target. Coordinate any ABI change across the crate, loader and release pipeline.
3. On graceful halt, stop admission and wake blocked workers before joining. Only enable delay-halt once every wait is interruptible. It waits for active calls and cannot own independent Rust threads. No callback can guarantee cleanup on abrupt OS termination.

### Memory and telemetry

The reader holds up to 64 messages of 4,096 data bytes each, or 256 KiB of queued payload per interpreter. The separate default response ceiling is 16 MiB. Six concurrent responses near the ceiling represent roughly 96 MiB of payload before spare vector capacity, copies, command buffers, thread stacks or any memory in Maude. This is a sizing example, neither a peak bound nor an allocation measured in production.

Extend [existing telemetry](../../lib/ex_maude/telemetry.ex) with queue delay, native service time, response bytes, pending count, cleanup duration and outcome. Separate checkout, dispatch expiry, in-flight timeout, owner loss and late completion. Use bounded outcome labels. Keep raw commands, terms, process identifiers and request references out of metric labels. Compare BEAM allocator totals, BEAM OS RSS and each child RSS separately. A difference between RSS and BEAM totals alone cannot identify a leak.

## 4. Conditional asynchronous design

First compare the synchronous backend with Port at equal worker counts. If a target workload benefits from native transport, preserve the public API and adapt the [Port pending-request logic](../../lib/ex_maude/backend/port.ex#L246-L358) to the NIF worker.

1. Admit one command per interpreter. Monitor the caller and store its reply handle, a fresh reference, worker generation and timer. Reuse the pool for waiting callers. Reject a second direct command with a typed busy result.
2. Submit owned request data to a bounded native queue with a non-blocking send. Keep the existing per-interpreter threads where practical. Do not create a thread per command. Give cancellation its own wake-up path so it cannot queue behind a blocked write.
3. Move waiting, framing and large copies off the scheduler. A BEAM binary borrowed during a NIF call cannot be retained as a raw pointer. Bound command conversion and measure worst-case submission time before using a normal scheduler. Keep expensive conversion off normal schedulers.
4. An independent native thread delivers one tagged result to the owning GenServer using [Rustler OwnedEnv](https://docs.rs/rustler/latest/rustler/env/struct.OwnedEnv.html#method.send_and_clear). Handle a failed send as owner loss. Keep native resource and code lifetime valid until every sender exits.
5. The GenServer accepts only a matching generation and request, clears the timer and monitor, then replies once. A late message cannot complete a newer request. On uncertain outcome, retire the interpreter, reapply pool-specific preloads and admit new work only after a fresh prompt.

No new Hex dependency is proposed. If the asynchronous variant cannot beat Port on the target workload without degrading unrelated I/O or lifecycle behavior, retain Port as the recommendation and avoid expanding the native surface.

## 5. Experiments and acceptance criteria

[Existing lifecycle tests](../../test/ex_maude/backend/nif_lifecycle_test.exs) cover blocked input, timeout, EOF, invalid UTF-8, response isolation, byte ceilings, failed startup and GC reaping. [Integration tests](../../test/ex_maude/backend/nif_integration_test.exs) exercise a real interpreter. The [backend benchmark](../../bench/backends_bench.exs#L13-L89) runs one caller against warm workers. Raising Benchee parallelism against a single GenServer would mostly measure serialization. Use a pool with independent workers.

### First regression to add

Run the following scenario inside a disposable BEAM with `+SDio 1`. Observe it from a separate OS process. Extend the [fake interpreter](../../test/support/fake_maude.sh) with a per-child journal written before handling each command and an explicit ready signal. The current fake already supports a stopped child via `hang`.

1. Warm two workers A and B before blocking A. Capture their child PIDs. Have A execute `hang` with a finite timeout longer than B's timeout plus the 1,000 ms allowance. Wait for A's journal entry rather than sleeping.
2. Submit a unique state-changing marker to B with a short timeout. Record caller outcome, the worker's command-start event and any marker observed by the fake. Use a separate control run without A to show that B accepts the same marker.
3. Allow A's deadline to release the slot. Wait for a follow-up command on B or its replacement. Check the original journal after that barrier. Fail if the expired marker reached stdin, a late reply settled the follow-up, or the next session inherited the marker.
4. Repeat with Port. Separate the saturation experiment from steady-state measurements. A candidate that frees the slot may legitimately complete B before expiry. For that candidate, use a controllable admission barrier to force the expiry case independently.
5. Apply an external watchdog and clean up stopped test children. Run an unrelated file-read probe in the measured VM, recording samples in memory until the run ends so the measurement log does not require the saturated resource.

| Experiment | Workload and evidence | Acceptance |
| --- | --- | --- |
| Scheduler interference | Baseline without Maude, Port, current NIF and candidate. Sweep one worker, four, six, two pools and counts around the actual dirty I/O capacity. Mix short reductions, long searches and the file probe. | Report throughput and p50/p95/p99 for commands and unrelated I/O. Compare under equal offered load and CPU limits. Do not discard failed or timed-out calls. |
| Ownership races | Caller exit before admission, during write, after prompt and before reply. Kill a worker while native code is waiting. Deliver duplicate or stale completions. | At most one terminal result per request, zero stale replies or inherited partial state, eventual direct-child exit and recovery of pool capacity. |
| Cleanup under pressure | Saturate the reader, block stdin, fail thread creation through a test seam, release many final references, then stop the host with work pending. | Every child PID and thread has an observed terminal state or an explicitly tracked pending owner. No unowned cleanup, surviving child after drain or unbounded shutdown. |
| Memory | Small, fragmented, near-limit and oversized outputs. Repeat connect, run, cancel and drain cycles. | Correct typed errors and framing, bounded queues and no unexplained growth across equivalent drained states. |
| Distribution | Clean source build, matching precompiled consumer, Port-only installation and a fenced upgrade attempt in a disposable VM. | Correct backend detection, graceful absence of optional native support, explicit upgrade behavior and a clean restart. |

Record the commit, build profile, CPU quota, OS/libc, OTP, Elixir, Rustler, Maude identity, pool configuration, scheduler counts and raw samples. Use [scheduler samples](https://www.erlang.org/doc/apps/runtime_tools/scheduler.html) with wall-time accounting enabled throughout each interval. Inspect dirty I/O separately. Use [microstate accounting](https://www.erlang.org/doc/apps/runtime_tools/msacc.html) for diagnosis. Run instrumented and uninstrumented trials separately. Keep real Maude semantics and fake transport timing in different reports.

**Order of work.** Add deterministic expiry and retirement tests, repair ownership and deadline handling, then collect comparative measurements. Only pursue the asynchronous design if the evidence supports it. Re-run the existing `mix test.nif` suite and the Port verification campaigns after changes. Keep this note outside the published Hex contract until the behavior is implemented and verified.

## 6. Outcome

### Expiry

The regression in section 5 confirmed the concern. With `+SDio 1`, a command
whose caller had already received a timeout still reached the interpreter, and
the next command ran in the changed session. Delaying the worker process instead
of the scheduler showed the same defect in Port, where the follow-up also failed
with `:busy`. C-Node used the same relative timeout. All three backends now share
[Dispatch](../../lib/ex_maude/dispatch.ex), which records an absolute expiry
before submission. The native side checks it again on entry, before the write and
before accepting a response. The
[expiry tests](../../test/ex_maude/backend/dispatch_expiry_test.exs) observe
delivery through the fake interpreter's journal.

Two consequences are visible to callers. Time spent queued behind another caller
of the same worker now counts against `:timeout`. A worker whose caller dies
during a command is replaced.

A worker accepts a result up to half a second past the expiry, and a caller
waits a full second. The gap keeps an accepted reply from crossing the caller
giving up. A result that comes later is reported to the caller as a timeout.

### Ownership

[process.rs](../../native/ex_maude_nif/src/process.rs) reserves one cleanup
thread per interpreter before spawning its child. Stop, the destructor and the
death of the owning worker only signal that thread. A flooded reader is woken
through a cancellation channel. `ExMaude.Backend.NIF.drain/1` stops admission and
waits for all cleanup. With the only dirty I/O scheduler held by a command with a
60 second timeout, stopping the pool and draining took 6 ms.

The BEAM ignores `SIGCHLD`. A blocking wait on a child therefore returns only when
every child of the VM has exited, including its permanent port helper. The cleanup
thread polls instead, and a child is signalled only while it is still running,
because the kernel may already have released its PID.

### Measurements

`mix bench.nif_contention` on a 16-core arm64 Mac with OTP 29.0.4, Elixir 1.20.4,
Maude from the repository and ten dirty I/O schedulers. One run of 2.5 seconds per
cell on a machine in ordinary use, so treat small differences as noise.

| Workload | Workers | Port cmd/s | NIF cmd/s | File read p50, Port / NIF | File read p99, Port / NIF |
| --- | ---: | ---: | ---: | ---: | ---: |
| Short | 1 | 34,382 | 20,219 | 51 / 46 us | 83 / 119 us |
| Short | 4 | 88,990 | 36,522 | 54 / 75 us | 89 / 186 us |
| Short | 6 | 110,349 | 44,817 | 55 / 87 us | 104 / 204 us |
| Short | 12 | 175,802 | 72,862 | 62 / 111 us | 144 / 239 us |
| Long | 1 | 22.8 | 22.8 | 43 / 43 us | 113 / 146 us |
| Long | 4 | 90.4 | 89.6 | 49 / 50 us | 99 / 91 us |
| Long | 6 | 133.2 | 135.2 | 52 / 53 us | 111 / 131 us |
| Long | 12 | 269.2 | 223.2 | 133 / 9,010 us | 564 / 41,830 us |

Without Maude the file read took 41 us at p50 and 97 us at p99. Up to six workers
the NIF does not disturb unrelated I/O much. Past ten concurrent long commands,
median file reads became about 70 times slower than with Port. Module loading is
affected too: with one scheduler occupied, loading an unrelated module waited
1.3 seconds for the command to finish.

Compared with 0.5.2, the new NIF had the same single-worker throughput and about
5% less with six workers on short commands.

### Stress test

[The stress test](../../test/ex_maude/backend/stress_test.exs) runs each backend
in its own VM. Twelve clients share four workers and two overflow workers. They
mix ordinary commands with timeouts that race the response, callers killed
during a command, expired deadlines, interpreter crashes and oversized output. A
second phase also kills and suspends workers, and once leaves a command queued
on a suspended worker until its caller has given up. The fake interpreter records
every command it receives, and the run is judged against that record.

The first run, against the code of the first pass, found no command delivered
against its caller's knowledge and no leaked thread. It found three other
problems. The figures are from six seconds per phase with one seed on the machine
described above, for ordinary commands with a five second timeout.

| Before the second pass | Port | NIF | C-Node |
| --- | ---: | ---: | ---: |
| Ordinary commands that failed because of another caller | 609 of 2,166 | 56 of 1,021 | 39 of 490 |
| Latency p99 without injected worker faults | 43 ms | 3,011 ms | 6,001 ms |
| Interpreters still running after the run | 0 | 0 | 13 |

**Capacity was restored before retirement.** A worker that replied with a
failure was checked in while it was still stopping, and the pool handed it to
the next caller, who then failed with `:noproc` or the previous caller's exit
reason. A retiring worker now marks its last reply, and the caller returns only
after the worker has exited. A dead worker is not checked in. The pool also
re-pools a worker the moment its caller dies, before the worker has noticed. The
next caller's command is then never admitted, so
[Maude](../../lib/ex_maude/maude.ex) runs it on another worker. It does so only
for exits that prove non-admission, on up to five workers, and inside the wait
for a worker that a single attempt has. A killed or crashed worker proves nothing
and is not retried.

**A dead caller held its worker until the deadline.** The NIF worker sat in
the native call and the C-Node worker waited for its bridge. The native call now
watches the caller as well as the owner, and the C-Node worker monitors the
caller while it waits. Port already did.

**A killed C-Node worker left its bridge and interpreter running.** The worker
did not trap exits, so a supervisor shutdown skipped its cleanup as well. It now
traps exits, a guard signals the bridge when the worker is killed, and a worker
that is waiting for its bridge still honors a shutdown.

| After the second pass | Port | NIF | C-Node |
| --- | ---: | ---: | ---: |
| Ordinary commands that failed because of another caller | 0 of 1,371 | 0 of 1,283 | 0 of 777 |
| Latency p99 without injected worker faults | 80 ms | 116 ms | 186 ms |
| Interpreters still running after the run | 0 | 0 | 0 |

The remaining failures of ordinary commands, up to three per run, are commands
whose worker the test had killed. Port completed 1,370 ordinary commands against
1,557 before, and its median rose from 21 to 32 ms, because a failed caller now
waits for its worker to stop. The NIF completed 1,280 against 965 and C-Node 777
against 451, because a dead caller no longer holds a worker. With three attempts
instead of five, one ordinary command in about 1,300 still met three retiring
workers in a row.

**The test was itself tested.** With admission and settlement checks removed,
the Port and C-Node runs report a reused session. The NIF run stays clean, because
the native check on entry refuses the command independently. Retrying after a
killed worker is reported as a command delivered twice. Not killing the Port
interpreter is reported as surviving interpreters. The first version of the test
missed the first of these, because no stall in it outlasted a caller's patience.

### Shutdown

Poolboy signals its worker supervisor and exits without waiting. A VM that is
stopping can then halt before the workers have run their cleanup. An idle
interpreter ends when its input closes. One that is busy with a command does not
read its input. With four workers each busy with a command that never ends and
the pool in an application's supervision tree, `System.stop/1` left all four Port
interpreters and all four C-Node interpreters running in each of three runs. The
NIF left none.

[Pool.Owner](../../lib/ex_maude/pool/owner.ex) now owns the pool. On shutdown it
stops the pool and returns once the pool, its supervisor and every worker are
gone. The same probe then leaves no interpreter for any backend, and it runs as
[a test](../../test/ex_maude/pool_shutdown_test.exs).

`System.halt/1` skips all of this. All four busy Port interpreters and all four
NIF interpreters survived it. A C-Node bridge notices the lost connection only
between commands: with a three second command timeout all four interpreters were
running 1.5 seconds after the halt and none after 7 seconds.

### Not done

- **Asynchronous NIF.** The precondition in section 4 was not met.
- **On-halt callback.** It needs NIF 2.17, while the release artifacts target
  2.15. Hosts drain explicitly. An abrupt halt can leave a stopped or busy
  interpreter behind.
- **Abrupt halt on Port and C-Node.** A busy Port interpreter has no process
  that could end it once the VM is gone. The C bridge could watch its connection
  during a command instead of between commands.
- **Real Maude under stress.** The stress test drives a fake interpreter, which
  makes delivery observable. It says nothing about Maude's own behavior.
- **Descendants of a wrapper executable.** Only the direct child is killed. A
  descendant that keeps the output pipe open stays counted as pending cleanup.
- **Distribution, memory growth and Linux.** The precompiled consumer and upgrade
  experiments need release artifacts. No memory series was collected, and all
  measurements are from macOS.

## Research basis

- [Elixir Forum discussion](https://forum.elixirforum.com/t/inside-the-elixir-nif-lifecycle/77796) and Rodolfo Carvalho's [Inside the Elixir NIF lifecycle](https://www.praialabs.com/elixir-nif-lifecycle) motivate the questions about shared schedulers, resource finalization, upgrade and halt.
- The [ERTS NIF reference](https://www.erlang.org/doc/apps/erts/erl_nif.html) governs execution and resource semantics. Source links above identify the current implementation and pinned native dependency.
