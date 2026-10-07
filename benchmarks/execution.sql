-- Native PostgreSQL baseline. Run from the repository root in an EMPTY database:
-- psql -X -v ON_ERROR_STOP=1 -d sqlos_benchmark -f benchmarks/execution.sql
\set ON_ERROR_STOP on
\o /dev/null
\ir ../sql/001_sqlcpu.sql
\ir ../sql/002_processes.sql
\ir ../sql/003_syscalls.sql
\ir ../sql/004_sqlfs.sql
\ir ../sql/005_terminal.sql
\ir ../sql/006_checkpoints.sql
\set source `cat programs/snake.asm`
SELECT sqlos.assemble('snake', :'source');
SELECT sqlos.spawn('snake',560) AS pid \gset
SELECT count(*) FROM sqlos.run_system(2048);
SELECT sqlos.feed_input(:pid,convert_to('s','UTF8'));
SELECT sqlos.checkpoint();
\ir measure.sql
SELECT pg_temp.measure('before_warmup');
SELECT pg_temp.measure('before');
SELECT pg_temp.measure('before');
SELECT pg_temp.measure('before');
SELECT pg_temp.measure('before');
SELECT pg_temp.measure('before');
\ir ../sql/007_execution.sql
SELECT pg_temp.measure('after_warmup');
SELECT pg_temp.measure('after');
SELECT pg_temp.measure('after');
SELECT pg_temp.measure('after');
SELECT pg_temp.measure('after');
SELECT pg_temp.measure('after');
\o
SELECT version();
SELECT phase,min(instructions) AS instructions,round(min(ms)::numeric,1) AS min_ms,
 round(percentile_cont(0.5) WITHIN GROUP(ORDER BY ms)::numeric,1) AS median_ms,
 round(max(ms)::numeric,1) AS max_ms
FROM measurements WHERE phase IN('before','after') GROUP BY phase ORDER BY phase DESC;
