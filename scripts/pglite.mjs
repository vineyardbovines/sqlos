// Optional PostgreSQL/WASM harness. Only loads SQL and displays result rows.
// Instruction decoding, CPU transitions, branching and iteration are all SQL.
import { readFile } from 'node:fs/promises';
import { PGlite } from '@electric-sql/pglite';

const db = new PGlite();
try {
  console.log((await db.query('SELECT version()')).rows[0].version);
  for (const path of ['sql/001_sqlcpu.sql', 'sql/002_processes.sql', 'sql/003_syscalls.sql', 'sql/004_sqlfs.sql', 'sql/005_terminal.sql', 'sql/006_checkpoints.sql', 'sql/007_execution.sql',
    'examples/fibonacci.sql', 'examples/counter.sql', 'examples/printers.sql', 'examples/file-program.sql', ...process.argv.slice(2)]) {
    const results = await db.exec(await readFile(path, 'utf8'));
    for (const result of results) {
      if (result.rows.length) console.table(result.rows);
    }
  }
} catch (error) {
  console.error(error.message, error.detail ?? '', error.where ?? '');
  process.exitCode = 1;
} finally {
  await db.close();
}
