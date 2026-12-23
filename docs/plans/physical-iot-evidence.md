# IoT verification improvement plan

## Implemented

The `*_with_receipt` APIs use a fresh Port worker for each run. They snapshot
the model, executable and prelude, record semantic and execution identities,
and bound output and witness size. The original APIs keep their return types.

The [receipt tests](../../test/ex_maude/iot_receipt_test.exs) cover priority,
missing predicates, invocation, cascade versus reachability, terminal states,
concurrent workers, identity, witness omission, overflow, timeout and
telemetry privacy. The [model contract](../specs/iot-home-verification.md)
defines what these findings mean. The [receipt contract](../specs/verification-receipts.md)
distinguishes the bundled profile from requirements for future profiles.

## Open work

### Finite-state verification

The current `IOT-EXEC` model only introduces state values from a finite rule
set and initial state, so a separate finite-state completion profile may be
feasible. It would first need a reviewed closure argument, exhaustive checker
completion evidence, explicit assumptions about unmodeled device/environment
behavior, and independent witness checking. No positive safety or liveness
claim follows from the existing bounded searches.

### Shared workers and custom models

The bundled profile has no pool queue and never replaces a worker during a
run. Before supporting shared workers, test concurrent first loads, partial
pool-wide loads, changes at the same path, worker replacement and expiry
while queued. Verify that every result belongs to the intended model and
worker. A failed load must leave the worker in a known state before reuse.

Custom models would also need immutable snapshots of transitive imports.
Test native timeouts, output limits and parser failures against those
snapshots. Preserve the completion reason at the point where it is observed.
The legacy `:unverified` result alone cannot recover it.
