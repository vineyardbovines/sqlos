// Host plumbing only. Every virtual machine transition is implemented in SQL.
import { readFile } from 'node:fs/promises';
import { PGlite } from '@electric-sql/pglite';
export const migrations = ['001_sqlcpu', '002_processes', '003_syscalls', '004_sqlfs', '005_terminal', '006_checkpoints', '007_execution'];
export async function createComputer({ through = migrations.length } = {}) {
  const db = new PGlite();
  try {
    for (const name of migrations.slice(0, through)) await db.exec(await readFile(new URL(`../sql/${name}.sql`, import.meta.url), 'utf8'));
    return db;
  } catch (error) {
    await db.close();
    throw error;
  }
}
export async function loadSnake(db) {
  await db.query('SELECT sqlos.assemble($1,$2)', ['snake', await readFile(new URL('../programs/snake.asm', import.meta.url), 'utf8')]);
  return (await db.query("SELECT sqlos.spawn('snake',560) AS pid")).rows[0].pid;
}
