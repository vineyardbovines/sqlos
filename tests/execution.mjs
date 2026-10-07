// Differential verification against the installed pre-optimization SQL engine.
// Historical SQL definitions are the oracle; no host interpreter is involved.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { createComputer, loadSnake } from '../scripts/runtime.mjs';
const db = await createComputer({ through: 6 });
const query = async (sql, params = []) => (await db.query(sql, params)).rows;
const file = async name => db.exec(await readFile(name, 'utf8'));
try {
  for (const [original, reference, signature] of [
    ['world_frames', 'reference_frames', 'sqlos.cycle_budget'],
    ['run_system', 'reference_run', 'sqlos.cycle_budget'],
  ]) {
    const [{ definition }] = await query('SELECT pg_get_functiondef($1::regprocedure) AS definition', [`sqlos.${original}(${signature})`]);
    await db.exec(definition.replace(`FUNCTION sqlos.${original}(`, `FUNCTION pg_temp.${reference}(`)
      .replaceAll('FROM sqlos.world_frames(', 'FROM pg_temp.reference_frames('));
  }
  await file('sql/007_execution.sql');
  const snapshot = async () => (await query(`SELECT
    (SELECT jsonb_agg(m ORDER BY id) FROM sqlos.machine m) AS machines,
    (SELECT jsonb_agg(c ORDER BY machine_id,bank,address) FROM sqlos.cell c) AS cells,
    (SELECT jsonb_agg(p ORDER BY pid) FROM sqlos.process p) AS processes,
    (SELECT jsonb_agg(k) FROM sqlos.scheduler k) AS clock,
    (SELECT jsonb_agg(i ORDER BY id) FROM sqlos.inode i) AS inodes,
    (SELECT jsonb_agg(f ORDER BY pid,fd) FROM sqlos.fd f) AS descriptors,
    (SELECT jsonb_agg(b ORDER BY seq) FROM sqlos.terminal_input b) AS input,
    (SELECT jsonb_agg(o ORDER BY tick) FROM sqlos.console_output o) AS output
  `))[0];
  async function compare(name, chunks) {
    const budget = chunks.reduce((a, b) => a + b, 0);
    const initial = await snapshot();
    const [{ same }] = await query(`WITH old AS MATERIALIZED (SELECT * FROM pg_temp.reference_frames($1)),
      fast AS MATERIALIZED (SELECT * FROM sqlos.world_frames($1))
      SELECT NOT EXISTS((TABLE old EXCEPT ALL TABLE fast) UNION ALL (TABLE fast EXCEPT ALL TABLE old)) AS same`, [budget]);
    assert.equal(same, true, `${name}: intermediate frames differ`);
    assert.deepEqual(await snapshot(), initial, `${name}: preview mutated the world`);
    await query('SELECT sqlos.checkpoint()');
    const expectedEvents = await query('SELECT * FROM pg_temp.reference_run($1) ORDER BY tick', [budget]);
    const expectedWorld = await snapshot();
    await query('SELECT sqlos.restore_checkpoint()');
    assert.deepEqual(await snapshot(), initial, `${name}: reference rollback failed`);
    const events = [];
    for (const chunk of chunks) events.push(...await query('SELECT * FROM sqlos.run_system($1) ORDER BY tick', [chunk]));
    assert.deepEqual(events, expectedEvents, `${name}: split-budget events differ`);
    assert.deepEqual(await snapshot(), expectedWorld, `${name}: final world differs`);
    await query('SELECT sqlos.restore_checkpoint()');
    assert.deepEqual(await snapshot(), initial, `${name}: optimized rollback failed`);
    console.log(`PASS: ${name}: every frame, split events, final world and checkpoint restore`);
  }
  await file('examples/fibonacci.sql');
  await file('examples/counter.sql');
  await query("SELECT sqlos.spawn('fibonacci',16)");
  await query("SELECT sqlos.spawn('counter',1)");
  await query('SELECT * FROM sqlos.set_quantum(3)');
  await compare('preemption and private memory', [0, 1, 2, 7, 130]);
  await query('DELETE FROM sqlos.process');
  await file('examples/file-program.sql');
  await file('examples/printers.sql');
  await query("SELECT sqlos.spawn('file_demo',64)");
  await query("SELECT sqlos.spawn('printer_a',2)");
  await query("SELECT sqlos.spawn('printer_b',2)");
  await compare('file operations, console, sleep and exit', [1, 13, 0, 67, 200]);
  await query('DELETE FROM sqlos.process');
  await query('SELECT sqlos.assemble($1,$2)', ['edge', `LI R0, -2147483648
LI R1, -1
DIV R2, R0, R1
MOD R2, R0, R1
SUB R2, R0, R1
MUL R2, R0, R1
MOV R2, R0
LI R7, 123
TRAP
JZ R1, bad
JLT R1, R2, bad
JNZ R1, finish
bad:
HALT
finish:
LI R0, 0
DIV R2, R1, R0
`]);
  await query("SELECT sqlos.spawn('edge',1)");
  await compare('arithmetic, syscall errors, branches and faults', [1, 2, 5, 40]);
  await query('DELETE FROM sqlos.process');
  const pid = await loadSnake(db);
  await query('SELECT * FROM sqlos.set_quantum(2)');
  await query('SELECT count(*) FROM sqlos.run_system(2048)');
  await query('SELECT sqlos.feed_input($1,$2)', [pid, Buffer.from('s')]);
  await compare('Snake turn and terminal input consumption', [1, 0, 2, 13, 184]);
  await query('DELETE FROM sqlos.process');
  await compare('empty system', [0, 1, 10]);
} finally { await db.close(); }
