# Core kernel ABI (introduced in v0.3)

`TRAP` has no instruction-row operands. It invokes a privileged **SQL state
transition** selected by R7. This is a small SQL kernel, not a kernel binary
compiled into SQLCPU instructions. Guest programs execute their own setup,
branches, loops and memory operations on SQLCPU before entering the kernel.
All runtime functions are `LANGUAGE SQL`; `kernel_frames` supplies the recursive
execution mechanism. No wall-clock timer or host instruction loop participates.

SQLFS extends this ABI with file operations and descriptors; see
[filesystem](filesystem.md). [Terminal input](programming.md) adds READ on fd 0
and BLOCKED state. The descriptions below retain the original core calls.

## Registers and results

| R7 | Call | Arguments | Result in R0 |
| --- | --- | --- | --- |
| 0 | EXIT | R0 = signed exit code | Code retained; process becomes EXITED |
| 1 | WRITE | R0 = fd; R1 = guest address; R2 = byte count | Bytes written, or negative errno |
| 2 | SLEEP | R0 = nonnegative logical ticks | 0, or -22 for a negative duration |

Every TRAP consumes one instruction and advances PC by one, including errors
and EXIT. R1–R7 and memory are preserved. Unknown syscall numbers return -38
(ENOSYS). Errors leave the process READY. HALT remains a distinct CPU stop with
no exit code and no PC advance. A TRAP executed through the standalone `boot` /
`run` API faults with `NO_KERNEL`; use `spawn` / `run_system` for syscalls.

## WRITE and the console

The machine still has 32-bit **word-addressed** memory. WRITE treats each word in
`[R1, R1 + R2)` as one byte; every selected word must be between 0 and 255.
SQL validates and aggregates the buffer in ascending address order. It copies
bytes into `console_output(tick, pid, data bytea)` at the instruction's completion
time. Subsequent guest memory writes cannot change already emitted output.

Validation precedence is fd, length, range, then byte values:

| Error | Meaning |
| --- | --- |
| -9 EBADF | Invalid fd (regular-file descriptors use the SQLFS validation path) |
| -22 EINVAL | Negative length, or a selected word outside 0–255 |
| -14 EFAULT | Negative pointer or buffer extending beyond allocated memory |

Range arithmetic uses bigint, so large 32-bit arguments cannot overflow into a
valid buffer. A zero-length write accepts addresses from zero through the
one-past-end address, returns zero and creates no output row. Invalid buffers
produce no partial output. Binary data, including NUL and non-UTF-8 bytes, is
preserved; display it with `encode(data,'escape')` or `encode(data,'hex')`.

The console is an ordered output relation, with one row per successful nonempty
WRITE. fd 1 is a fixed console endpoint. Regular-file descriptors and stdin are now
implemented; partial writes, pipes and output backpressure remain future work. There is no
implicit newline, text encoding conversion or host filesystem access.

## Time, sleep and scheduling

`scheduler.ticks` is logical time; `scheduler.instructions` counts instructions
actually attempted. They start equal but diverge when the entire system sleeps.
Neither is host elapsed time. Each executed instruction advances both by one;
process `cycles` counts only that process's attempted instructions.

If SLEEP(d) finishes at tick T, then for d > 0 its process becomes WAITING with
`wake_at = T + d`. It becomes eligible at that deadline. Its first subsequent
instruction can complete at T + d + 1. A deadline reached while another process
executes makes the sleeper READY in that resulting frame, without preempting
the other process's remaining slice.

Successful SLEEP always gives up the current quantum. SLEEP(0) stays READY and
yields immediately; a negative duration returns an error and keeps its slice.
A waking process receives a fresh slice when selected. Among eligible processes,
selection follows the existing PID round-robin order, including deadline ties.

When no process is READY, SQL finds the minimum waiting deadline, jumps logical
time to it, and dispatches an eligible process. The idle jump consumes no
instruction budget and produces no instruction event. With no READY or WAITING
processes, execution ends. A zero budget neither runs nor advances logical time.
Thus a single `run_system(2)` can execute a sleep of a million ticks and then
HALT, without a million recursive frames. Split budgets preserve the same
schedule, output bytes and deadlines as one uninterrupted budget.

## Inspection and persistence

- `ps`: saved process state, including `wake_at` and `exit_code`.
- `world_frames(budget)`: full recursive relation, including filesystem/descriptor slots.
- `kernel_frames(budget)`: CPU-cell projection, including control state,
  cells, clock, syscall effects and output candidates.
- `kernel_trace(budget)`: read-only instruction events with syscall number,
  result, deadline, exit code and candidate output. Explicitly order by `tick`.
- `system_frames` / `system_trace`: preserve their v0.2 column shapes.
- `run_system(budget)`: preserves its v0.2 event columns while committing all
  kernel effects. Inspect the console and `ps` in subsequent SQL statements.

The recursive relation has no side effects. After computing a bounded trace,
`run_system` saves final contexts, cells, scheduler state and **all** intermediate
output events in a single data-modifying CTE. Its scheduler lock serializes
runners. An enclosing transaction rollback undoes output together with execution.
Readers see committed batches; output is not streamed during a running query.

This is a trusted development database. Raw writes to code, tables or clocks are
administrative/debugging actions outside the runtime API's guarantees. In
particular, do not rewind the clock under an existing console log. Privilege
separation and a guest shell are not implemented yet.
