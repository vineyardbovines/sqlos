// Terminal transport, execution budgets, and generic world checkpoint controls.
// No board, movement, food, score, collision, or game-state interpretation here.
import { emitKeypressEvents } from 'node:readline';
import { createComputer, loadSnake } from './runtime.mjs';
const scripted = process.argv.indexOf('--script');
if (!process.stdin.isTTY && scripted < 0) {
  console.error('Use an interactive terminal, or: npm run snake -- --script ssaUq');
  process.exit(1);
}
const db = await createComputer();
process.once('exit', () => {
  if (process.stdin.isTTY) process.stdin.setRawMode(false);
  process.stdout.write('\x1b[?25h');
});
let lastOutput = 0;
let closed = false;
let busy = false;
let stopRequested = false;
const pid = await loadSnake(db);
async function output(replay = false) {
  if (replay) lastOutput = 0;
  const { rows } = await db.query('SELECT tick,data FROM sqlos.console_output WHERE pid=$1 AND tick>$2 ORDER BY tick', [pid, lastOutput]);
  for (const row of rows) {
    process.stdout.write(Buffer.from(row.data));
    lastOutput = row.tick;
  }
}
async function run() {
  let state;
  do {
    await db.query('SELECT count(*) FROM sqlos.run_system(2048)');
    state = (await db.query('SELECT state FROM sqlos.ps WHERE pid=$1', [pid])).rows[0]?.state;
  } while (state === 'READY' || state === 'WAITING');
  await output();
  if (state === 'FAULTED') throw Error('Guest fault: ' + JSON.stringify((await db.query('SELECT * FROM sqlos.ps WHERE pid=$1', [pid])).rows[0]));
  return state;
}
async function key(byte) {
  if (byte === 'u') {
    if ((await db.query('SELECT sqlos.restore_checkpoint() AS restored')).rows[0].restored) await output(true);
    return 'BLOCKED';
  }
  // Capture BEFORE input delivery. Undo removes the fatal byte as well as its
  // CPU/FS/output effects; it cannot immediately consume that byte again.
  await db.query('SELECT sqlos.checkpoint()');
  await db.query('SELECT sqlos.feed_input($1,$2)', [pid, Buffer.from(byte)]);
  return run();
}
async function close() {
  if (closed) return;
  closed = true;
  if (process.stdin.isTTY) process.stdin.setRawMode(false);
  process.stdin.pause();
  process.stdout.write('\x1b[?25h\n');
  await db.close();
}
try {
  process.stdout.write('Booting SQLCPU guest… (turn-based; one move per key)\n\x1b[?25l');
  await run();
  if (scripted >= 0) {
    for (const byte of (process.argv[scripted + 1] ?? '').toLowerCase()) {
      if (await key(byte) === 'EXITED') break;
    }
    await close();
  } else {
    emitKeypressEvents(process.stdin);
    process.stdin.setRawMode(true);
    process.stdin.resume();
    process.stdin.on('keypress', async (text, event) => {
      if (closed) return;
      if (event.ctrl && event.name === 'c') {
        stopRequested = true;
        if (!busy) await close();
        return;
      }
      // Discard typeahead while SQL is running; each turn gets one delivered key.
      if (busy) return;
      const byte = ({ up: 'w', down: 's', left: 'a', right: 'd' })[event.name]
        ?? (text?.length === 1 && /^[a-z]$/i.test(text) ? text.toLowerCase() : null);
      if (!byte) return;
      busy = true;
      try {
        if (await key(byte) === 'EXITED' || stopRequested) await close();
      } catch (error) {
        console.error(error);
        process.exitCode = 1;
        await close();
      } finally { busy = false; }
    });
  }
} catch (error) {
  console.error(error);
  process.exitCode = 1;
  await close();
}
