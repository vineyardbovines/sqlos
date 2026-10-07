# Relational execution optimization

Migration `007_execution.sql` replaces `world_frames` without changing its
columns, instruction semantics, saved schema, syscall ABI, or host interface.
Registers, RAM, filesystem nodes and descriptors remain individual rows. There
is no array/JSON-packed machine state and no host-language instruction loop.

## What changed

The recursive term now contains an iteration-local `current_frame AS
MATERIALIZED` CTE. It has exactly one reference to the recursive working table;
other CTEs can read that materialized relation several times during the same
iteration. The next iteration receives the newly projected rows as usual.

The scheduler reads one control row per process, selects a PID, and fetches its
instruction. Register operands and a LOAD value are looked up in the current
frame. CPU effects are calculated once in a materialized CTE, then applied to
individual destination rows. This removes the old per-row window-function
passes used to broadcast dispatch/operand information.

TRAP produces a separate one-row input to kernel services. Only relevant calls
prepare WRITE buffers, parse paths, inspect filesystem/descriptor rows, or read
stdin. Those effects are also materialized once before being applied to the
frame. CPU instructions still carry the filesystem slots into the next frame,
but they no longer perform filesystem lookup/validation work along the way.

`run_system` retains its scheduler lock, pure recursive computation, and atomic
batch persistence. The implementation still retains complete frames for tracing
and final-state selection; reducing this storage cost is separate future work.

## Measured results

Local PostgreSQL 18.3 / PGlite 0.5.8, five repetitions after one warmup per engine,
using the same saved Snake world and the same queued `s` key each time:

| Engine | Instructions | Minimum | Median | Maximum |
| --- | --- | --- | --- | --- |
| Before (migration 006) | 164 | 1118 ms | 1128 ms | 1132 ms |
| After (migration 007) | 164 | 263 ms | 264 ms | 272 ms |

That is approximately **4.3× faster**, with unchanged guest code. The trace still
contains **106,425 rows**: 645 rows per frame × 165 frames including frame zero.
This improvement comes from doing less work per instruction, not packing memory
or skipping guest instructions.

An isolated full-game test subsequently measured ordinary/growing moves at
255–297 ms and boot/restart at 689–701 ms. An earlier background full-suite run
had substantial timing outliers, including one 265-second wall-clock interval;
its cause was not established and it did not recur in the isolated run. These
numbers describe observations, not latency guarantees.

`EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)` shows the stdin index scan executing
**1,290 times before and twice afterward**. There are two stdin READ attempts
in this turn: the delivered key and the final blocking read. The CPU-only plan
also confirms zero execution of WRITE/path-buffer preparation, path parsing,
descriptor materialization, or stdin scans; its filesystem CTE's underlying
frame scan never executes. These counters are checked by the benchmark harness.

These are local measurements, not a native PostgreSQL speedup claim. Native
PostgreSQL 14.24 is installed here, but `initdb` failed with `shmget ... Operation
not permitted`; Docker is unavailable. No native timing is claimed.

## Reproduce

```sh
npm run benchmark
# Optionally save before/after/CPU-only JSON execution plans:
npm run benchmark -- .local/execution-plans.json
```

The harness starts through migration 006, prepares the guest/input checkpoint,
measures it, installs 007, then restores the same checkpoint for each subsequent
measurement. PostgreSQL measures execution with `clock_timestamp`; restoring
checkpoints and feeding input are outside the timed interval. No timing threshold
is a test assertion. JSON plan counters establish that repeated work was removed.

For native PostgreSQL, run from the repository root in an **empty benchmark
database**:

```sh
createdb sqlos_benchmark
psql -X -v ON_ERROR_STOP=1 -d sqlos_benchmark -f benchmarks/execution.sql
```

The psql script installs the original engine, loads the same guest, measures the
same checkpointed workload, and installs/measures the optimization. It prints
PostgreSQL's version and both sets of timings. Connection/startup time is outside
the measured SQL interval. Compare both engine versions within each backend;
PostgreSQL version/build and machine configuration may also differ across hosts.
The native script has not been executed in this restricted environment.

## Correctness evidence

`npm run test:execution` captures the pre-optimization SQL functions as temporary
reference functions, then compares them against migration 007. Five scenarios
cover preemption/private memory, file operations/console/sleep/exit, arithmetic
and faults, a Snake turn with input, and an empty system.

For each scenario it compares **every field of every intermediate world-frame
row**, verifies preview purity, compares reference execution against split-budget
execution, compares complete final CPU/filesystem/descriptor/I/O/scheduler state,
and restores the checkpoint after both executions. Existing CPU, scheduler,
kernel, filesystem, terminal, migration and game suites also run with the new
engine. No host implementation of CPU semantics supplies the reference results.

Fresh Docker/PGlite installs include 007. An existing database already through
006 can apply `make upgrade-execution` without changing saved state. Migration
007 only replaces a function and is safe to reapply. The original schema
migrations still require the documented starting version.
