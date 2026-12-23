# Contributing to ExMaude

Thank you for your interest in contributing to ExMaude!

## Getting Started

1. Fork the repository
2. Clone your fork: `git clone https://github.com/YOUR_USERNAME/ex_maude.git`
3. Install dependencies: `mix setup`
4. Create a feature branch: `git checkout -b feature/amazing-feature`

## Development

```bash
mix setup          # Install dependencies
mix test           # Run tests
mix lint           # Run linters (format, credo, dialyzer)
mix check --no-retry # Run all quality checks, including previously passing ones
mix docs           # Generate documentation
mix bench          # Run benchmarks
```

## Running Integration Tests

Integration tests require Maude to be installed:

```bash
mix maude.install                    # Install Maude
mix test --include integration       # Run all tests including integration
```

## Running Stress Tests

`mix test.stress` runs a randomized workload against every backend that is
built, each in its own VM, with a fake interpreter that records what it
receives. Callers are killed, time out and crash their interpreter while workers
are killed and suspended. The run fails if an interpreter received a command
that its caller was told had not run, if a command ran twice, if a session was
reused after an unseen result, or if a process or thread was left behind.

```bash
mix test.stress                      # Two seconds per phase
STRESS_SECONDS=10 mix test.stress    # Longer phases
mix test.stress --seed 7             # Repeat a workload
```

Run it after changing a backend, the pool or `lib/ex_maude/dispatch.ex`.

## Interpreter Ownership Tests

Three layers check that no interpreter outlives its worker or the VM. Run them
after changing `c_src`, a backend's start or stop path, or `ExMaude.Guard`.

```bash
make -C c_src test                  # The guard and the bridge's waits, in C
mix test test/ex_maude/pool_shutdown_test.exs   # A fake interpreter, every VM exit
mix test.nif && mix test.cnode      # The same for the other two backends
mix test --include integration test/ex_maude/real_maude_shutdown_test.exs
```

The first prints two notes on macOS, where a killed guard and a process that
left its group cannot be ended. Both are checked on Linux. The last command
needs Maude and holds real interpreters in four states: rewriting, waiting for a
timer, waiting for a second Maude process, and waiting for a shell command.

A test that records which processes a worker started uses
`ExMaude.OSProcess.tree/1`, because a guarded worker's own process is the guard
and Maude is its child.

## Code Quality

Before submitting a PR, ensure:

- [ ] All tests pass: `mix test`
- [ ] Code is formatted: `mix format`
- [ ] Credo passes: `mix credo --strict`
- [ ] Dialyzer passes: `mix dialyzer`
- [ ] Documentation is updated

## Commit Messages

Follow [Conventional Commits](https://www.conventionalcommits.org/):

- `feat:` new features
- `fix:` bug fixes
- `docs:` documentation changes
- `refactor:` code refactoring
- `test:` test additions or changes
- `chore:` maintenance tasks

## Pull Request Process

1. Ensure your code follows the project style
2. Update documentation as needed
3. Add tests for new functionality
4. Use a Conventional Commit message so git_ops can generate the changelog
5. Submit a PR with a clear description

## Releases

Releases are managed by maintainers using git_ops:

1. Complete changes on `main` and pass `mix check --no-retry`.
2. Run `mix release` (alias for `mix git_ops.release`) to generate the changelog
   and version updates. Answer no to the commit-and-tag prompt while validating
   the release. Do not hand-edit the generated changelog.
3. Review the generated diff, rerun the complete gate and commit the release
   updates on `main` with the generated release commit subject.
4. Push only `main` and wait for CI to pass on that exact release commit.
5. Create an annotated version tag from the generated release notes on the
   validated commit, then push only that tag. It starts the precompiled-NIF
   workflow; Hex publishing runs only after all native targets succeed and
   the exact tagged commit is verified.

The publishing runner installs the project's pinned Elixir 1.20/OTP 29 baseline
with mise for the mutation campaigns, then runs the complete gate on Elixir
1.20/OTP 29. If publishing fails before registry publication, fix the publishing
workflow on `main` and dispatch `Publish` with the successful native workflow's
`nif_run_id`. Recovery revalidates that run's repository, workflow, tag, outcome
and commit before checking out the original release source. It reruns the full
gate and retains the existing tag and native release assets.

### What the tag triggers

The `v*` tag drives a two-stage pipeline:

1. **release.yml** builds precompiled NIF binaries for every supported
   target (macOS aarch64/x86_64, Linux gnu/musl × aarch64/x86_64,
   Windows gnu/msvc) and attaches them to the GitHub release.
2. **publish.yml** runs after the NIF build succeeds. It checks the
   project out, runs the test/lint suite, then executes
   `mix rustler_precompiled.download ExMaude.Backend.NIF.Native --all --print`
   to populate `checksum-Elixir.ExMaude.Backend.NIF.Native.exs` from the
   uploaded artifacts, and only then runs `mix hex.publish`. The checksum
   file is intentionally empty in git — it must be generated against the
   release artifacts at publish time, or consumers could not verify their
   downloaded NIF binaries.

## Questions?

Open an issue for questions or discussions.

The complete `mix check --no-retry` gate includes Rust tests and RustSec advisory
checks. Without `--no-retry`, ex_check may run only the tools that failed on the
previous invocation.
The C-Node gate is selected from the source directory before compilation, so a
clean checkout still runs it after building the bridge. Every Elixir/OTP matrix
pair also runs the Port integration suite with the checked-in Maude executable.
Install the audit tool with `cargo install cargo-audit --locked --version 0.22.2`.
Release artifacts and native CI use Rust 1.91.1 with the committed Cargo lockfile.

Dependency/build and PLT caches use exact installed Elixir and OTP versions,
including every restore prefix. Regression checks change each runtime patch
independently to ensure caches cannot cross that boundary.

The publishing workflow checks for a clean source tree before generating the
NIF checksum file. After package validation it retains the built archive,
publishes to Hex, compares the registry archive byte for byte, and attests those
registry bytes. Verify package contents, all eight native asset checksums,
documentation and signed provenance before cleaning generated outputs. The
`workflow_run` publisher runs from `main`; its attestation identifies that
workflow revision, while the native-run and tag checks select the release source.
