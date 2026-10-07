# SQL assembler and terminal

`sqlos.assemble(name, source)` creates a new program and returns its ID. It is a
SQL implementation with two logical passes: number instructions/resolve labels,
then insert checked instruction rows and initial memory data. No host assembler
or custom ISA extension is needed by Snake. Existing program names are rejected;
failed assembly is transactional and leaves no partial program.

```sql
SELECT sqlos.assemble('greeting', $asm$
; Comments occupy their own lines. Registers and mnemonics are case-insensitive.
.text 16 "hello\n"
start:
LI R7, 1
LI R0, 1
LI R1, 16
LI R2, 6
TRAP
LI R7, 0
LI R0, 0
TRAP
$asm$);
SELECT sqlos.spawn('greeting', 32);
SELECT count(*) FROM sqlos.run_system(100);
```

Labels occupy their own lines and are case-sensitive identifiers. JMP/JZ/JNZ/JLT
accept a label or decimal instruction address. LI takes a signed decimal integer.
All existing ISA operand rules apply. `.word address integer` initializes one
word; `.text address "JSON string"` initializes UTF-8 bytes without a terminating
NUL. Use `.word` to represent binary NUL. Directives do not occupy code addresses.
Overlapping data, duplicate/unknown labels, bad operands, and unknown mnemonics
fail. `boot`/`spawn` copies `program_data` into private guest memory, zero-fills
other cells, and rejects allocations too small for the declared data.

## Terminal input

READ (R7=4) now accepts fd 0. `feed_input(pid, bytes bytea)` queues bytes in
`terminal_input(seq,pid,byte)` and wakes a process blocked on stdin. It serializes
with execution on the scheduler lock and advances no guest time.

READ uses R1 as the destination and R2 as the maximum byte count. With input
available it returns up to that many bytes, preserving order, and advances the
process's `input_cursor`. A short read is valid. With no input and a positive
length, the process becomes BLOCKED and retains PC at TRAP. That attempted
instruction consumes one cycle; after input arrives it retries the TRAP. Zero
length returns zero immediately. Bounds/negative-length errors return EFAULT or
EINVAL without consuming input. There is no EOF signal or separate poll syscall
for stdin yet. A system with only BLOCKED/terminal processes stops immediately.

Input rows are retained so inspection/checkpoints can account for consumption;
the cursor determines what remains readable. fd 0 and fd 1 are fixed endpoints,
not regular descriptor slots, and cannot be closed in this version. Spawn starts
with an empty input queue. Only the host inserts keyboard bytes; only SQL decides
when a guest reads them or wakes up.

## Terminal output convention

WRITE to fd 1 appends byte chunks to `console_output` in tick order. Ordinary
programs can emit arbitrary binary bytes. The Snake terminal contract is ASCII
text with ANSI `ESC[2J` (clear) and `ESC[H` (home); the guest emits a complete
visible frame as ordered writes. The host writes these bytes unchanged to its
terminal. It never reconstructs a board or score from RAM. Guest code updates
only the affected cells of its own frame buffer before emitting that buffer.

The host maps arrow key events to WASD bytes and normalizes letters to lowercase.
That is terminal key translation; movement/reversal/collision decisions stay in
guest instructions. Execution budgets bound database work. BLOCKED means the
host can wait for input, not that a background SQL CPU continues running.
