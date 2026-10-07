# SQLOS

An intentionally absurd relational guest computer inside PostgreSQL.

**Working now: SQLCPU, processes, syscalls, SQLFS, and a playable Snake guest.**
Instructions, registers, memory, filesystem nodes, and descriptors are rows.
Recursive SQL queries execute instructions, schedule processes, and implement
kernel services. A SQL assembler and terminal input let you run interactive guests.

## Play SNAKE, WITH RECURSION

With Node 22+ installed, run `npm ci` once, then:

```sh
npm run snake
```

WASD/arrows move, R restarts, Q quits, and **U restores the world to before the
last delivered key**, including a fatal move. The game is turn-based: measured
a benchmarked 164-instruction move now takes about 264 ms on this environment's
PGlite PostgreSQL, down from 1128 ms. See [execution performance](docs/performance.md).
All game rules and board rendering execute as [guest assembly](programs/snake.asm).
The host only captures keys, submits budgets, renders output bytes, and operates
SQL checkpoints. See [Snake, pacing, and rollback](docs/snake.md).

This is not Microsoft SQL Server's SQLOS. SQL machines and database OS services
have substantial prior art, including Click-V, pg_6502, ELVM, SQL Turing machines
and DBOS. We make no world-first claim. See the
[prior-art investigation](docs/prior-art.md) and [architecture/ISA](docs/architecture.md).

## Boot, run and test with Docker

Requires Docker with Compose v2 and Make. No host Node or Python is needed.

```sh
make up       # starts PostgreSQL; installs SQLCPU on first volume initialization
make demo     # guest creates, writes, reopens, reads and prints a file
make test     # CPU, scheduler, kernel, filesystem and terminal SQL checks
make psql     # interactive PostgreSQL console
make down     # stops PostgreSQL; retains the named data volume
```

The filesystem demo runs a 117-instruction guest that creates `/tmp/hello`,
writes `hello from SQLCPU\n`, closes/reopens it, reads it into guest memory,
and prints the bytes. Files and descriptors participate in the recursive world
state, so changes are visible to later instructions in the same execution batch.
See the [SQLFS ABI](docs/filesystem.md).

`make demo-kernel` (or `npm run demo:kernel`) retains the two-printer demo:
82 instructions over 198 logical ticks on a fresh system, with WRITE/SLEEP/EXIT.

`make demo-processes` (or `npm run demo:processes`) runs the original Fibonacci
and counter demo: 90 + 35 = 125 instructions, with Fibonacci memory words 0–11:

```text
0 1 1 2 3 5 8 13 21 34 55 89
```

Counter's private memory word zero is `10`. Repeated demos create additional
processes and retain completed processes and console output for inspection.
If other runnable processes exist, the scheduler runs them too.

The development database listens on `127.0.0.1:55432`, database/user `sqlos`,
password `sqlos-dev`. Override the host port with `SQLOS_PORT=55433 make up`.
The Compose image is PostgreSQL `17.6-bookworm`. Initialization SQL runs only
on a new volume; `make install` is for an empty database and intentionally fails
if `sqlos` already exists. Upgrade an existing database **once**:

```sh
make upgrade       # from v0.3: applies 004 through 007
# Choose the matching starting version instead if older/newer:
make upgrade-v02   # from v0.2: applies 003 through 007
make upgrade-v01   # from v0.1: applies 002 through 007
make upgrade-v04   # SQLFS already installed: applies 005 through 007
make upgrade-execution # already through 006: apply only the execution optimization
```

Migrations preserve existing machines and scheduler progress. Schema migrations deliberately
fail if already installed; the execution-only function update is repeatable. No data volume needs to be deleted.

To use an existing PostgreSQL 14+ server, create an **empty development database**:

```sh
createdb sqlos
make install PSQL='psql -X -v ON_ERROR_STOP=1 -d sqlos'
make demo PSQL='psql -X -v ON_ERROR_STOP=1 -d sqlos'
make test PSQL='psql -X -v ON_ERROR_STOP=1 -d sqlos'
```

`PGHOST`, `PGPORT`, `PGUSER` and other standard libpq settings can select the
server. SQL tests run in transactions and roll back their fixtures; repeatable
program loaders run before those transactions. Identity sequences can advance
even when a test rolls back. No production database is needed.

For native multi-session locking tests, use `make test-concurrency` (Docker), or
`make test-concurrency PSQL='psql -X -v ON_ERROR_STOP=1 -d sqlos'` (native server).
This requires host Python 3 and CREATE DATABASE privilege. The test creates and
drops a uniquely named disposable database. It observes a second session waiting
on a held transaction lock, then checks concurrent CPU/system runners, spawn,
wakeups and console output.

## Optional Docker-free execution

[PGlite](https://pglite.dev/docs/) packages PostgreSQL as WebAssembly. With Node
22+ and npm:

```sh
npm ci
npm run demo
npm test
```

Each command creates a fresh in-memory PostgreSQL instance and submits the same
SQL files used by Docker. The small JavaScript harness only loads files and
prints query results. It contains no CPU, scheduler or instruction-loop logic.
The npm dependency is development tooling; it is unnecessary for native Postgres.

## Run guest processes

After the example programs are loaded, in `psql`:

```sql
SELECT sqlos.spawn('fibonacci', 16); -- PID and a private CPU/memory context
SELECT sqlos.spawn('counter', 1);
SELECT * FROM sqlos.set_quantum(3);
SELECT * FROM sqlos.system_trace(12) ORDER BY tick; -- read-only preview
SELECT * FROM sqlos.run_system(12) ORDER BY tick;   -- execute those instructions
SELECT * FROM sqlos.ps ORDER BY pid;
SELECT * FROM sqlos.scheduler;
SELECT count(*) FROM sqlos.run_system(1000);       -- finish runnable programs
```

The host supplies a total budget. SQL chooses each PID, executes its instruction,
and preserves unfinished quantum progress across calls.
HALTED/FAULTED/EXITED processes are skipped. BLOCKED processes wait for terminal
input. WAITING processes wake at their deadlines; if all runnable/sleeping processes
are asleep, SQL jumps to the earliest deadline. With no runnable or sleeping
processes, execution stops.
`ps` is a SQL view here, not yet a userspace shell command. `system_trace` returns
events only; `system_frames` exposes the full relational state for inspection.
`run_system` returns executed events and atomically saves the final system state.
`set_quantum` gives the current process a fresh slice at the new size.

After loading `examples/printers.sql`, try:

```sql
SELECT sqlos.spawn('printer_a', 2);
SELECT * FROM sqlos.kernel_trace(100) WHERE syscall IS NOT NULL ORDER BY tick;
SELECT count(*) FROM sqlos.run_system(100);
SELECT tick, pid, encode(data, 'escape') AS bytes FROM sqlos.console_output ORDER BY tick;
SELECT * FROM sqlos.ps ORDER BY pid;
```

TRAP selects EXIT, WRITE or SLEEP through R7, with arguments in R0–R2 and return
values in R0. See the [syscall ABI](docs/syscalls.md) for errors, byte buffers,
exact wakeup timing and transaction guarantees.

## Use SQLCPU directly

The standalone CPU interface is still available (`make demo-cpu` or
`npm run demo:cpu`). After the Fibonacci program is loaded, in `psql`:

```sql
SELECT sqlos.boot('fibonacci', 16) AS id \gset

-- Preview 5 instructions without changing the stored machine.
SELECT tick, pc, status, address AS register, value
FROM sqlos.trace(:id, 5)
WHERE bank = 'r'
ORDER BY tick, address;

-- Execute a bounded batch, save its state, then resume.
SELECT * FROM sqlos.run(:id, 17);
SELECT * FROM sqlos.run(:id, 100);
SELECT * FROM sqlos.registers WHERE machine_id = :id ORDER BY register;
SELECT * FROM sqlos.memory WHERE machine_id = :id ORDER BY address;
```

Each machine has eight signed 32-bit registers and 1–4096 word-addressed memory
cells (default 256). A call may execute 0–10,000 instructions; a budget ending
before HALT leaves a resumable READY machine. Invalid PC/memory accesses and
division by zero produce terminal FAULTED states. ADD/SUB/MUL wrap to 32 bits.
The [ISA specification](docs/architecture.md#isa-v01) defines operands and faults.

Smallest arithmetic program:

```sql
INSERT INTO sqlos.program(name) VALUES ('add') RETURNING id AS program_id \gset
INSERT INTO sqlos.instruction(program_id, address, opcode, dst, a, b, imm) VALUES
  (:program_id, 0, 'LI',   0, NULL, NULL, 10),
  (:program_id, 1, 'LI',   1, NULL, NULL, 20),
  (:program_id, 2, 'ADD',  2,    0,    1, NULL),
  (:program_id, 3, 'HALT', NULL, NULL, NULL, NULL);
SELECT sqlos.boot('add') AS id \gset
SELECT * FROM sqlos.run(:id, 10);
SELECT value FROM sqlos.registers WHERE machine_id = :id AND register = 2;
-- 30
```

Instruction rows remain a supported input format. `sqlos.assemble(name, source)`
now accepts text assembly with labels and initial data; see [programming](docs/programming.md).
Use separate statements for loading, booting, running and reading results.

## What really happens in SQL

Migrations live in `sql/001_sqlcpu.sql` through `sql/007_execution.sql`.
`trace` uses a recursive working relation with one row per CPU cell, joins PC
to code, broadcasts operands with window functions, and projects the next state.
It uses neither JSON memory nor a procedural instruction loop.

`world_frames` adds process scheduling, inode rows and descriptor rows to that
working relation. Its iteration-local CTE materializes each frame once and computes
the selected instruction or syscall once before applying the effects to rows. SQL performs path resolution, buffer validation, file reads and
writes, stdin consumption, and wakeups. `run_system` locks the scheduler and
atomically saves CPU, kernel, filesystem and console effects. An enclosing
`ROLLBACK` undoes all of them. The read-only trace APIs do not persist effects.

`checkpoint` and `restore_checkpoint` copy/restore the relational world in short
transactions. Guest code and PostgreSQL identity sequences are not rewound.
Standalone `run` remains available for CPU experiments; scheduler-owned contexts
must execute through `run_system`.

All SQLOS runtime functions are `LANGUAGE SQL`. The only PL/pgSQL is in temporary
test helpers that catch expected constraint errors. Host tools merely start
PostgreSQL, submit SQL and display rows. WRITE copies actual guest memory into
a binary console relation. The kernel consists of privileged SQL transitions,
not a compiled guest kernel binary. The full system trace carries all allocated
process cells per tick; keep batches and process populations small.

## Verification and next milestones

The SQL suite covers Fibonacci, instruction count/PC, pure tracing, pause/resume,
all opcodes, signed arithmetic and overflow, operand aliasing, taken/untaken
branches, memory access, fault atomicity, terminal states, bounded infinite loops,
transaction rollback, machine isolation, malformed instructions and runtime
function languages. It reports **57 CPU assertions**. The scheduler suite adds
**47 assertions** for exact quantum ordering, fairness, pause/resume equivalence,
private memory including interleaved LOAD, early HALT/fault, spawn after idle,
whole-system rollback, bounded infinite processes and configuration validation.

The kernel suite adds **38 assertions** for syscalls and wakeups. SQLFS adds
**41 assertions** for file round trips, descriptor modes/positions, bounds,
paths, same-batch cross-process visibility, and rollback. Terminal/assembler and
checkpoint checks add **20 assertions**: **203 SQL assertions** total.

The npm suite also checks migrations and preservation of a populated system,
compares five execution scenarios against the old engine at every intermediate
frame (including split budgets and rollback), then runs **14 actual guest-game checks** for movement, growth, food placement,
collisions/messages, input, restart, win/quit, and restoration followed by a
different surviving turn. `npm run test:snake` runs that suite with timing output.
`npm run benchmark` compares both engines on identical saved guest state and
checks execution-plan counters; native benchmark commands are in
[performance](docs/performance.md).

All suites, migration checks and demos executed on **PostgreSQL 18.3 via PGlite
0.5.8**. The interactive Snake launcher was exercised in a PTY, including arrow
input and rollback. Docker was unavailable and native PostgreSQL startup was
blocked by sandbox shared-memory permissions. Native multi-session locking tests
are provided and syntax-checked, but have not run here. CI is configured for
PostgreSQL 14, 17 and 18; those runs are not claimed as completed. PGlite has one
connection and cannot validate concurrent sessions.

Next: guest shell commands, richer file operations, pipes, /proc, and further
programming tools. The SQL assembler and basic descriptors were brought forward
to support real guest programs; a shell, pipes, user permissions and C compiler
are still unimplemented. See [architecture](docs/architecture.md).
