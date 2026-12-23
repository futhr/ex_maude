# ExMaude Usage Rules

## Start a pool

Add `ExMaude.Pool.child_spec/1` to the host application's supervision tree.
The library starts no workers automatically. To try the examples in a fresh
IEx session, start a temporary supervisor.

```elixir
{:ok, supervisor} =
  Supervisor.start_link([ExMaude.Pool.child_spec(pool_size: 2)], strategy: :one_for_one)

{:ok, "3"} = ExMaude.reduce("NAT", "1 + 2")
```

Pass `name: :verification_pool` to the child spec for a named pool. Use
`pool: :verification_pool` consistently for loads and commands targeting it.
`ExMaude.Pool.transaction/2` keeps a sequence of `ExMaude.Server` calls on
one worker and checks it back in when the callback finishes. The checkout
timeout bounds the wait for a worker. Command timeouts apply separately.

Every backend enforces the same `:max_response_bytes` ceiling (16 MiB by
default). A response that crosses it returns
`%ExMaude.Error{type: :response_too_large}` and retires the worker; retry only
after reducing the Maude command's output or deliberately raising the limit.

## Terms and search

- Use `parse/3` to inspect a term's sort and syntax. Use `reduce/3` to apply
  equations and return the normal form as a string.
- A functional module (`fmod ... endfm`) defines equations. A system module
  (`mod ... endm`) can also define rewrite rules. Use `rewrite/3` to follow
  one execution. Set `:max_rewrites` when the rules may loop.
- Use `search/4` to find matching states. It defaults to one solution and
  depth 100. Set `:timeout` in milliseconds to override the command budget.
  The default `=>*` arrow includes the initial state. Choose `=>1` for one
  step, `=>+` for one or more steps, or `=>!` for terminal states.

```elixir
{:ok, [%{substitution: %{"N:Nat" => "0"}}]} = ExMaude.search("NAT", "0", "N:Nat")
```

### Interpreting results

`search/4` lists matches without reporting completion. For a record of the
search, pass exact model bytes, a structured query and a Maude executable path
to `ExMaude.Verification.SearchRun.run/3`. It uses an isolated Port worker,
records the search output digest and retrieves the first solution's path
before closing that session. Query fields exclude command delimiters.

Check `termination`. At depth `N` the runner probes depth `N+1` to detect a
larger frontier (`:depth_truncation`). With `max_depth: :unbounded`,
`:exhausted_search_space` requires a recognized terminal marker and no
solution cutoff. The result applies to that model, query and executable.
A solution cutoff, timeout, output truncation, worker loss or parse error
leaves absence of a counterexample unresolved. There is no state-count limit.

For a typed `:cancelled` receipt, pass a host-supervised, single-use
`ExMaude.Verification.Cancellation` PID as `:cancellation`. Call
`ExMaude.Verification.Cancellation.request/1` and await the run result.
Cancellation clears findings after worker retirement. Identification and
model preparation can finish before cancellation takes effect. If the caller
dies, cleanup retires its worker but cannot deliver a receipt. See the
[cancellation contract](docs/specs/search-run-cancellation.md).

### Loading Modules

Use `preload_modules` for files known at startup. Choose `load_file/2` for
an explicit reload and `ensure_file_loaded/2` for concurrent callers sharing a
file. `load_module/2` takes source text.

```elixir
:ok = ExMaude.ensure_file_loaded(ExMaude.iot_rules_path())
:ok = ExMaude.load_module("fmod MY-MOD is sort Foo . op bar : -> Foo . endfm")
```

File loads retain their original paths so relative imports resolve correctly.
Keep these files available for replacement workers. String modules use private
cache files that are removed when the owning pool exits. Failed preloads prevent
a worker from starting; correct the file before restarting the pool.

`ensure_file_loaded/2` compares the current top-level file digest on every live
worker. Reverting a file to older contents triggers a load again. Replacement
workers replay distinct runtime sources in their latest successful load order.
Keep source files stable during loading. Changes to imports, aliases, or modules
redefined by other files/raw commands require an explicit reload. A broadcast
is not atomic: some workers may change before another worker reports an error.

## IoT Conflict Detection

ExMaude includes an equational conflict model for IoT automation rules.

Numeric ordering preserves arbitrary-size integers. Floats retain their IEEE
754 value when compared with integers or other floats. Equality of wrapped
values remains representation-sensitive: integer `1` and float `1.0` encode
differently and are distinct property values.

### Using the High-Level API

```elixir
rules = [
  %{
    id: "motion-light",
    thing_id: "light-1",
    trigger: {:prop_eq, "motion", true},
    actions: [{:set_prop, "light-1", "state", "on"}],
    priority: 1
  },
  %{
    id: "night-mode",
    thing_id: "light-1",
    trigger: {:prop_gt, "time", 2300},
    actions: [{:set_prop, "light-1", "state", "off"}],
    priority: 1
  }
]

:ok = ExMaude.IoT.validate_rules(rules)
{:ok, [%{type: :state_conflict}]} = ExMaude.IoT.detect_conflicts(rules)
```

For attributable bundled-model runs, use
`ExMaude.IoT.detect_conflicts_with_receipt/2`,
`verify_safety_with_receipt/3`, or `verify_liveness_with_receipt/3`.
They return `{:ok, %ExMaude.Verification.Receipt{}}` for completed and
incomplete runs. Read `receipt.execution.completion` and findings separately:
`:bounded_complete` only says the requested bounded command finished.
No-finding safety and deadlock searches are not positive proofs. Receipt runs
use an isolated Port worker and require an executable with an adjacent
`prelude.maude`; they reject `:pool` and unknown semantics options.

### Conflict Types

- `:state_conflict` covers conflicting assignments to one device property
  or one shared environment key.
- `:env_conflict` covers conflicting assignments to one environment key.
  The same pair also produces `:state_conflict`, even across devices.
- `:state_cascade` means an action can trigger another rule.
- `:state_env_cascade` means an environment write can trigger another rule.

`:conflict_types` selects returned findings. The pooled `detect_conflicts/2`
checks this filter after execution. The receipt API validates it before
starting the run. Neither changes the four checks in the model.

### Rule Structure

Validation checks proper lists at collection boundaries.
Batch validation retains all errors when rule IDs or diagnostic keys collide.
Safety targets accept a predicate or a proper list of predicates; an empty list
retains its meaning as an empty conjunction. Liveness requires one predicate.
Malformed targets return `:validation` errors before accessing a pool.

Use the `trigger()` and `action()` types in `ExMaude.IoT` for the supported
tuple shapes. In a bounded execution, missing properties fail comparisons,
`:invoke` has no modeled state change and priority does not resolve competing
actions. Pairwise conflict checks do not establish joint reachability.

## Structured Types

Use `ExMaude.Term` when you have a complete result line including its sort.

```elixir
{:ok, term} = ExMaude.Term.parse("result Nat: 42")
{:ok, 42} = ExMaude.Term.to_integer(term)
```

Handle `{:error, reason}` at the call site. For `%ExMaude.Error{}`,
`ExMaude.Error.recoverable?/1` classifies the error. Decide whether replaying
the command is appropriate for the current model and session.

## Configuration

```elixir
# config/config.exs
config :ex_maude,
  maude_path: "/usr/local/bin/maude",  # Path to Maude binary
  pool_size: 4,                        # Worker processes
  pool_max_overflow: 2,                # Extra workers under load
  timeout: 5_000,                      # Default command timeout (ms)
  preload_modules: [],                 # Modules to load on every pool at startup
  telemetry_include_commands: false    # Secure default: command text is omitted
```

## Backend Selection

Set `:backend` before starting the pool. Restart the affected pools to
change the backend. Check `ExMaude.Backend.available_backends/0` in the
running VM.

Backend load responses use the shared Maude diagnostic parser. Words such as
`Warning` or `Error` inside valid result values do not make a load fail. The NIF
requires UTF-8 response text and returns a structured `:nif_error` for malformed
bytes, retiring the worker rather than silently replacing those bytes.

| Backend | When to choose it |
|---|---|
| `:port` | Default. Runs the Maude executable over pipes. |
| `:cnode` | Uses a C bridge and Erlang distribution. Requires `epmd` and the compiled bridge; benchmark it against Port for the target workload. |
| `:nif` | Native code drives the Maude subprocess through pipes. A native crash can crash the VM even though Maude itself remains a subprocess. |

Command timeouts count from the call to the worker. A command that expires or
loses its caller before it reaches Maude is never sent; its timeout error has
`dispatched: false` in `details`. If the caller of a running command dies, the
worker is replaced at once, because the session may have changed. Pass
`:deadline_ms`, a `System.monotonic_time(:millisecond)` timestamp, to bound the
wait for a worker and the command together.

A call that fails with a timeout, a crash or an oversized response returns after
its worker has stopped, so the pool never hands that worker out again. A worker
can also stop before it has seen a command, for example because its previous
caller died. `ExMaude.Maude` then runs the command on another worker, inside the
same wait for a worker. It never repeats a command that may have reached Maude:
a worker that was killed or crashed returns a `:pool_error`.

A Port worker that receives a command while it runs another one queues it. This
happens when `load_file/2` or `load_module/2`, which reach every worker, meet a
command on a checked-out worker. The queued command's deadline keeps running.

### When the VM goes away

Stopping a pool waits for its workers, for up to 6.5 seconds. An orderly VM stop
therefore leaves no interpreter running, including one that is busy with a
command.

The VM never signals an operating-system process. When it halts, crashes or is
killed it only closes its pipes, and a Maude that is rewriting does not read
them. ExMaude therefore starts each interpreter behind a small helper,
`maude_guard`, that kills the interpreter's whole process group as soon as the
VM's end of the pipe closes. The C-Node bridge does the same for the Maude it
starts. See `ExMaude.Guard`.

| How the VM ends | With the guard | Without it |
|---|---|---|
| `System.stop/1`, application stop | Nothing is left | Nothing is left |
| `System.halt/1`, the end of `mix run` or `mix test` | Nothing is left | A busy interpreter keeps running |
| Crash, `SIGKILL`, out-of-memory kill | Nothing is left | A busy interpreter keeps running |

"Nothing" includes processes that Maude started: the shell of an `ls` directive
and meta-interpreters in their own process.

The guard is compiled with the package when a C compiler and Make are present.
Check it at boot, or make its absence a start failure:

```elixir
ExMaude.Guard.available?()

config :ex_maude, guard: :required   # true (default) | false | :required
```

Limits you should know:

- **macOS** has no way to end a process when its parent dies. If the guard
  itself is killed with `SIGKILL`, its interpreter stays. A process that moves
  to a session of its own, as a PTY wrapper's child does, is not in the guard's
  process group; it ends only because it loses its terminal. Linux has neither
  limit.
- **Windows** has no guard.
- **Without the guard**, a NIF interpreter also inherits the VM's open
  descriptors, including the pipes that other workers' helpers watch. A busy
  one that outlives the VM keeps a C-Node bridge of the same VM from noticing.
  A worker that runs unguarded without `guard: false` logs one warning.
- A VM that writes a crash dump closes its pipes only when the dump is
  written. Set `ERL_CRASH_DUMP_SECONDS` to bound that.
- Give the VM more than the pool's 6.5 seconds between the stop signal and the
  kill: `terminationGracePeriodSeconds`, Fly's `kill_timeout` or systemd's
  `TimeoutStopSec`. With systemd, `KillMode=mixed` signals only the VM, so
  interpreters are not ended behind the workers' backs during a stop.
- C-Node commands may now run longer than the node's tick time. The bridge
  answers ticks during a command.

### Maude code can run shell commands

Maude's `ls` and `ll` directives pass the rest of their line to a shell, with no
flag to turn that off. A file that is loaded can contain such a line, and so can
a term: `"1 .\nls ..."` passed to `ExMaude.reduce/3` ends the reduction and
starts the directive. Treat every module name, term, pattern and condition, and
every string that reaches `ExMaude.Maude.execute/2`, `load_file/2` or
`load_module/2`, as code with the VM user's rights. Build Maude source only from
values you generate or validate. Reject control characters in any text you
interpolate.

The `ExMaude.IoT` and `ExMaude.AI` functions take data and not code. They reject
control characters and write every string as an escaped Maude string literal.

Send one command per call. A worker returns at the first prompt, so the output
of a second command in the same string belongs to no caller.

### Running the NIF backend

Prefer `:port` unless a measurement of your own workload favors the NIF. Each
running NIF command occupies one dirty I/O scheduler. The VM has ten by default
(`+SDio`) and also uses them for file reads and for loading modules, so more
concurrent commands than schedulers delay both. Keep the total of
`pool_size + pool_max_overflow` over all NIF pools below that number.

- On shutdown, stop the NIF pools, then call `ExMaude.Backend.NIF.drain/1`. It
  waits until every interpreter is reaped and refuses new ones until the VM
  restarts. After an abrupt halt the guard ends the interpreters instead.
- Restart the VM to upgrade the native library. In-place upgrades are not
  supported. Do not purge the NIF modules in a running VM.

Precompiled NIF binaries are attached to GitHub releases and verified by
checksums shipped in the Hex package for macOS aarch64/x86_64, Linux gnu/musl
× aarch64/x86_64, and Windows gnu/msvc. On platforms outside that list, force
a local build with Rust 1.91 or later. Rustler is an optional dependency and is
not inherited by consumers; add it explicitly to the host project's dependencies:

```elixir
{:rustler, "~> 0.38", optional: true}
```

```bash
mix deps.get
EX_MAUDE_BUILD=1 mix deps.compile ex_maude
```

Development snapshots with an empty NIF checksum file keep the NIF unavailable
unless a source build is requested. Port and C-Node remain usable independently.

## Testing

In ExUnit, use `start_supervised!(ExMaude.Pool.child_spec())` for a test
that needs a pool. Keep tests sharing a registered name synchronous.
Use `@tag :integration` to separate tests that need a Maude executable.
To opt in explicitly, configure `ExUnit.start(exclude: [:integration])`
in the test helper and run `mix test --include integration`.

## AI Rules

`ExMaude.AI` checks agent policies against `priv/maude/ai-rules.maude`.
Use plain maps for tool arguments. Keys must remain distinct after converting
atom keys to strings.

### Supported predicate shapes

```elixir
# Property-style (carry-over from iot-rules)
{:prop_eq, "key", value}
{:prop_gt, "key", value}
{:prop_lt, "key", value}
{:prop_gte, "key", value}
{:prop_lte, "key", value}

# Capability ontology
{:capability_required, "name"}
{:capability_granted, "name"}

# Interval-valued predicate encoding (no budget conflict detector yet)
{:budget_within, "scope", {:interval, lo, hi}}

# Authority levels
{:authority_at_least, n}
{:authority_required, n}

# Sovereignty
{:jurisdiction_allowed, :eu}
{:jurisdiction_forbidden, :us}

# Latency
{:latency_at_most, ms}

# Logical operators
{:always}
{:and, p1, p2}
{:or, p1, p2}
{:not, p}
```

### Tool invocations

```elixir
# Direct tool invocation
{:invoke_tool, "tool_name", %{"arg" => value}, "capability_required", :eu}

# Approval gate — must precede high_impact invocations
{:require_approval, "approval_class"}
```

### Conflict types detected

| Type | Detection |
|------|-----------|
| `:tool_call_conflict` | equational, pairwise |
| `:capability_shadowing` | equational, pairwise |
| `:pack_tool_composition_mismatch` | equational, pairwise |
| `:sovereignty_violation` | equational, single-rule |
| `:approval_gate_bypass` | equational, single-rule |
| `:authority_escalation` | equational, pairwise |
| `:agent_loop_cascade` | equational, pairwise |

### Example

```elixir
rules = [
  %{
    id: "approve-then-dose",
    agent_id: {"acme", "ph-controller"},
    trigger: {:prop_lt, "ph", {:int, 6}},
    invocations: [
      {:require_approval, "dosing_high_delta"},
      {:invoke_tool, "dose", %{"ml" => 50}, "high_impact", :eu}
    ],
    capability_grants: [{:cap, "ph_dosing", "v1"}],
    authority_required: 2,
    priority: 1
  }
]

{:ok, []} = ExMaude.AI.detect_conflicts(rules, jurisdictions: [:eu, :ch])
```

The model does not implement `:contains` or `:matches`. The validator
rejects them. Evaluate these predicates where the matching semantics are
defined.

Stop the temporary supervisor with `Supervisor.stop(supervisor)` when you
finish the IEx session.

## Links

- [ExMaude HexDocs](https://hexdocs.pm/ex_maude)
- [Maude System](https://maude.cs.illinois.edu/)
- [Maude Manual](https://maude.lcc.uma.es/maude-manual/)
- [AutoIoT Paper](https://arxiv.org/abs/2411.10665) - IoT conflict detection research
