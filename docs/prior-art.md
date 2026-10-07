# SQLOS prior-art investigation

Researched 2026-10-07, before implementation. This is a scoped technical literature
and source survey, not proof of absence or a patent clearance search. Projects
below were inspected through papers, documentation and source; their advertised
demos were not independently reproduced.

## Finding and decision

**SQL virtual computers are established prior art. Database-oriented operating
system services are established prior art.** No inspected source demonstrated the
complete proposed combination: an SQL-executed guest CPU, with guest processes,
scheduling, syscalls, a filesystem and userspace all executing inside relational
queries, without delegating guest OS semantics to host code.

Proceed with SQLOS as an educational synthesis. The potentially distinctive work
is the integrated relational guest OS and its inspectable execution model, not
SQL's computational power, an SQL CPU, or representing OS state as tables. v0.1
alone is firmly in an existing category. Even the eventual combination should be
described as an experiment, not as the world's first implementation.

The distinction from DBOS is useful but insufficient by itself: Click-V and
ClickDOOM are much closer to the virtual-computer half of the proposal.

## Classification

| Class | Defining boundary | Examples |
| --- | --- | --- |
| OS using a DBMS | Queries implement OS services; application instructions execute elsewhere | DBOS, with important genuine SQL service implementations |
| OS exposed through SQL | SQL inspects or controls host resources | osquery, pg_os |
| SQL-backed filesystem | Database holds a file hierarchy/content; no guest CPU follows | libsqlfs |
| Emulator with SQL storage | Registers/memory in tables do not establish where the interpreter runs | Must inspect execution source, not repository language percentages |
| VM/interpreter executing in SQL | SQL implements instruction or abstract-machine transitions | Coelho's Turing machines, ELVM SQLite backend, Click-V, SQLVM; pg_6502 uses PL/pgSQL |
| Relational guest computer + OS | SQL CPU and SQL OS semantics, with programs executing on the guest CPU | SQLOS target; not yet implemented by this repository's v0.1 |

## Closest machine implementations

### Click-V: actual RISC-V in ClickHouse SQL

[Repository](https://github.com/SpencerTorres/Click-V),
[SQL CPU source](https://github.com/SpencerTorres/Click-V/blob/2443c59481d19eb2eba30fd28377f05869cfa436/sql/click-v.sql),
[ClickOS syscall implementation](https://github.com/SpencerTorres/Click-V/blob/2443c59481d19eb2eba30fd28377f05869cfa436/system/internal/clickos/syscalls.go).
Inspected revision: `2443c59481d19eb2eba30fd28377f05869cfa436`.

This is strong direct prior art: registers, memory and PC are tables; an insert
into a clock table cascades through materialized views that decode and execute
RISC-V instructions. Console output and drawing have SQL implementations.
Its optional ClickOS uses an executable UDF and a Go client/server to service
host files and sockets. Thus a SQL CPU with syscall-like interfaces already
exists. The inspected implementation does not establish an internal relational
process scheduler or guest filesystem. Its host-backed services differ from the
SQL-only OS boundary proposed here. Changing ClickHouse to PostgreSQL would not,
by itself, be a meaningful novelty claim.

### ClickDOOM: a SQL CPU running compiled C

[Repository](https://github.com/MarcusKainth/ClickDOOM),
[execution boundary](https://github.com/MarcusKainth/ClickDOOM/blob/b42e71a439556e5e0c896b8e6316f8c351843fe5/PURITY.md).
Inspected repository revision: `b42e71a439556e5e0c896b8e6316f8c351843fe5`.

Its emulation mode describes RV32IM fetch/decode/execute, registers, RAM and
memory-mapped I/O in ClickHouse SQL, using an `arrayFold` batch loop. A Rust driver
supplies timing and devices. The README explicitly describes a bare-metal DOOM
image with startup/libc shims standing in for an absent OS. This strongly
anticipates “a database contains a simulated computer running compiled programs,”
but does not demonstrate the proposed relational guest kernel. Claims of SQL
CPUs or running C on SQL must acknowledge this project.

### pg_6502: PostgreSQL CPU, procedural execution

[Repository](https://github.com/lasect/pg_6502) (redirects to `heywinit/pg_6502`),
[instruction dispatch](https://github.com/heywinit/pg_6502/blob/89f6fed53aa8e8a979a4fdd00d883dc9ff1751d0/init/05_execute.sql),
[HN discovery thread](https://news.ycombinator.com/item?id=47761723).

The inspected dispatch function reads PC and opcode, selects a decode-table row,
and calls opcode routines through procedural `CASE`/`PERFORM`; it is explicitly
`LANGUAGE plpgsql`. This is a real database-resident CPU precedent, not merely an
external emulator saving snapshots. It does not meet our stricter declarative
execution-loop preference. No integrated guest OS was demonstrated in the
inspected material. Avoid repeating its “pure SQL” tagline as though it meant a
recursive relational query.

### PostgreSQL Turing machines and cyclic tag systems

Fabien Coelho's [recursive-CTE Turing machine](https://wiki.postgresql.org/wiki/Turing_Machine_%28with_recursive%29)
represents tape cells as rows, transitions as a table, and uses a window expression
to recover the next head symbol within the recursive working relation. The
[recursive SQL-function version](https://wiki.postgresql.org/wiki/Turing_Machine_%28recursive_SQL_function%29)
updates tables and recursively invokes a `LANGUAGE SQL` function. Andrew Gierth's
[cyclic tag system](https://wiki.postgresql.org/wiki/Cyclic_Tag_System) is another
SQL recursive-computation demonstration.

These directly predate the main technique in SQLCPU. The tape-as-rows/window
pattern is especially relevant to retaining memory as a relation during
recursion. None of these snippets demonstrates a guest OS. Universal-computation
claims assume unbounded resources; a finite implementation has finite limits.

### Abstract machines, functional SQL and compiler backends

* Romain Carl, [Implementing Abstract Machines in SQL](https://db.cs.uni-tuebingen.de/theses/2023/romain-carl/romain-carl-2023.pdf),
  2023, Tübingen: SECD and Krivine implementations, including vanilla PostgreSQL
  and variants using a hash-table extension. Sections 3.1 and Appendix A show
  recursive machine-state transitions. This is direct prior art for SQL
  interpreters, including relational environment handling; the extension-based
  variants should not be conflated with vanilla SQL.
* Christian Duta, Denis Hirn and Torsten Grust,
  [Functional-Style SQL UDFs With a Capital 'F'](https://db.cs.uni-tuebingen.de/publications/2020/functional-style-sql-udfs-with-a-capital-f/),
  ACM SIGMOD 2020: compilation of recursive SQL functions to relational execution.
  [Paper, Table 2](https://15721.courses.cs.cmu.edu/spring2024/papers/11-udfs/duta-sigmod20.pdf)
  includes a simple virtual-machine workload. Recursion-to-query compilation is
  established research, not an SQLOS invention.
* [ELVM](https://github.com/shinh/elvm) supports a C compiler/toolchain and many
  unusual targets. Its [SQLite backend](https://github.com/shinh/elvm/blob/master/target/sqlite3.c)
  emits a recursive CTE with registers, PC, JSON memory, input and output; emitted
  SQL handles arithmetic, loads, stores and branches. The compiler is host C,
  but generated program execution is SQL. This anticipates much of v0.1 and the
  proposed programming environment; a C-like frontend is not novel in itself.
* [kvakil/sqlvm](https://github.com/kvakil/sqlvm): Python/Jinja compilation to a
  MySQL statement using variables, PC dispatch and a large joined relation as an
  iteration supply. This is another SQL execution precedent, although it is not
  the proposed portable/declarative execution design or an OS.
* [Lisp interpreter in SQL](https://explainextended.com/2025/12/31/happy-new-year-17/),
  Quassnoi, 2025: a recursive-CTE interpreter with explicit stack-machine
  execution. Substantial language interpretation inside SQL already exists.
* [PopovMP/BrainFuck-SQL](https://github.com/PopovMP/BrainFuck-SQL),
  [source](https://github.com/PopovMP/BrainFuck-SQL/blob/master/BrainFuck.sql):
  T-SQL variables and procedural loops. Relevant esolang precedent, but a
  different execution mechanism from declarative recursive SQL.

## Strongest OS precedent: DBOS

[2020 proposal](https://arxiv.org/abs/2007.11112),
[PVLDB paper, DOI 10.14778/3485450.3485454](https://people.eecs.berkeley.edu/~matei/papers/2022/vldb_dbos.pdf),
[CIDR 2022 progress report](https://mast.stanford.edu/pubs/a_progress_report_on_dbos_a_database_oriented_operating_system/),
[project architecture](https://dbos-project.github.io/blog/intro-blog.html),
[research repositories](https://github.com/DBOS-project).

DBOS is more than persistence for an otherwise ordinary OS. The research
implements scheduling, IPC and filesystem services using a transactional DBMS,
queries and stored procedures. Its architecture puts microkernel services below
the DBMS, and OS services and applications above it. The PVLDB scheduling
experiments explicitly distinguish scheduling overhead from executing the
synthetic tasks. These sources do not describe fetching guest CPU instructions
and interpreting them relationally.

SQLOS's difference would be executing guest programs on an SQL-defined machine
and keeping their OS semantics there too. Representing processes as rows, IPC as
messages and atomic services as transactions substantially overlaps DBOS. The
modern [DBOS workflow product](https://docs.dbos.dev/architecture) is a separate
evolution of the idea; do not use it to dismiss the earlier OS research.

[TabulaROSA](https://arxiv.org/abs/1807.05308), 2018, is an earlier mathematical
tabular/associative-array formulation of OS operations. It further weakens any
claim that relational/tabular OS abstractions are new, but does not establish the
proposed SQL guest-instruction interpreter.

## Related systems and misleading matches

* [libsqlfs](https://www.nongnu.org/libsqlfs/) (2006) and its
  [source](https://github.com/guardianproject/libsqlfs) implement a POSIX-style
  hierarchy on SQLite, with C/FUSE interfaces. This is filesystem prior art,
  not a SQL guest CPU or OS.
* [osquery](https://github.com/osquery/osquery) exposes host OS information as
  tables. [pg_os](https://github.com/seanwevans/pg_os) advertises host process,
  filesystem and scheduling interfaces. Neither README establishes a simulated
  instruction machine. The pg_os feature claims were not runtime-validated.
* [Pick/D3 documentation](https://www3.rocketsoftware.com/rocketd3/support/documentation/d3nt/102/userguide/Introduction_to_D3.htm)
  describes an integrated database/programming environment, BASIC/FlashBASIC,
  AQL and TCL; [the D3 VME](https://www3.rocketsoftware.com/rocketd3/support/documentation/d3nt/102/admin/Client_server_architecture.htm)
  preserves the classic Pick environment. Database-centric environments have
  long history, but these sources do not show SQL executing the CPU.
* [DOOMQL](https://github.com/cedardb/DOOMQL) and
  [SQLDoom](https://github.com/cedardb/sqldoom) demonstrate substantial simulation
  and rendering inside SQL. SQLDoom explicitly uses CedarScript for some
  functions and Python for devices/timing. They are application-engine examples,
  distinct from ClickDOOM's CPU emulation mode, and not guest operating systems.
* [GitLab isa65xx](https://gitlab.com/screwtapello/isa65xx) models instruction-set
  metadata in SQLite. A decode database alone is not a CPU executing instructions.
* **Name collision:** Microsoft already uses
  [SQLOS](https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-objects/sql-server-operating-system-related-dynamic-management-views-transact-sql)
  for SQL Server's internal operating-system layer. Also
  [ross-slaney/sqlos](https://github.com/ross-slaney/sqlos) is an unrelated .NET
  authentication project. Retain the requested name, but identify this project
  as the experimental PostgreSQL relational guest computer.

## Search coverage and limits

Searched general web and GitHub repository search for SQL CPUs, interpreters,
register machines, 6502/RISC-V emulators, SQL-only operating systems, SQLVM and
SQLOS; inspected close candidates' execution boundaries. Searched GitLab,
Hacker News, esolang material, arXiv, ACM and IEEE indexed material, and followed
paper references and project links. Representative queries:

```
SQL CPU emulator recursive CTE PostgreSQL virtual machine operating system
"CPU emulator" "SQL"
"SQL" "6502"
"SQL" "RISC-V" emulator
"operating system" "pure SQL"
"operating system" "SQL" "recursive CTE"
site:github.com SQL "register machine"
site:gitlab.com SQL emulator operating system
site:esolangs.org SQL interpreter
site:dl.acm.org "SQL" "virtual machine" "recursive"
site:ieeexplore.ieee.org "database" "operating system"
site:scholar.google.com "SQL" "abstract machines"
```

GitHub API searches included `"virtual machine" "SQL" in:description`,
`sql cpu emulator`, `"operating system" "sql" in:description`, and `sqlos in:name`.
Google Scholar-targeted search did not supply a usable additional result; this
was not an exhaustive authenticated Scholar or ACM/IEEE database review. The
esolangs.org SQL page was inaccessible; ELVM and Brainfuck source were inspected
instead. IEEE queries were largely unrelated systems using databases. Search
rankings, missing repositories, paywalls and unindexed older work limit negative
conclusions. HN was a discovery aid; technical classifications above rely on
primary sources. No exact-match result is **not** evidence that none exists.

## Safe project description

“SQLOS is an experimental relational guest computer in PostgreSQL. Its SQLCPU
executes instruction rows using recursive SQL. The roadmap adds an SQL-executed
kernel, processes, filesystem and shell. It builds on prior SQL machines and
database-oriented OS research.”
