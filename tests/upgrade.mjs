// Migration and rollback integration checks; the harness only submits SQL files
// and compares results. The guest still executes exclusively inside PostgreSQL.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { PGlite } from '@electric-sql/pglite';
const db = new PGlite();
const file = async path => db.exec(await readFile(path, 'utf8'));
const rows = async sql => (await db.query(sql)).rows;
const snapshot = () => rows(`
 SELECT (SELECT json_agg(m ORDER BY id) FROM sqlos.machine m) AS machines,
        (SELECT json_agg(c ORDER BY machine_id,bank,address) FROM sqlos.cell c) AS cells,
        (SELECT json_agg(p ORDER BY pid) FROM sqlos.process p) AS processes,
        (SELECT json_agg(k) FROM sqlos.scheduler k) AS scheduler,
        (SELECT json_agg(o ORDER BY tick) FROM sqlos.console_output o) AS console,
        (SELECT json_agg(i ORDER BY id) FROM sqlos.inode i) AS inodes,
        (SELECT json_agg(d ORDER BY pid,fd) FROM sqlos.fd d) AS descriptors,
        (SELECT json_agg(b ORDER BY seq) FROM sqlos.terminal_input b) AS input
`);
try {
  await file('sql/001_sqlcpu.sql');
  await file('examples/fibonacci.sql');
  const [{ id }] = await rows("SELECT sqlos.boot('fibonacci',16) AS id");
  await db.query('SELECT * FROM sqlos.run($1,17)', [id]);
  await file('sql/002_processes.sql');
  const [{ status, cycles }] = await db.query('SELECT * FROM sqlos.run($1,100)', [id]).then(r => r.rows);
  assert.equal(status, 'HALTED');
  assert.equal(cycles, 90);
  await rows("SELECT sqlos.spawn('fibonacci',16)");
  await rows('SELECT * FROM sqlos.set_quantum(3)');
  await rows('SELECT count(*) FROM sqlos.run_system(7)');
  const beforeMachines = await rows('SELECT * FROM sqlos.machine ORDER BY id');
  const beforeClock = await rows('TABLE sqlos.scheduler');
  const beforeCells = await rows('SELECT * FROM sqlos.cell ORDER BY machine_id,bank,address');
  const expected = await rows('SELECT * FROM sqlos.system_trace(200) ORDER BY tick');
  await file('sql/003_syscalls.sql');
  assert.deepEqual(await rows('SELECT id,program_id,memory_words,pc,cycles,status,fault FROM sqlos.machine ORDER BY id'), beforeMachines);
  assert.deepEqual(await rows('SELECT singleton,ticks,cursor,used,quantum FROM sqlos.scheduler'), beforeClock);
  assert.deepEqual(await rows('SELECT * FROM sqlos.cell ORDER BY machine_id,bank,address'), beforeCells);
  assert.deepEqual(await rows('SELECT instructions=ticks AS preserved FROM sqlos.scheduler'), [{ preserved: true }]);
  assert.deepEqual(await rows('SELECT * FROM sqlos.run_system(200) ORDER BY tick'), expected);
  console.log('PASS: v0.1 and v0.2 migrations preserve execution, including a partial quantum');

  await file('examples/counter.sql');
  await file('examples/printers.sql');
  await rows("SELECT sqlos.spawn('printer_a',2)");
  await rows("SELECT sqlos.spawn('printer_b',2)");
  await rows('SELECT * FROM sqlos.set_quantum(2)');
  await rows('SELECT count(*) FROM sqlos.run_system(32)');
  assert.equal((await rows("SELECT count(*)::integer AS n FROM sqlos.ps WHERE state='WAITING'"))[0].n, 2);
  const oldTrace = await rows('SELECT * FROM sqlos.system_trace(200) ORDER BY tick');
  const oldMachine = await rows('SELECT * FROM sqlos.machine ORDER BY id');
  for (const path of ['sql/004_sqlfs.sql', 'sql/005_terminal.sql', 'sql/006_checkpoints.sql']) await file(path);
  assert.deepEqual(await rows('SELECT id,program_id,memory_words,pc,cycles,status,fault,wake_at,exit_code FROM sqlos.machine ORDER BY id'), oldMachine);
  await db.exec('BEGIN');
  assert.deepEqual(await rows('SELECT * FROM sqlos.run_system(200) ORDER BY tick'), oldTrace);
  await db.exec('ROLLBACK');
  console.log('PASS: SQLFS/terminal migration preserves sleeping guests and their remaining schedule');
  await file('examples/file-program.sql');
  const beforeOptimization = await snapshot();
  const previewBeforeOptimization = await rows('SELECT * FROM sqlos.system_trace(200) ORDER BY tick');
  await file('sql/007_execution.sql');
  assert.deepEqual(await snapshot(), beforeOptimization);
  assert.deepEqual(await rows('SELECT * FROM sqlos.system_trace(200) ORDER BY tick'), previewBeforeOptimization);
  console.log('PASS: execution optimization preserves the populated world and remaining trace');
  const populated = await snapshot();
  for (const path of ['tests/sqlcpu.sql', 'tests/processes.sql', 'tests/kernel.sql', 'tests/filesystem.sql', 'tests/terminal.sql']) await file(path);
  assert.deepEqual(await snapshot(), populated);
  console.log('PASS: all SQL suites restore populated machines, sleepers, console, and scheduler');
} finally {
  await db.close();
}
