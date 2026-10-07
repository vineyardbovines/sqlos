# SNAKE, WITH RECURSION

After `npm ci`, launch the playable terminal game with one command:

```sh
npm run snake
```

Node 22+ and an ANSI terminal are required. It boots a fresh in-memory PGlite
PostgreSQL instance, loads SQLOS, assembles `programs/snake.asm` in SQL, and spawns
it as a normal SQLCPU process with 560 memory words. Docker is unnecessary for
this launcher. The same migrations and assembled program work with the native
PostgreSQL SQL APIs; the interactive transport currently uses PGlite only.

WASD or arrow keys move one step. R restarts, Q exits through the guest EXIT
syscall, and Ctrl-C closes the host transport. **U restores the checkpoint before
the most recently delivered key.** Press it immediately after a fatal move, then
choose a different direction. The board is 8×6: `@` is the head, `o` the body,
`*` food, and `#` a wall. A two-digit score counts eaten food. Immediate reversal
is ignored and the snake continues one step in its previous direction. Unknown
keys do not move it. After death, R and Q remain guest-handled controls.

## The execution boundary

`programs/snake.asm` implements initialization, a ring-buffer body, occupancy,
direction selection, growth, tail removal, collisions, scoring, deterministic
food placement, winning, restart, and text rendering. `assemble` turns that text
into instruction rows; `world_frames` fetches/executes those instructions. Guest
READ/WRITE go through the same kernel as other programs.

`scripts/snake.mjs` loads the program, captures keys, submits execution budgets,
and writes committed output bytes. Its only special control is the generic
world-checkpoint key U. It never reads game RAM or decides a game rule.
`scripts/runtime.mjs` only loads SQL files and assembles/spawns the guest.

| Guest memory | Meaning |
| --- | --- |
| 0 | Input byte |
| 1–7 | Direction, head cell, length, score, food cell, seed, outcome |
| 8–18 | Movement/rendering scratch, ring tail/head indices, old tail/head |
| 32–79 | 48 occupancy cells |
| 80–127 | Body positions in a 48-slot ring buffer |
| 128–215 | ASCII board frame buffer |
| 216–554 | Title/controls, mutable score digits, and outcome messages |

Food starts reproducibly from seed 7. Guest arithmetic updates the candidate as
`(seed * 17 + 11) mod 48`, then probes subsequent cells modulo 48 until finding
an empty one. Linear probing guarantees success whenever a cell is free;
length 48 takes the win path first and places no food. This is deterministic
placement, not a claim of statistically uniform randomness. Entering a departing
tail cell is allowed when the move does not grow the snake.

Self collision emits:

```text
Foreign key violation: head references own ass.
```

## Timing: deliberately turn-based

On this environment's PostgreSQL 18.3/PGlite 0.5.8, migration 007 reduced a
164-instruction move from a median **1128 ms to 264 ms** across five repetitions
of the same saved world. The original full-board repaint once cost roughly nine
seconds; guest rendering was optimized first, then the relational execution
engine. Guest memory remains rows. See [performance](performance.md) for query
plan evidence, reproducible commands, and the unmeasured native comparison.
`npm run test:snake` prints fresh timings across gameplay scenarios.

There is no real-time movement timer and no use of logical SLEEP as a wall-clock
delay. Each delivered direction key causes one guest turn, followed by a blocking
stdin READ. The host submits 2048-instruction budgets until the guest blocks or
exits and ignores key events received while a turn is in flight. Let each move
finish before pressing the next key. The controls remain turn-based; faster execution has not changed the pacing
contract or added an automatic movement timer. All CPU and scheduler decisions remain
SQL despite the host controlling when to submit a budget.

## Rollback without a long transaction

`checkpoint()` atomically copies the virtual world into relational snapshot
tables. `restore_checkpoint()` atomically restores machines/cells, process
membership, scheduler, filesystem contents, descriptor positions/modes, keyboard
queue/cursors, and console log. Both serialize with execution and input on the
scheduler lock. No database transaction stays open while the player thinks.

The host takes a checkpoint **before delivering each key**. Restoring it removes
the fatal keyboard byte and its effects; the blocked guest cannot immediately
repeat that move. Host key events are not retained in a replay queue. The host
replays the restored console bytes, whose clear/home frames redraw the restored
screen. U itself is not delivered as input or saved as a new checkpoint.

There is one checkpoint, covering the entire virtual world rather than just
Snake. Pressing another ordinary key replaces it, including an ignored key after
death. Restore is repeatable until the next key. Program code is not snapshotted;
do not administratively edit it between capture and restore. PostgreSQL identity
sequences remain monotonic, while all guest-visible queues/cursors and execution
state are restored. A new launcher invocation creates a fresh database, so this
is an in-session undo feature, not a save file across launches.

## Verification

`npm test` runs the existing CPU, scheduler, and syscall suites plus filesystem,
assembler, terminal, checkpoint, migration, and real-guest game checks. The game
suite delivers keys to `feed_input` and executes SQLCPU, checking movement,
growth, food exclusion, tail entry, reversal, both collision kinds and messages,
restart, full-board handling, quit, and alternate survival after rollback.
A valid near-full serpentine snake is seeded as a focused guest-RAM fixture to
test the final two growth steps. No host game engine supplies expected transitions.

For a noninteractive terminal-output smoke run:

```sh
npm run snake -- --script ssaUq
```

This uses the same guest and transport. The interactive launcher was also run
in a PTY to verify terminal rendering and arrow-key input. Native multi-session
locking checks are provided separately; this environment could not run them.
