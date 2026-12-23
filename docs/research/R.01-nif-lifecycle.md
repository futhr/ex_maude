# R.01 · NIF lifecycle and scheduler contention

Use Port by default. Each running NIF command occupies one dirty I/O scheduler
until Maude responds. Reader and writer threads handle the pipes, but the
calling NIF still waits on a scheduler shared with file operations.

## Command lifetime

A test with `+SDio 1` reproduced a command reaching Maude after its caller had
timed out. The original implementation started the timeout on native entry,
after the scheduler wait. Suspending a Port worker exposed the same problem
in the worker mailbox.

[Dispatch](../../lib/ex_maude/dispatch.ex) records expiry before submission.
The worker charges queue time to the request and checks the remaining budget
after synchronous start handlers. A remote worker queries the caller's clock
and subtracts the round trip. Rust checks expiry on native entry and before
writing. The optional `:deadline_ms` also limits pool checkout.

A command refused before dispatch leaves the session usable. After a write,
the worker retires on a transport failure, caller loss or an unconfirmed
result. A prompt alone cannot establish that the caller saw the response.
The worker checks expiry after parsing and waits for acknowledgement before
accepting another command. The caller allows an extra second for a timeout
reply. That second does not extend the command deadline.

- [Expiry tests](../../test/ex_maude/backend/dispatch_expiry_test.exs) use a
  fake interpreter's journal to observe writes under scheduler saturation.
- [Delivery tests](../../test/ex_maude/backend/dispatch_delivery_test.exs)
  hold telemetry handlers open and delay requests from another node.
- [Native cleanup](../../native/ex_maude_nif/src/process.rs) reserves a
  cleanup thread before spawning each interpreter. Worker death and resource
  destruction signal the thread. After stopping the pools, `drain/1` closes
  admission and waits for cleanup. See [R.02](R.02-interpreter-ownership.md)
  for VM termination.

## Contention measurements

Historical `mix bench.nif_contention` run on a 16-core arm64 Mac with OTP
29.0.4, Elixir 1.20.4, the repository's Maude executable and ten dirty I/O
schedulers. Each cell represents one 2.5-second run. Without Maude, file reads
took 41 µs at p50 and 97 µs at p99.

| Workload | Workers | Port cmd/s | NIF cmd/s | File read p50, Port / NIF | File read p99, Port / NIF |
| --- | ---: | ---: | ---: | ---: | ---: |
| Short | 1 | 34,382 | 20,219 | 51 / 46 µs | 83 / 119 µs |
| Short | 4 | 88,990 | 36,522 | 54 / 75 µs | 89 / 186 µs |
| Short | 6 | 110,349 | 44,817 | 55 / 87 µs | 104 / 204 µs |
| Short | 12 | 175,802 | 72,862 | 62 / 111 µs | 144 / 239 µs |
| Long | 1 | 22.8 | 22.8 | 43 / 43 µs | 113 / 146 µs |
| Long | 4 | 90.4 | 89.6 | 49 / 50 µs | 99 / 91 µs |
| Long | 6 | 133.2 | 135.2 | 52 / 53 µs | 111 / 131 µs |
| Long | 12 | 269.2 | 223.2 | 133 / 9,010 µs | 564 / 41,830 µs |

At twelve concurrent long commands the median file read rose to 9,010 µs
with NIF and 133 µs with Port. Repeat the benchmark at the intended pool
size and overflow limit before choosing a backend.

## Stress measurements

`mix test.stress` uses twelve clients, four permanent workers and two overflow
workers. Each backend runs in a separate VM. The fake interpreter journals
commands so the test can detect duplicate delivery and session reuse after a
lost reply. The second phase adds worker suspension and forced exits.

A historical six-second run per phase with one seed recorded these changes
after worker retirement and caller monitoring were added. Failure counts cover
ordinary commands affected by another caller. The latency column excludes
injected worker faults.

| Backend | Failures before | Failures after | p99 before → after | Surviving interpreters before → after |
|---|---:|---:|---:|---:|
| Port | 609 / 2,166 | 0 / 1,371 | 43 → 80 ms | 0 → 0 |
| NIF | 56 / 1,021 | 0 / 1,283 | 3,011 → 116 ms | 0 → 0 |
| C-Node | 39 / 490 | 0 / 777 | 6,001 → 186 ms | 13 → 0 |

These measurements predate the reply acknowledgement and process-group
changes. Use the stress suite to check delivery and cleanup, and a real
model to measure application latency.

## Research basis

- [Elixir Forum discussion](https://forum.elixirforum.com/t/inside-the-elixir-nif-lifecycle/77796) and Rodolfo Carvalho's [Inside the Elixir NIF lifecycle](https://www.praialabs.com/elixir-nif-lifecycle) motivate the questions about shared schedulers, resource finalization, upgrade and halt.
- The [ERTS NIF reference](https://www.erlang.org/doc/apps/erts/erl_nif.html) governs execution and resource semantics.
