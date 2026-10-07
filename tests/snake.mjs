// Tests drive the real guest. RAM edits below are explicit edge-case fixtures,
// never a second implementation of movement, collision, rendering, or food rules.
import assert from 'node:assert/strict';
import { createComputer, loadSnake } from '../scripts/runtime.mjs';
const db = await createComputer();
let checks = 0;
const timings = [];
const pass = name => { checks++; console.log('PASS:', name); };
try {
  const pid = await loadSnake(db);
  const query = async (sql, params = []) => (await db.query(sql, params)).rows;
  const memory = async () => Object.fromEntries((await query('SELECT address,value FROM sqlos.memory WHERE machine_id=$1', [pid])).map(r => [r.address, r.value]));
  const output = async () => (await query("SELECT convert_from(data,'UTF8') AS text FROM sqlos.console_output WHERE pid=$1 ORDER BY tick", [pid])).map(r => r.text).join('');
  const run = async (label) => {
    const start = performance.now();
    const [{ n }] = await query('SELECT count(*)::integer AS n FROM sqlos.run_system(2048)');
    const elapsed = performance.now() - start;
    timings.push({ label, instructions: n, ms: Math.round(elapsed) });
    return (await query('SELECT * FROM sqlos.ps WHERE pid=$1', [pid]))[0];
  };
  const key = async byte => {
    await query('SELECT sqlos.feed_input($1,$2)', [pid, Buffer.from(byte)]);
    return run(byte);
  };
  const put = async (address, value) => query("UPDATE sqlos.cell SET value=$3 WHERE machine_id=$1 AND bank='m' AND address=$2", [pid, address, value]);
  assert.equal((await run('boot')).state, 'BLOCKED');
  let m = await memory();
  assert.equal(m[2], 19); assert.equal(m[3], 3); assert.equal(m[4], 0); assert.equal(m[5], 34);
  const initial = await output();
  assert.match(initial, /SNAKE, WITH RECURSION/); assert.match(initial, /Score: 00/);
  assert.match(initial, /# oo@    #/); assert.match(initial, /#  \*     #/);
  pass('guest initializes and renders the board, score, controls, body and food');

  await key('s'); assert.equal((await memory())[2], 27);
  await key('s'); assert.equal((await memory())[2], 35);
  await key('a'); m = await memory();
  assert.equal(m[2], 34); assert.equal(m[3], 4); assert.equal(m[4], 1); assert.equal(m[7], 0);
  assert.equal(m[32 + m[5]], 0);
  pass('actual guest movement, growth, scoring, and food placement');
  await key('w'); await key('d'); m = await memory();
  assert.equal(m[2], 27); assert.equal(m[7], 0);
  pass('moving into the departing tail is allowed');

  await put(5, 28); // Place the next food in an empty neighboring cell.
  await key('d'); assert.equal((await memory())[3], 5);
  await key('s'); await key('a');
  await query('SELECT sqlos.checkpoint()');
  const beforeDeath = await memory();
  const beforeClock = await query('TABLE sqlos.scheduler');
  const beforeProcess = await query('SELECT * FROM sqlos.ps WHERE pid=$1', [pid]);
  const beforeOutput = await output();
  await key('w'); assert.equal((await memory())[7], 2);
  const deadOutput = await output();
  assert.doesNotMatch(deadOutput, /ERROR:|DETAIL:|HINT:/);
  assert.match(deadOutput, /Foreign key violation: head references own ass\./);
  pass('self collision is detected by guest instructions and emits only the foreign-key failure message');
  await query('SELECT sqlos.restore_checkpoint()');
  assert.deepEqual(await memory(), beforeDeath);
  assert.deepEqual(await query('TABLE sqlos.scheduler'), beforeClock);
  assert.deepEqual(await query('SELECT * FROM sqlos.ps WHERE pid=$1', [pid]), beforeProcess);
  assert.equal(await output(), beforeOutput);
  assert.equal((await query('SELECT count(*)::integer AS n FROM sqlos.run_system(10)'))[0].n, 0);
  pass('rollback restores RAM, process, scheduler and output without replaying fatal input');
  await key('a'); m = await memory(); assert.equal(m[2], 34); assert.equal(m[7], 0);
  pass('a different turn after rollback survives');

  await key('r'); m = await memory();
  assert.equal(m[2], 19); assert.equal(m[3], 3); assert.equal(m[4], 0); assert.equal(m[7], 0);
  pass('guest restart resets board, length, score, direction and deterministic food');
  await key('a'); m = await memory(); assert.equal(m[1], 1); assert.equal(m[2], 20);
  pass('an immediate reverse keeps the existing direction');
  await key('x'); assert.equal((await memory())[2], 20);
  pass('unknown keys do not move the snake');
  await key('d'); await key('d'); await key('d'); await key('d');
  assert.equal((await memory())[7], 1);
  assert.match(await output(), /Wall collision/);
  pass('horizontal board edges collide rather than wrap to another row');
  await key('r'); await key('w'); await key('w'); await key('w');
  assert.equal((await memory())[7], 1);
  pass('vertical board boundary collision');

  // A valid 46-cell serpentine body. Its next two moves occupy the last two
  // cells. The first growth must find the sole free cell by guest-side probing.
  await query(`UPDATE sqlos.cell SET value=CASE address
    WHEN 1 THEN -1 WHEN 2 THEN 42 WHEN 3 THEN 46 WHEN 4 THEN 43
    WHEN 5 THEN 41 WHEN 6 THEN 7 WHEN 7 THEN 0 WHEN 10 THEN 0 WHEN 11 THEN 45 ELSE value END
    WHERE machine_id=$1 AND bank='m'`, [pid]);
  await query(`UPDATE sqlos.cell SET value=CASE WHEN address-32 IN(40,41) THEN 0 ELSE 1 END
    WHERE machine_id=$1 AND bank='m' AND address BETWEEN 32 AND 79`, [pid]);
  await query(`UPDATE sqlos.cell SET value=((address-80)/8)*8 + CASE WHEN ((address-80)/8)%2=0
    THEN (address-80)%8 ELSE 7-(address-80)%8 END
    WHERE machine_id=$1 AND bank='m' AND address BETWEEN 80 AND 125`, [pid]);
  await key('a'); m = await memory(); assert.equal(m[3], 47); assert.equal(m[5], 40);
  pass('food probing finds the sole unoccupied cell');
  await key('a'); m = await memory(); assert.equal(m[3], 48); assert.equal(m[4], 45); assert.equal(m[5], -1); assert.equal(m[7], 3);
  assert.equal(Object.entries(m).filter(([a, v]) => +a >= 32 && +a < 80 && v === 1).length, 48);
  assert.match(await output(), /All rows occupied\. You win!/);
  pass('a full board wins without an infinite food-placement loop');
  await key('r'); assert.equal((await memory())[7], 0);
  assert.equal((await key('q')).state, 'EXITED');
  pass('restart after winning and guest EXIT on quit');
  console.table(timings);
  console.log(`${checks} guest-game checks passed. No host game engine was used.`);
} finally { await db.close(); }
