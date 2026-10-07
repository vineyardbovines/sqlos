# SQLOS architecture

## Boundary and current scope

SQLOS is a guest computer inside PostgreSQL. SQLCPU, private process contexts,
a SQL round-robin scheduler, syscalls, SQLFS, an assembler and terminal input
are implemented. Snake is a working guest program. Kernel services are privileged
SQL transitions; there is no guest kernel binary, init boot sequence or shell yet. Future
userspace commands must be guest programs, not host commands with SQL decoration.

```
host / PostgreSQL query executor
  → SQLCPU instruction relation + recursive state transition
  → SQLOS processes / round-robin scheduler
  → syscall transitions / logical sleep / terminal input and output
  → SQLFS / descriptors / assembled guest programs (including Snake)
  → [future] pipes / userspace shell
```

The host starts the database, submits SQL and displays results. No host-language
code fetches guest instructions or decides their effects. All installed SQLOS
functions are `LANGUAGE SQL`. No extensions, PL/pgSQL loops, dynamic SQL, custom C
functions or external interpreter are needed. PostgreSQL's own built-in query
executor and arithmetic are the substrate, as hardware is for a conventional VM.

## A relation per machine state

`program` and `instruction` hold code. The v0.1 `machine` table is a saved CPU
context: it holds PC, cycle count, status and
fault, wake deadline and exit code. `cell(machine_id, bank, address, value)` holds **one row per register or
memory word**, with `registers` and `memory` views for inspection. Register bank
`r` has R0–R7; memory bank `m` has 1–4096 words (default 256), all initially zero.
There is no JSON/array blob hiding the machine memory. In v0.2 a `process` row
owns a context (`pid = machine.id`). A context created with `boot` alone remains
a standalone CPU experiment; `spawn` creates a scheduled process. This preserves
existing programs and v0.1 data without duplicating CPU state.

`trace(id, budget)` is a read-only `WITH RECURSIVE` query. Its working relation is
an entire machine frame: one row per cell, with repeated control fields. Each
recursive iteration:

1. Joins the current PC to an instruction row.
2. Uses windowed conditional `max` to broadcast the two source register values
   across the frame. Unique cell keys make each lookup unambiguous.
3. Uses a second window lookup for indirect LOAD.
4. Computes faults, the next PC, status and destination value with `cpu_effect`,
   a pure SQL function shared with the process scheduler.
5. Projects the next frame, changing only the addressed cell.

This deliberately favors a relational working state over packing memory into a
scalar. PostgreSQL permits one recursive reference; the windows let an instruction
read arbitrary cells without multiple recursive self-joins. This follows an
established technique in Coelho's [SQL Turing machine](prior-art.md), adapted to
a register machine. Complexity is roughly proportional to cycles × allocated
cells; this is an understandable reference machine, not a performance claim.

Frame zero is the starting state. HALT and faults each consume one cycle, retain
the current PC and stop recursion. A budget counts attempted instructions,
including HALT/faults; exhausting it leaves the machine READY and resumable.
Trace output must be explicitly ordered by tick, bank and address when displayed.

## Transaction and persistence model

`boot(program_name, memory_words)` allocates a machine and its cells through a
data-modifying CTE. `run(id, budget)` first locks that machine row with `FOR
UPDATE`; its next SQL statement evaluates `trace`, selects the final frame and
updates control and cell relations together. It returns the committed candidate
machine row; an enclosing transaction can still roll it back. The recursive
term never performs side effects. Readers observe the previous committed batch
or the next one, never intermediate frames.

The lock and computation are separate statements in a VOLATILE SQL function so
READ COMMITTED takes a fresh snapshot after a waiting runner acquires the lock.
At stronger isolation levels a concurrent change can require transaction retry.
Unknown machine IDs return no rows. Invalid budgets fail domain validation;
zero is a valid no-op. Use separate top-level statements for boot, run and
inspection; do not depend on evaluation order of sibling SELECT expressions.

For scheduler-owned contexts `run(id, budget)` also returns no rows, preventing
that API from advancing a process outside the system clock. Read-only `trace`
still works for debugging an individual process. Raw table edits remain admin
operations, outside these API guarantees.

## v0.2 process scheduling

There is one virtual CPU per SQLOS schema. `scheduler` is a singleton row holding
logical time (`ticks`), executed instruction count (`instructions`), the current/last PID (`cursor`), how much
of its quantum has been consumed (`used`), and the quantum length (default 2,
configurable from 1 to 1000). `ps` joins processes, saved contexts and programs.
READY means runnable; WAITING means sleeping; BLOCKED means waiting for stdin;
EXITED, HALTED and FAULTED are terminal. There is no persisted
RUNNING state: the trace identifies who was selected at each tick, while batches
are atomic to outside readers. The [v0.3 syscall ABI](syscalls.md) defines sleep and wakeup transitions.

`world_frames(budget)` is a read-only recursive relation containing every cell
of every process, all inode/descriptor slots, per-process control fields and
repeated scheduler fields. `kernel_frames` projects CPU cells with its v0.3 shape.
The recursive term materializes its current frame, extracts one control row
per process, and orders eligible PIDs to choose the next process:

1. Continue the current process if it is READY and has quantum remaining.
2. Otherwise choose the least READY PID greater than the cursor.
3. If none exists, wrap to the least READY PID.
4. If no process is READY, jump to the earliest waiting deadline and select again.
   If no sleeper exists either, stop. Idle time consumes no instruction budget.

After selection, register and memory lookups filter the current frame by PID. `cpu_effect`
evaluates the selected instruction; TRAP delegates to the pure SQL
kernel effect functions. Only the chosen process executes an instruction; other
contexts pass through, except sleepers whose deadline is reached become READY.
HALT/fault/EXIT consumes one tick, then gives up
the CPU immediately even with quantum remaining. With one runnable process,
selection wraps to that same process. This is deterministic PID-order scheduling,
not a promise about host PostgreSQL worker ordering.

Each iteration emits one event (tick, PID, fetched PC/opcode, resulting PC/state,
per-process cycles). `system_trace` exposes these events without mutation;
`run_system` returns them while saving final frames, scheduler and console output
atomically. `kernel_trace` adds syscall results and deadlines; `system_frames`
retains the older frame shape as a projection of `kernel_frames`.
Frame zero is not an event. A missing fetched instruction has a NULL opcode and
an INVALID_PC fault. Instruction events are returned but not permanently logged (console output is
persisted); clients can
`INSERT INTO their_trace SELECT * FROM sqlos.run_system(...)` when wanted.

Partial quantum progress persists across run calls, so fixed input and quantum
give identical event streams whether the budget is split or contiguous.
`set_quantum` resets `used` to zero and keeps the cursor: the current runnable
process gets a fresh slice at the new quantum. This is an explicit configuration
change, not covered by the unchanged-configuration equivalence guarantee.

`run_system`, `spawn`, `set_quantum`, `feed_input`, checkpoint and restore
serialize on the singleton scheduler row.
Runners and spawns lock it in a separate SQL statement before computation or
creation, giving the following statement a fresh READ COMMITTED snapshot after
waiting. A spawned process enters after any running batch commits. The database
must retain the singleton and complete cell sets; direct deletion/modification
is outside the API contract. At REPEATABLE READ/SERIALIZABLE, callers must retry
serialization failures. This lock serializes the virtual CPU, not all unrelated
database work or standalone CPU contexts.

The full relation includes stopped contexts, so cost is roughly budget × all
allocated process cells, with per-iteration relational lookup and materialization overhead. Large process
populations and memory allocations are deliberately not optimized yet. The
clock advances only when a client submits a run query; no host scheduler or
background daemon is required.

Direct table writes are debugger/admin operations, outside the run API's
concurrency contract. Do not delete cells or modify machines concurrently with
run. Instruction edits are visible on the next statement snapshot; no executable
versioning is provided yet. Do not edit code between checkpoint and restore. No security boundary against a database owner is
claimed. A future untrusted guest talks only through its ISA/syscalls.

PostgreSQL documents [recursive working tables and DML CTE snapshots](https://www.postgresql.org/docs/14/queries-with.html)
and [SQL-function volatility/snapshots](https://www.postgresql.org/docs/14/xfunc-volatility.html).

## ISA v0.1

Words are signed 32-bit integers. ADD/SUB/MUL wrap modulo 2³², interpreted as
signed; calculations use bigint intermediates. DIV truncates toward zero; MOD
has the dividend's sign. `INT_MIN / -1` wraps to INT_MIN. Division or remainder
by zero faults without modifying cells. R0 is an ordinary writable register.
Memory is word-addressed, distinct from read-only instruction space. No stack,
flags, interrupts, self-modifying code or byte-addressed memory. WRITE interprets
a range of memory words as bytes for console output.

Instructions have `(program_id, address, opcode, dst, a, b, imm, target)`.
Addresses and branch targets are 0–65535. Sources/destinations are register
numbers 0–7. Exact operand shapes are enforced with CHECK constraints, including
explicit NULL handling. Branches use absolute addresses; a missing fetched
instruction becomes `INVALID_PC`, including falling off the end. Indirect memory
addresses outside the allocated memory become `MEMORY_BOUNDS`.

| Opcode | Operands | Effect |
| --- | --- | --- |
| LI | dst, imm | R[dst] = signed immediate |
| MOV | dst, a | R[dst] = R[a] |
| ADD / SUB / MUL / DIV / MOD | dst, a, b | R[dst] = R[a] op R[b] |
| LOAD | dst, a | R[dst] = memory[R[a]] |
| STORE | a, b | memory[R[a]] = R[b] |
| JMP | target | PC = target |
| JZ / JNZ | a, target | Branch if R[a] is zero / nonzero |
| JLT | a, b, target | Branch if signed R[a] < R[b] |
| NOP | none | Advance PC |
| HALT | none | Stop, PC remains at HALT |
| TRAP (v0.3) | none | Kernel call selected by R7; result in R0 |

Other successful instructions advance PC by one unless they branch. See the
[syscall ABI](syscalls.md) for TRAP semantics. The CPU-only Fibonacci demo writes
numbers to guest memory; the kernel demo emits real WRITE output.

## Extension plan and decisions still open

* **v0.2 — implemented:** Private process contexts, a deterministic SQL
  round-robin scheduler, persisted partial quanta and instruction event traces.
* **v0.3 — implemented:** TRAP with EXIT, WRITE and SLEEP, logical deadlines,
  deterministic idle jumps, binary console output and transactional kernel
  effects. See [syscalls](syscalls.md). The kernel is privileged SQL, not guest
  instructions. A future boot must create init and shell guest contexts.
* **v0.4 — implemented:** SQLFS inode/parent/name relations, byte contents,
  recursive path validation and OPEN/READ/WRITE/CLOSE/MKDIR. Inodes and descriptor
  positions evolve inside the recursive execution frame and commit with CPU
  state. Basic per-process descriptors were brought forward from v0.6.
  See [filesystem](filesystem.md) for limits; ownership, permissions, unlink,
  rename, seek, and hard links remain open work.
* **v0.5:** Guest command programs implement ps/ls/cat/echo/kill through syscalls.
  Shell parsing also belongs in SQL/guest code. First define byte strings, ABI
  errors and program-loading semantics; the v0.1 ISA is not that final ABI.
* **v0.6:** Descriptor rows reference shared open-file descriptions; pipes are
  ordered byte queues. Specify EOF, partial reads, blocked readers/writers and
  close semantics before demonstrating cat | wc. Scheduler runs both guests.
* **v0.7:** /proc resolves virtual inodes backed by views over process state;
  cat reads them through the same descriptor/syscall path as ordinary files.
* **v1.0 — partial:** A SQL assembler with labels and initial data is implemented.
  Investigate a tiny compiler next.
  ELVM is relevant prior art. If a host compiler is used for bootstrapping, state
  that explicitly; executing the resulting program must remain SQLCPU's job.

The public APIs and layout are experimental. Avoid speculative tables for
unimplemented services. The roadmap's relational kernel is a design decision,
not a claim that a working OS already exists.

## Interactive guests and explicit snapshots

The [programming interface](programming.md) defines the SQL assembler, initial
memory data, blocking READ on fd 0 and terminal byte convention. Keyboard input
is a database relation and each process records a consumption cursor. Empty
stdin blocks at TRAP; host input wakes the process under the scheduler lock.
Budget submission is host orchestration, while instruction execution, scheduling,
I/O decisions and all guest rules remain SQL.

[Snake](snake.md) is a 560-word guest with an occupancy map and body ring in RAM.
Its assembly implements every game rule and prepares its terminal frame. The
host has no game engine and renders output bytes unchanged. Local measurements
support turn-based play; logical SLEEP is not used as a wall-clock timer.

`checkpoint()` copies all saved machine state, process membership, filesystem,
descriptors, scheduler and I/O into relational snapshot tables. Restore updates
that world atomically under the scheduler lock. It does not keep a transaction
open between capture and restoration. Code and identity sequences are not
snapshotted. Taking a snapshot before input delivery means restoring it removes
the fatal byte, rather than immediately replaying the same failed action.

## Execution optimization (migration 007)

`current_frame AS MATERIALIZED` holds exactly one iteration of the recursive
working relation. The recursive name occurs once; subsequent local CTEs reuse
those rows to select a process and look up operands. A single effect row is
calculated for the selected instruction, then joined back to apply the changes.
Registers and RAM remain one row per cell. TRAP-specific buffer/path/descriptor
work is fed only by relevant syscalls, and kernel effects are materialized once.
The standalone CPU tracing implementation retains its earlier window strategy.

Every intermediate world-frame field is compared against the old SQL engine in
five differential scenarios, in addition to the existing behavioral suites.
See [performance](performance.md) for before/after timings and execution-plan
counts. Native timings remain unverified because this sandbox blocks startup.
