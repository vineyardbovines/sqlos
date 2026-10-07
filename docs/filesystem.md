# SQLFS v0.4

SQLFS is guest storage inside PostgreSQL. `inode` contains 64 fixed slots; a
NULL `kind` means free, and an allocated slot contains its kind, parent, name,
and byte contents. A unique `(parent,name)` constraint defines directory entries.
Root is inode 1. `/tmp`, `/etc`, and `/etc/motd` exist initially. `fs_tree` walks
parent links with a recursive CTE and exposes paths, kinds, sizes, and contents.

`fd(pid,fd,inode,position,readable,writable)` holds 13 descriptor slots per process,
numbered 3–15. Slots 0 and 1 are fixed terminal endpoints (stdin arrives in the
terminal migration); 2 is reserved. Independent OPEN calls have independent
positions. CLOSE frees a slot; EXIT, HALT, or a CPU fault closes all regular-file
descriptors for that process. File contents outlive their creating process.

## Guest ABI

All calls use `TRAP`, R7 as the syscall number, R0 as the result, and preserve
R1–R7. Buffers use one byte per guest memory word, as with console WRITE.

| R7 | Operation | R0 input | R1 input | R2 input | R0 result |
| --- | --- | --- | --- | --- | --- |
| 1 | WRITE | fd | buffer address | byte count | bytes written or negative errno |
| 3 | OPEN | path address | path byte length | flags | descriptor or negative errno |
| 4 | READ | fd | buffer address | byte count | bytes read, 0 at EOF, or negative errno |
| 5 | CLOSE | fd | ignored | ignored | 0 or negative errno |
| 6 | MKDIR | path address | path byte length | ignored | 0 or negative errno |

OPEN flags are access mode **0 read / 1 write / 2 read-write**, plus **4 create**
and **8 truncate**. Access mode 3, unknown bits, and read-only truncate are
invalid. OPEN chooses the lowest available descriptor and starts at offset zero.
CREATE opens an existing file without clearing it unless TRUNCATE is also set.

Paths are length-delimited printable ASCII, at most 255 bytes, with names at
most 63 bytes. They must be absolute. Repeated slashes are accepted. `.` and
`..` are explicitly unsupported and return EINVAL. Directory traversal checks
every prefix. OPEN of a directory returns EISDIR; a file used as a parent returns
ENOTDIR. A trailing slash requires a directory, so it cannot create a regular
file. MKDIR creates only the last component and accepts a trailing slash.

Files contain up to 4096 bytes, including NUL and non-UTF-8 data. READ validates
the entire requested guest buffer, copies at most the remaining file length, and
advances the descriptor by the returned count. Bytes outside a short read are
unchanged. At EOF it returns 0. WRITE validates all source bytes and is atomic:
no partial write on error. Writes overwrite at the current offset and preserve
unaffected bytes. A position beyond EOF after another descriptor truncates the
file creates a zero-filled gap on the next nonempty write. Empty writes do not
extend a file or advance its position.

| Error | Meaning |
| --- | --- |
| -2 ENOENT | Missing file or parent directory |
| -9 EBADF | Invalid/closed fd or incompatible access mode |
| -14 EFAULT | Guest buffer out of bounds |
| -17 EEXIST | MKDIR target already exists |
| -20 ENOTDIR | A path component is a regular file |
| -21 EISDIR | OPEN target is a directory |
| -22 EINVAL | Invalid path, flags, length, or source byte value |
| -24 EMFILE | All 13 regular descriptors are in use |
| -27 EFBIG | Write would exceed the 4096-byte file limit |
| -28 ENOSPC | No free inode slot |

## Execution and transactions

`world_frames` extends the CPU's recursive relation with inode (`bank='i'`, PID
0) and descriptor (`bank='d'`) rows. Each iteration carries the whole world,
including unused slots. A successful create allocates a free slot in the next
frame; READ and WRITE consult the evolving frame, not the tables at batch start.
Consequently another process can open/read a newly created file in the same
`run_system` call. CPU cells remain individual rows, and files remain individual
inode rows; no serialized whole-filesystem blob hides their transitions.

At batch start, the recursive `fs_tree` view computes paths from parent links.
During execution, inode rows carry those derived paths. `path_info` recursively
constructs the requested prefixes, and SQL lookups match them against the current inode rows. Migration 007
materializes those lookups once per filesystem syscall. Creation preserves the path/parent relationship. Paths are
not duplicated in the persistent inode table.

`run_system` saves final inodes and descriptors alongside CPU cells, contexts,
clock, and console output. All changes share the scheduler lock and transaction.
`world_frames` is read-only, including its filesystem effects. Splitting budgets
preserves the result; rolling back execution rolls back file changes too.

This version has no unlink, rename, hard links, seek, append flag, ownership,
user permission model, persistence quota beyond the fixed bounds, or pipes.
Descriptor access modes are enforced. Administrative SQL can edit the tables;
it is outside the guest API's invariants and concurrency contract.

Run `npm run demo` or `make demo` for the guest file round trip. The guest itself
initializes its strings and executes CREATE/WRITE/CLOSE/OPEN/READ/console WRITE.
