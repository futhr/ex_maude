# ExMaude

Run [Maude](https://maude.cs.illinois.edu/) from Elixir to simplify terms,
explore state transitions and check automation rules.

[![Hex.pm](https://img.shields.io/hexpm/v/ex_maude.svg)](https://hex.pm/packages/ex_maude) [![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/ex_maude) [![CI](https://github.com/futhr/ex_maude/actions/workflows/ci.yml/badge.svg)](https://github.com/futhr/ex_maude/actions/workflows/ci.yml) [![Coverage](https://codecov.io/gh/futhr/ex_maude/branch/main/graph/badge.svg)](https://codecov.io/gh/futhr/ex_maude) [![License: MIT](https://img.shields.io/github/license/futhr/ex_maude)](https://opensource.org/licenses/MIT)

[Installation](#installation) |
[Quick Start](#quick-start) |
[Documentation](https://hexdocs.pm/ex_maude)

---

## Overview

In a Maude model, equations describe how to simplify an expression. Rewrite
rules describe how a system can change. ExMaude lets you apply those rules
one step at a time or search for a particular state. The [quick start](#quick-start)
shows how the search depth affects which states you can find.

For [IoT automation](#iot-rule-conflict-detection) and
[agent policies](#ai-rule-conflict-detection), the library ships with models
that accept Elixir maps. You can also load your own Maude files.

## Installation

### Requirements

- Elixir ~> 1.17
- Erlang/OTP 27+

Add `ex_maude` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:ex_maude, "~> 0.5.3"}
  ]
end
```

The Hex package includes the bindings and models. Install Maude separately
or configure an existing executable.

```bash
mix deps.get
mix maude.install
```

The installer verifies the SHA-256 digest published by GitHub and fails closed
when a release asset has no valid digest. Official stable installers are
available for macOS arm64/x64 and Linux x64. On Linux arm64, configure a
system-provided Maude executable instead.

Already have Maude on your system? Skip the install task and either keep it on
your `PATH` or point the library at it:

```elixir
config :ex_maude, maude_path: "/usr/local/bin/maude"
```

---

## Quick Start

In a fresh `iex -S mix` session, start a pool and try a reduction in Maude's
built-in `NAT` module.

```elixir
{:ok, supervisor} =
  Supervisor.start_link([ExMaude.Pool.child_spec(pool_size: 2)], strategy: :one_for_one)

{:ok, "6"} = ExMaude.reduce("NAT", "1 + 2 + 3")
```

Now load a model with two transitions. A single rewrite takes `start` to
`middle`. Reaching `finish` takes two steps.

```elixir
:ok = ExMaude.load_module("""
mod STAGES is
  sort Stage .
  ops start middle finish : -> Stage .
  rl start => middle .
  rl middle => finish .
endm
""")

{:ok, "middle"} = ExMaude.rewrite("STAGES", "start", max_rewrites: 1)
{:ok, []} = ExMaude.search("STAGES", "start", "finish", max_depth: 1)
{:ok, [%{state_num: 2}]} = ExMaude.search("STAGES", "start", "finish", max_depth: 2)
```

The first search returns an empty list even though `finish` is reachable.
Read an empty result in the context of the search bounds.

Keep the pool running for the examples below. Call `Supervisor.stop(supervisor)`
when you finish. ExMaude leaves supervision to the host application. Add
`ExMaude.Pool.child_spec/1` to your application's supervision tree.

## Configuration

```elixir
config :ex_maude,
  backend: :port,                      # :port | :cnode | :nif
  maude_path: nil,                     # config/env/installed binary/PATH resolution
  pool_size: 4,                        # Number of worker processes
  pool_max_overflow: 2,                # Extra workers under load
  timeout: 5_000,                      # Default command timeout (ms)
  max_response_bytes: 16_777_216,      # Per-command output ceiling (16 MiB)
  use_pty: false,                      # PTY wrapper opt-in (Port backend only)
  guard: true,                         # true | false | :required, see ExMaude.Guard
  preload_modules: [],                 # Modules loaded when workers start
  telemetry_include_commands: false   # Keep command text out of telemetry
```

### Configuration Options

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `backend` | `atom()` | `:port` | Communication backend (`:port`, `:cnode`, `:nif`) |
| `maude_path` | `String.t()` | `nil` | Path to Maude; otherwise use `MAUDE_PATH`, an installed local binary, or `PATH` |
| `pool_size` | `integer()` | `4` | Number of Maude worker processes |
| `pool_max_overflow` | `integer()` | `2` | Extra workers allowed under load |
| `timeout` | `integer()` | `5000` | Default command timeout in ms |
| `max_response_bytes` | `integer()` | `16777216` | Maximum response bytes accepted before the worker is replaced |
| `use_pty` | `boolean()` | `false` | Wrap Maude in a PTY instead of pipes with `-interactive` |
| `guard` | `true \| false \| :required` | `true` | Use `maude_guard` for Port and NIF workers. `:required` fails startup if the helper is unavailable |
| `preload_modules` | `[Path.t()]` | `[]` | Modules loaded by every worker at startup |
| `telemetry_include_commands` | `boolean()` | `false` | Include truncated Maude commands in server telemetry; opt in only when commands contain no secrets |

Pass `:name` to `ExMaude.Pool.child_spec/1` to run independent pools. Select
one with `pool: name` on a command or module load. Each pool tracks its own
runtime preloads.

### Backend Selection

The default Port backend runs `maude -interactive` over pipes. Set
`use_pty: true` to use a PTY wrapper (`script` or `unbuffer`). Check
`ExMaude.Backend.available_backends/0` before selecting another
[backend](#architecture). Restart affected pools after changing `:backend`.

## API Reference

### Term Operations

| Function | Use it to |
|----------|-----------|
| `ExMaude.parse/3` | Inspect the sort and parsed term before reduction |
| `ExMaude.reduce/3` | Compute a normal form using equations |
| `ExMaude.rewrite/3` | Follow a sequence of rewrites, optionally limited by `:max_rewrites` |
| `ExMaude.search/4` | Find states matching a pattern within `:max_depth` and `:max_solutions` |

`search/4` returns solutions without a completion status. For a record of what
the search covered, see [Search receipts](#search-receipts).

### Module Loading

```elixir
# Load or reload from a file immediately on every worker
ExMaude.load_file("/path/to/module.maude", pool: :verification_pool)

# Idempotent loading for paths reached concurrently at runtime
ExMaude.ensure_file_loaded("/path/to/module.maude", pool: :verification_pool)

# Load from string
ExMaude.load_module("""
fmod MY-NAT is
  sort MyNat .
  op zero : -> MyNat .
  op s : MyNat -> MyNat .
endfm
""", pool: :verification_pool)
```

Use `preload_modules` for files known at startup. For dynamic files,
`ensure_file_loaded/2` reads and hashes the file on each call. It skips the
broadcast only when every current worker has loaded that path and content.
Keep files available for replacement workers. `load_module/2` keeps its
temporary files until the pool exits.

### Direct Execution

```elixir
# Execute raw Maude commands
{:ok, output} = ExMaude.execute("show modules .")

# Get Maude version
{:ok, version} = ExMaude.version()
```

---

## Search receipts

`ExMaude.Verification.SearchRun.run/3` takes model bytes, a structured query
and an executable path. It runs in an isolated Port worker and retrieves the
first solution's path in that session. Inspect the receipt's termination reason
before drawing conclusions. A completed bounded search covers the requested
bound. A cutoff, timeout or parsing error leaves the question open.

- Use an absolute monotonic [deadline](docs/specs/search-run-deadline.md)
  to share a time budget across setup, search and path retrieval. Filesystem
  work and cleanup can delay the return.
- For [cancellation](docs/specs/search-run-cancellation.md), supply a single-use
  `ExMaude.Verification.Cancellation` process and await the run's receipt.
  [Preparation ownership](docs/specs/search-preparation-ownership.md) covers
  cleanup when a caller exits before the worker is ready.
- The [version label](docs/specs/search-version-identity.md) identifies the
  selected executable's reported version. The [command echo check](docs/specs/search-command-echo.md)
  permits changes in layout while preserving tokens, quoted text and the
  original query digest.
- `ExMaude.Verification.Path.decode/3` returns ordered nodes and edges from a
  [complete printed path](docs/specs/structured-search-paths.md). Its limits
  apply to decoding. It does not independently verify each transition.

## IoT Rule Conflict Detection

The bundled model compares pairs of rules for conflicting writes and possible
cascades. Its four categories draw on the
[AutoIoT paper](https://arxiv.org/abs/2411.10665). Here two rules assign
different values to the same light.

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

{:ok, [%{type: :state_conflict}]} = ExMaude.IoT.detect_conflicts(rules)

# Run an isolated check with an attributable receipt
{:ok, receipt} = ExMaude.IoT.detect_conflicts_with_receipt(rules)
receipt.semantic.digest       # same question and pinned model => same digest
receipt.execution.run_id      # unique to this execution
receipt.execution.findings    # findings from the four bundled checks
```

### Detected Conflict Types

| Type | Description |
|------|-------------|
| `:state_conflict` | Different values for the same device property or shared environment key |
| `:env_conflict` | Different values for the same environment key |
| `:state_cascade` | An action can trigger another rule |
| `:state_env_cascade` | An environment write can trigger another rule |

The categories overlap. If two devices set the same environment key to
different values, the model reports both `:state_conflict` and `:env_conflict`.
These findings describe the rules. They do not establish that both triggers
are reachable together. See `ExMaude.IoT` for the schema and filter options.

`verify_safety_with_receipt/3` records a bounded search for a reachable bad
state. `verify_liveness_with_receipt/3` records a bounded search for a terminal
state missing a goal. Both return `{:ok, receipt}` even when the run times out
or produces malformed output; inspect `receipt.execution.completion` before
using findings. `:bounded_complete` means the requested bounded command
finished, not that safety or liveness was proved. A solution witness contains
the returned state and substitution, not a transition trace.

Receipt runs start a fresh Port worker with private snapshots of the bundled
IoT model, Maude executable, and adjacent `prelude.maude`; they do not use a
shared pool or accept arbitrary model text. The API requires an executable
with that adjacent prelude. `:timeout` covers preparation and execution;
`:max_response_bytes` and `:max_witness_bytes` limit evidence size. Caller
`:assumptions` are recorded in the semantic identity as assertions, not
verified facts. The profile has no OS memory limit. The legacy APIs and their
return values are unchanged.

---

## AI Rule Conflict Detection

`ExMaude.AI` checks agent policies for conflicting tool calls, capability
grants, jurisdiction restrictions and missing approvals. In this example,
two rules control the same dosing tool.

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
  },
  %{
    id: "auto-dose",
    agent_id: {"acme", "ph-controller"},
    trigger: {:prop_lt, "ph", {:int, 5}},
    invocations: [
      {:invoke_tool, "dose", %{"ml" => 100}, "high_impact", :eu}
    ],
    priority: 1
  }
]

{:ok, conflicts} = ExMaude.AI.detect_conflicts(rules, jurisdictions: [:eu, :ch])
[:approval_gate_bypass, :tool_call_conflict] = Enum.sort(Enum.map(conflicts, & &1.type))
```

The `auto-dose` rule skips approval for a high-impact invocation. The two
rules also call the same tool with different values for `ml`.

### Detected Conflict Types

| Type | Detection | Description |
|------|-----------|-------------|
| **Tool Call Conflict** | pairwise | Same agent, same tool, conflicting required arguments |
| **Capability Shadowing** | pairwise | Two rules grant the same capability at equal priority within a tenant |
| **Pack Tool Composition Mismatch** | pairwise | Same capability name, mismatched type-shape signatures |
| **Authority Escalation** | pairwise | Rule grants a capability another rule requires at higher authority |
| **Agent Loop Cascade** | pairwise | One rule's capability grants another rule's required capability |
| **Sovereignty Violation** | single-rule | Tool invocation routes through a forbidden jurisdiction |
| **Approval Gate Bypass** | single-rule | High-impact invocation reachable without an approval gate |

### When to choose AI rules over IoT rules

Use `ExMaude.IoT` for Things, Properties, and Actions in a single deployment
(one building, one factory, one farm). Use `ExMaude.AI` for Agents with capability
ontologies, tool-invocation arguments, tenant scoping, sovereignty, authority levels,
or approval gates. Both can coexist — the templates and APIs are independent.

### Unsupported predicates

`:contains` and `:matches` are not implemented by `ai-rules.maude`. The
validator rejects them explicitly. Evaluate string or regex predicates in the
component that owns their matching semantics.

See `ExMaude.AI` for the full rule schema, predicate vocabulary, and invocation types.

---

## Telemetry

ExMaude emits telemetry events compatible with Prometheus, OpenTelemetry, and other exporters.
Durations and system timestamps use native time units. Counts and byte sizes
retain their stated units.

### Events

| Event | Description |
|-------|-------------|
| `[:ex_maude, :command, :start]` | Command execution started |
| `[:ex_maude, :command, :stop]` | Command execution completed |
| `[:ex_maude, :command, :exception]` | Command raised an exception |
| `[:ex_maude, :server, :start]` | Interpreter ready, including replacements |
| `[:ex_maude, :server, :command_start]` | Worker preparing to send a command |
| `[:ex_maude, :server, :command_complete]` | Worker completed or refused a command |
| `[:ex_maude, :server, :timeout]` | Worker retiring after a command timeout |
| `[:ex_maude, :server, :crash]` | Interpreter or bridge exited unexpectedly |
| `[:ex_maude, :server, :cleanup]` | NIF cleanup finished or remains pending |
| `[:ex_maude, :pool, :checkout, :start]` | Pool checkout started |
| `[:ex_maude, :pool, :checkout, :stop]` | Pool checkout completed |
| `[:ex_maude, :iot, :detect_conflicts, :start]` | IoT conflict detection started |
| `[:ex_maude, :iot, :detect_conflicts, :stop]` | IoT conflict detection completed |
| `[:ex_maude, :ai, :detect_conflicts, :start]` | AI conflict detection started |
| `[:ex_maude, :ai, :detect_conflicts, :stop]` | AI conflict detection completed |
| `[:ex_maude, :verification, :search_run, :stop]` | Isolated search finished or failed during setup |

### Measurements

- `duration` - Time in native units (convert with `System.convert_time_unit/3`)
- `system_time` - Wall clock time when event started
- `rule_count` - Number of rules (IoT and AI events)
- `conflict_count` - Conflicts detected (IoT and AI events)
- `command_bytes` - UTF-8 byte size of a backend command
- `queue_time` - Time before execution, including the NIF scheduler wait when applicable
- `response_size` - Response bytes when available

### Metadata

- `operation` - Command type (`:reduce`, `:rewrite`, `:search`, `:execute`, `:parse`, `:load_file`, `:ensure_file_loaded`, `:load_module`)
- `module` - Maude module name
- `result` - `:ok` or `:error`
- `guarded` - Whether the guard or bridge manages the process group
- `outcome` - Worker completion or cleanup outcome
- `template` - Conflict-detection template in use (`:iot_rules` or `:ai_rules`)

Raw command text is absent by default because Maude terms may contain
credentials or policy data. Set `telemetry_include_commands: true` only after
reviewing that risk; opted-in text is truncated to 100 characters.

### Example: Prometheus Metrics

```elixir
# In your application's telemetry module
defp metrics do
  [
    counter("ex_maude.command.stop.count", tags: [:operation, :result]),
    distribution("ex_maude.command.stop.duration",
      unit: {:native, :millisecond},
      tags: [:operation, :result]
    ),
    last_value("ex_maude.iot.detect_conflicts.stop.conflict_count")
  ]
end
```

### Example: Custom Handler

```elixir
require Logger

:telemetry.attach(
  "my-logger",
  [:ex_maude, :command, :stop],
  fn _, %{duration: d}, %{operation: op, result: r}, _ ->
    ms = System.convert_time_unit(d, :native, :millisecond)
    Logger.info("ExMaude #{op}: #{r} in #{ms}ms")
  end,
  nil
)
```

For complete event documentation, see `ExMaude.Telemetry`.

---

## Architecture

Each pool worker owns a persistent Maude session. `ExMaude.Maude` builds
commands and parses responses. `ExMaude.Server` dispatches each command to the
worker's backend. All three backends run Maude in a separate OS process.

| Backend | Transport | Notes |
|---------|-----------|-------|
| **Port** | Erlang Port over pipes | Default, no NIF required |
| **C-Node** | Erlang distribution to a C bridge | Requires `epmd` and the compiled bridge |
| **NIF** | Rustler NIF driving subprocess pipes | Shares dirty I/O schedulers with file operations. A native crash can terminate the VM |

Hex packages download a precompiled NIF for supported targets. A checkout
builds the NIF from source when `EX_MAUDE_BUILD=1` is set at compile time.
The repository's `mise.toml` sets this flag. Install Rust to build locally.

The Port worker reads one reply at a time. Send one command per call.
A line beginning with `Maude> ` ends the reply, even if a model prints
that line itself. The same text inside a result line is ordinary data.
If the read containing the prompt includes additional output, the worker
rejects the reply and closes the session. See the [framing contract](docs/specs/port-framing.md)
for split prompts, byte limits and the Maude model.

### Deadlines and shutdown

A command's `:timeout` includes time queued at a worker. To include pool
checkout, set an absolute deadline on the caller's monotonic clock.

```elixir
deadline = System.monotonic_time(:millisecond) + 2_000
ExMaude.reduce("NAT", "1 + 2", deadline_ms: deadline)
```

A timeout with `details: %{dispatched: false}` means the command never reached
Maude. Other timeouts can follow a change to the session. Avoid automatically
retrying commands with side effects.

Port and NIF workers use `maude_guard` when available. It watches a pipe from
the VM and kills Maude's process group when the pipe closes. The C-Node bridge
provides its own cleanup. To require the helper for Port and NIF workers, set
the following in `config/config.exs`.

```elixir
config :ex_maude, guard: :required
```

Without the helper, an orderly stop targets only the direct child. Descendants
can survive, and an abrupt VM exit can also leave Maude running. Check
`ExMaude.Guard.available?/0` in the deployed environment. See `ExMaude.Guard`
for platform limits.

## Development

```bash
mix setup
mix test
mix test --include integration  # Requires Maude
mix test.nif                    # Requires the Rust backend
mix test.cnode                  # Starts Erlang distribution for the C bridge
mix test.stress                 # Randomized stress runs for every built backend
mix check --no-retry            # Run the full set of project checks
mix docs
```

`maude_guard` builds automatically when a C compiler and Make are available.
The C bridge builds with it when Erlang's `erl_interface` is installed too. Set
`EX_MAUDE_BUILD_CNODE=0` to skip both or `EX_MAUDE_BUILD_CNODE=1` to require the
build. Set `CC`, `CFLAGS` and `LDFLAGS` to customize it.

## Performance

Measure with a representative model, response size and concurrency level.
Keep the local reports in `bench/output/` with the source revision and
toolchain used for each run.

| Command | What it measures |
|---------|------------------|
| `mix bench` | Parsing, Port reply framing, reductions, checkout and concurrency |
| `mix bench.backends` | Available backends after worker startup |
| `mix bench.backends.all` | The same comparison with Erlang distribution enabled |
| `mix bench.nif_contention` | Port and NIF throughput at equal worker counts, with unrelated file reads |
| `mix bench.search_run` | Isolated bounded searches with same-session path retrieval |
| `mix bench.search_cancellation` | Five startup and retirement samples |
| `mix bench.search_paths` | Thirty decodes of a path returned by Maude |
| `mix bench.search_echo` | Thirty matches against an actual Maude command echo |
| `mix bench.search_budget` | Thirty deadline calculations after a real search preflight |
| `mix bench.search_snapshot` | Five independent snapshot creation and cleanup runs |
| `mix bench.search_version` | Thirty version decodes, excluding executable startup |

## Interactive Notebooks

Open a notebook in Livebook. Start with Quick Start if you are new to Maude.

| Notebook | Description | Livebook |
|----------|-------------|----------|
| [Quick Start](notebooks/quickstart.livemd) | Reductions, parsing, modules and error handling | [![Run in Livebook](https://livebook.dev/badge/v1/pink.svg)](https://livebook.dev/run?url=https%3A%2F%2Fraw.githubusercontent.com%2Ffuthr%2Fex_maude%2Fmain%2Fnotebooks%2Fquickstart.livemd) |
| [Term Rewriting](notebooks/rewriting.livemd) | Equations, rules and bounded searches | [![Run in Livebook](https://livebook.dev/badge/v1/pink.svg)](https://livebook.dev/run?url=https%3A%2F%2Fraw.githubusercontent.com%2Ffuthr%2Fex_maude%2Fmain%2Fnotebooks%2Frewriting.livemd) |
| [Advanced Usage](notebooks/advanced.livemd) | IoT rule-conflict detection, custom modules, pooling, telemetry | [![Run in Livebook](https://livebook.dev/badge/v1/pink.svg)](https://livebook.dev/run?url=https%3A%2F%2Fraw.githubusercontent.com%2Ffuthr%2Fex_maude%2Fmain%2Fnotebooks%2Fadvanced.livemd) |
| [AI Rules](notebooks/ai-rules.livemd) | Conflict detection for AI agent policies | [![Run in Livebook](https://livebook.dev/badge/v1/pink.svg)](https://livebook.dev/run?url=https%3A%2F%2Fraw.githubusercontent.com%2Ffuthr%2Fex_maude%2Fmain%2Fnotebooks%2Fai-rules.livemd) |
| [Benchmarks](notebooks/benchmarks.livemd) | Latency, concurrency, and how verification cost scales | [![Run in Livebook](https://livebook.dev/badge/v1/pink.svg)](https://livebook.dev/run?url=https%3A%2F%2Fraw.githubusercontent.com%2Ffuthr%2Fex_maude%2Fmain%2Fnotebooks%2Fbenchmarks.livemd) |

---

## Documentation

- [GitHub](https://github.com/futhr/ex_maude) - Documentation and source code
- [Usage Rules](usage-rules.md) - Integration and operational patterns

---

## References

- [Maude System](https://maude.cs.illinois.edu/) - Official Maude website
- [Maude Manual](https://maude.lcc.uma.es/maude-manual/) - Complete documentation
- [AutoIoT Paper](https://arxiv.org/abs/2411.10665) - IoT conflict detection research
- [Haskell Maude Bindings](https://hackage.haskell.org/package/maude) - Reference implementation

---

## Contributing

Contributions are welcome! Please see [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines.

---

## License

ExMaude is released under the MIT License. See [LICENSE](LICENSE) for details.
