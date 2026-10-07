// Identical SQL workload for before/after timings. No guest execution in JS.
import assert from 'node:assert/strict';
import { readFile, writeFile, mkdir } from 'node:fs/promises';
import { dirname } from 'node:path';
import { createComputer, loadSnake } from './runtime.mjs';
const db = await createComputer({ through: 6 });
try {
  const pid = await loadSnake(db);
  await db.query('SELECT count(*) FROM sqlos.run_system(2048)');
  await db.query('SELECT sqlos.feed_input($1,$2)', [pid, Buffer.from('s')]);
  await db.query('SELECT sqlos.checkpoint()');
  await db.exec(await readFile(new URL('../benchmarks/measure.sql', import.meta.url), 'utf8'));
  const plans = {};
  for (const phase of ['before', 'after']) {
    if (phase === 'after') await db.exec(await readFile(new URL('../sql/007_execution.sql', import.meta.url), 'utf8'));
    // First call warms this query plan; retained repetitions measure steady use.
    await db.query('SELECT pg_temp.measure($1)', [`${phase}_warmup`]);
    for (let n = 0; n < 5; n++) await db.query('SELECT pg_temp.measure($1)', [phase]);
    await db.query('SELECT sqlos.restore_checkpoint()');
    plans[phase] = (await db.query('EXPLAIN (ANALYZE,BUFFERS,TIMING OFF,FORMAT JSON) SELECT count(*) FROM sqlos.world_frames(2048)')).rows[0]['QUERY PLAN'];
  }
  console.log((await db.query('SELECT version()')).rows[0].version);
  console.table((await db.query(`SELECT phase,min(instructions)::integer AS instructions,
    round(min(ms)::numeric,1) AS min_ms,round(percentile_cont(0.5) WITHIN GROUP(ORDER BY ms)::numeric,1) AS median_ms,
    round(max(ms)::numeric,1) AS max_ms FROM measurements WHERE phase IN('before','after') GROUP BY phase ORDER BY phase DESC`)).rows);
  const scans = phase => {
    const found = [];
    function visit(node) {
      if (node['Relation Name'] === 'terminal_input') found.push({ node: node['Node Type'], loops: node['Actual Loops'] });
      for (const child of node.Plans ?? []) visit(child);
    }
    visit(plans[phase][0].Plan);
    return found;
  };
  console.log('terminal input table scans:', JSON.stringify({ before: scans('before'), after: scans('after') }));
  assert.equal(scans('after').reduce((n, s) => n + s.loops, 0), 2, 'stdin must be inspected once per READ, not once per state row');
  // A pure CPU workload must never scan FS or input. The plan assertions are
  // structural counters, not brittle wall-clock performance thresholds.
  await db.query('DELETE FROM sqlos.process');
  await db.query('SELECT sqlos.assemble($1,$2)', ['cpu_benchmark', 'LI R0, 1\nagain:\nADD R0, R0, R0\nJMP again']);
  await db.query("SELECT sqlos.spawn('cpu_benchmark',560)");
  plans.cpu = (await db.query('EXPLAIN (ANALYZE,TIMING OFF,FORMAT JSON) SELECT count(*) FROM sqlos.world_frames(20)')).rows[0]['QUERY PLAN'];
  function find(node, name) { return [...(node['Subplan Name'] === `CTE ${name}` ? [node] : []), ...(node.Plans ?? []).flatMap(n => find(n, name))]; }
  for (const name of ['write_buffer', 'path_buffer', 'fs', 'input']) {
    const nodes = find(plans.cpu[0].Plan, name);
    assert.equal(nodes.length, 1, `missing ${name} plan evidence`);
    assert.equal(nodes[0]['Actual Rows'], 0, `${name} produced work for ordinary CPU instructions`);
  }
  assert.equal(scans('cpu').reduce((n, s) => n + s.loops, 0), 0, 'CPU-only execution scanned stdin');
  for (const name of ['write_buffer', 'path_buffer', 'path', 'descriptors']) {
    assert.equal(find(plans.cpu[0].Plan, name)[0]['Actual Loops'], 0, `${name} was evaluated for ordinary CPU instructions`);
  }
  const inodePlan = find(plans.cpu[0].Plan, 'inodes')[0];
  assert.equal(inodePlan.Plans.find(n => n['CTE Name'] === 'current_frame')['Actual Loops'], 0, 'CPU-only execution scanned filesystem rows');
  console.log('PASS: CPU-only execution produces no buffer, filesystem, or stdin effects; stdin reads run once per instruction.');
  const path = process.argv[2];
  if (path) {
    await mkdir(dirname(path), { recursive: true });
    await writeFile(path, JSON.stringify(plans, null, 2) + '\n');
  }
} finally { await db.close(); }
