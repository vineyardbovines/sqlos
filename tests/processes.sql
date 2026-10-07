BEGIN;
SET LOCAL statement_timeout = '60s';
-- Isolate the scheduler during the test, restoring existing processes on rollback.
SELECT singleton FROM sqlos.scheduler FOR UPDATE;
DELETE FROM sqlos.process;
UPDATE sqlos.scheduler SET ticks=0, cursor=0, used=0, quantum=3;
CREATE TEMP TABLE checks (name text PRIMARY KEY, passed boolean NOT NULL CHECK(passed));
CREATE TEMP TABLE pids (name text PRIMARY KEY, pid bigint NOT NULL);

INSERT INTO checks SELECT 'empty system stops without ticks',
  NOT EXISTS(SELECT FROM sqlos.run_system(100));
INSERT INTO checks SELECT 'empty scheduler unchanged', ticks=0 AND cursor=0 AND used=0 FROM sqlos.scheduler;
INSERT INTO pids VALUES ('standalone',sqlos.boot('counter',1));
INSERT INTO checks SELECT 'standalone contexts are not scheduled',
  NOT EXISTS(SELECT FROM sqlos.run_system(10));
INSERT INTO pids VALUES ('fib',sqlos.spawn('fibonacci',16));
INSERT INTO pids VALUES ('count',sqlos.spawn('counter',1));
INSERT INTO checks SELECT 'process view exposes contexts', count(*)=2 AND bool_and(state='READY' AND cycles=0)
FROM sqlos.ps;
INSERT INTO checks SELECT 'private cell sets start at zero', count(*)=33 AND bool_and(value=0)
FROM sqlos.cell c JOIN sqlos.process p ON p.pid=c.machine_id;

CREATE TEMP TABLE expected_frames AS SELECT * FROM sqlos.system_frames(200);
CREATE TEMP TABLE expected_events AS SELECT * FROM sqlos.system_trace(200);
INSERT INTO checks SELECT 'preview executes both programs', count(*)=125 AND max(tick)=125 FROM expected_events;
INSERT INTO checks SELECT 'preview has no side effects',
  (SELECT ticks=0 AND cursor=0 AND used=0 FROM sqlos.scheduler)
  AND (SELECT bool_and(cycles=0) FROM sqlos.ps)
  AND (SELECT bool_and(value=0) FROM sqlos.cell c JOIN sqlos.process p ON p.pid=c.machine_id);
INSERT INTO checks SELECT 'round robin uses exact three-instruction quanta',
  array_agg(p.name ORDER BY e.tick)=ARRAY['fib','fib','fib','count','count','count','fib','fib','fib','count','count','count']
FROM expected_events e JOIN pids p ON p.pid=e.pid WHERE e.tick<=12;
INSERT INTO checks SELECT 'zero budget emits no instructions', NOT EXISTS(SELECT FROM sqlos.run_system(0));
INSERT INTO checks SELECT 'zero budget does not dispatch', ticks=0 AND cursor=0 AND used=0 FROM sqlos.scheduler;

CREATE TEMP TABLE actual_events AS SELECT * FROM sqlos.run_system(2);
INSERT INTO checks SELECT 'partial quantum is persisted', ticks=2 AND used=2
 AND cursor=(SELECT pid FROM pids WHERE name='fib') FROM sqlos.scheduler;
INSERT INTO checks SELECT 'only the chosen process advances',
  (SELECT cycles=2 FROM sqlos.ps WHERE pid=(SELECT pid FROM pids WHERE name='fib'))
  AND (SELECT cycles=0 FROM sqlos.ps WHERE pid=(SELECT pid FROM pids WHERE name='count'));
INSERT INTO checks SELECT 'standalone API cannot bypass scheduler',
  NOT EXISTS(SELECT FROM sqlos.run((SELECT pid FROM pids WHERE name='fib'),10));
INSERT INTO actual_events SELECT * FROM sqlos.run_system(7);
INSERT INTO actual_events SELECT * FROM sqlos.run_system(200);
INSERT INTO checks SELECT 'chunked execution has the same event sequence', NOT EXISTS (
  (TABLE actual_events EXCEPT TABLE expected_events)
  UNION ALL (TABLE expected_events EXCEPT TABLE actual_events)
) AND (SELECT count(*)=125 FROM actual_events);
INSERT INTO checks SELECT 'chunked execution has the same cells', NOT EXISTS (
  (SELECT c.machine_id,c.bank,c.address,c.value FROM sqlos.cell c JOIN sqlos.process p ON p.pid=c.machine_id
   EXCEPT SELECT pid,bank,address,value FROM expected_frames WHERE tick=125)
  UNION ALL
  (SELECT pid,bank,address,value FROM expected_frames WHERE tick=125
   EXCEPT SELECT c.machine_id,c.bank,c.address,c.value FROM sqlos.cell c JOIN sqlos.process p ON p.pid=c.machine_id)
);
INSERT INTO checks SELECT 'saved control contexts equal final frames', bool_and(
  m.pc=f.pc AND m.cycles=f.cycles AND m.status=f.status AND m.fault IS NOT DISTINCT FROM f.fault)
FROM expected_frames f JOIN sqlos.machine m ON m.id=f.pid WHERE f.tick=125 AND f.bank='r' AND f.address=0;
INSERT INTO checks SELECT 'scheduler ticks account for every instruction', ticks=125
 AND ticks=(SELECT sum(cycles) FROM sqlos.ps) FROM sqlos.scheduler;
INSERT INTO checks SELECT 'both guest programs halt', count(*)=2 AND bool_and(state='HALTED') FROM sqlos.ps;
INSERT INTO checks SELECT 'Fibonacci result under preemption',
  array_agg(value ORDER BY address)=ARRAY[0,1,1,2,3,5,8,13,21,34,55,89]
FROM sqlos.memory WHERE machine_id=(SELECT pid FROM pids WHERE name='fib') AND address<12;
INSERT INTO checks SELECT 'same address belongs to independent processes',
  (SELECT value=0 FROM sqlos.memory WHERE machine_id=(SELECT pid FROM pids WHERE name='fib') AND address=0)
  AND (SELECT value=10 FROM sqlos.memory WHERE machine_id=(SELECT pid FROM pids WHERE name='count') AND address=0);
INSERT INTO checks SELECT 'standalone context remains untouched', cycles=0 AND pc=0
FROM sqlos.machine WHERE id=(SELECT pid FROM pids WHERE name='standalone');
INSERT INTO checks SELECT 'halted system emits no idle ticks', NOT EXISTS(SELECT FROM sqlos.run_system(100));
INSERT INTO checks SELECT 'idle scheduler retains position', ticks=125 FROM sqlos.scheduler;

-- Spawn after idle: completed contexts are skipped and the new process runs.
INSERT INTO pids VALUES ('late',sqlos.spawn('counter',1));
CREATE TEMP TABLE late_events AS SELECT * FROM sqlos.run_system(100);
INSERT INTO checks SELECT 'spawn after idle runs only the new process', count(*)=35
 AND bool_and(pid=(SELECT pid FROM pids WHERE name='late')) AND min(tick)=126 AND max(tick)=160 FROM late_events;

-- Whole-system rollback includes the scheduler's partially consumed slice.
INSERT INTO pids VALUES ('rollback',sqlos.spawn('counter',1));
CREATE TEMP TABLE before_scheduler AS TABLE sqlos.scheduler;
CREATE TEMP TABLE before_contexts AS TABLE sqlos.machine;
CREATE TEMP TABLE before_cells AS TABLE sqlos.cell;
SAVEPOINT before_batch;
SELECT count(*) FROM sqlos.run_system(17);
ROLLBACK TO before_batch;
INSERT INTO checks SELECT 'transaction restores scheduler, contexts and cells',
  NOT EXISTS(TABLE sqlos.scheduler EXCEPT TABLE before_scheduler)
  AND NOT EXISTS(TABLE sqlos.machine EXCEPT TABLE before_contexts)
  AND NOT EXISTS(TABLE sqlos.cell EXCEPT TABLE before_cells);

-- Terminal events relinquish the CPU immediately, without wasting a quantum.
DELETE FROM sqlos.process;
UPDATE sqlos.scheduler SET ticks=0,cursor=0,used=0,quantum=10;
INSERT INTO sqlos.program(name) VALUES ('test_sched_empty'),('test_sched_bounds'),('test_sched_halt'),('test_sched_loop');
INSERT INTO sqlos.instruction(program_id,address,opcode)
SELECT id,0,'HALT' FROM sqlos.program WHERE name='test_sched_halt';
INSERT INTO sqlos.instruction(program_id,address,opcode,dst,a,b,imm)
SELECT id,0,'LI',0,NULL,NULL,-1 FROM sqlos.program WHERE name='test_sched_bounds';
INSERT INTO sqlos.instruction(program_id,address,opcode,a,b)
SELECT id,1,'STORE',0,1 FROM sqlos.program WHERE name='test_sched_bounds';
INSERT INTO sqlos.instruction(program_id,address,opcode,target)
SELECT id,0,'JMP',0 FROM sqlos.program WHERE name='test_sched_loop';
INSERT INTO pids VALUES ('empty',sqlos.spawn('test_sched_empty',1));
INSERT INTO pids VALUES ('bounds',sqlos.spawn('test_sched_bounds',1));
INSERT INTO pids VALUES ('halt',sqlos.spawn('test_sched_halt',1));
INSERT INTO pids VALUES ('survivor',sqlos.spawn('counter',1));
CREATE TEMP TABLE terminal_events AS SELECT * FROM sqlos.run_system(100);
INSERT INTO checks SELECT 'fault and HALT switch immediately',
  array_agg(p.name ORDER BY e.tick)=ARRAY['empty','bounds','bounds','halt','survivor']
FROM terminal_events e JOIN pids p ON p.pid=e.pid WHERE e.tick<=5;
INSERT INTO checks SELECT 'bad PC is a guest fault event', opcode IS NULL AND state='FAULTED' AND cycles=1 AND pc=0
FROM terminal_events WHERE tick=1;
INSERT INTO checks SELECT 'fault cause survives context switch', fault='MEMORY_BOUNDS' AND pc=1 AND cycles=2
FROM sqlos.ps WHERE pid=(SELECT pid FROM pids WHERE name='bounds');
INSERT INTO checks SELECT 'failed STORE preserves private memory', value=0 FROM sqlos.memory
WHERE machine_id=(SELECT pid FROM pids WHERE name='bounds') AND address=0;
INSERT INTO checks SELECT 'healthy process finishes after peers terminate', state='HALTED' AND cycles=35
FROM sqlos.ps WHERE pid=(SELECT pid FROM pids WHERE name='survivor');
INSERT INTO checks SELECT 'terminal processes never run twice', count(*)=39 AND max(tick)=39 FROM terminal_events;

-- Fairness with three nonterminating processes, including a budget split.
DELETE FROM sqlos.process;
UPDATE sqlos.scheduler SET ticks=0,cursor=0,used=0,quantum=3;
INSERT INTO pids VALUES ('loop1',sqlos.spawn('test_sched_loop',1));
INSERT INTO pids VALUES ('loop2',sqlos.spawn('test_sched_loop',1));
INSERT INTO pids VALUES ('loop3',sqlos.spawn('test_sched_loop',1));
CREATE TEMP TABLE loop_events AS SELECT * FROM sqlos.run_system(4);
INSERT INTO loop_events SELECT * FROM sqlos.run_system(23);
INSERT INTO checks SELECT 'infinite processes obey global budget', count(*)=27 AND max(tick)=27 FROM loop_events;
INSERT INTO checks SELECT 'three runnable processes get equal turns', count(*)=3 AND bool_and(cycles=9 AND state='READY')
FROM sqlos.ps;
INSERT INTO checks SELECT 'quantum one is supported', quantum=1 AND used=0 FROM sqlos.set_quantum(1);
CREATE TEMP TABLE one_events AS SELECT * FROM sqlos.run_system(3);
INSERT INTO checks SELECT 'quantum changes retain current PID with a fresh slice',
  array_agg(p.name ORDER BY e.tick)=ARRAY['loop3','loop1','loop2']
FROM one_events e JOIN pids p ON p.pid=e.pid;

-- Interleaved LOAD must read its own process's memory, including aliased dst/a.
DELETE FROM sqlos.process;
UPDATE sqlos.scheduler SET ticks=0,cursor=0,used=0,quantum=1;
INSERT INTO sqlos.program(name) VALUES ('test_sched_load_a'),('test_sched_load_b');
INSERT INTO sqlos.instruction(program_id,address,opcode,dst,a,b,imm)
SELECT p.id, code.* FROM sqlos.program p CROSS JOIN LATERAL (VALUES
 (0,'LI',0,NULL::integer,NULL::integer,0),
 (1,'LI',1,NULL,NULL,CASE p.name WHEN 'test_sched_load_a' THEN 41 ELSE -7 END),
 (2,'STORE',NULL,0,1,NULL),
 (3,'LOAD',0,0,NULL,NULL),
 (4,'ADD',0,0,1,NULL),
 (5,'HALT',NULL,NULL,NULL,NULL)
) code(address,opcode,dst,a,b,imm) WHERE p.name IN ('test_sched_load_a','test_sched_load_b');
INSERT INTO pids VALUES ('load_a',sqlos.spawn('test_sched_load_a',1));
INSERT INTO pids VALUES ('load_b',sqlos.spawn('test_sched_load_b',1));
SELECT count(*) FROM sqlos.run_system(100);
INSERT INTO checks SELECT 'interleaved LOAD uses private memory and old address register',
 count(*)=2 AND bool_and(r.value=CASE p.command WHEN 'test_sched_load_a' THEN 82 ELSE -14 END)
FROM sqlos.ps p JOIN sqlos.registers r ON r.machine_id=p.pid AND r.register=0;
INSERT INTO checks SELECT 'STORE values do not leak across processes',
 count(*)=2 AND bool_and(m.value=CASE p.command WHEN 'test_sched_load_a' THEN 41 ELSE -7 END)
FROM sqlos.ps p JOIN sqlos.memory m ON m.machine_id=p.pid AND m.address=0;

CREATE FUNCTION pg_temp.scheduler_error(command text, expected_state text)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE command;
  RETURN false;
EXCEPTION WHEN OTHERS THEN
  IF SQLSTATE <> expected_state THEN RAISE; END IF;
  RETURN true;
END;
$$;
INSERT INTO checks VALUES
 ('negative system budget rejected',pg_temp.scheduler_error('SELECT * FROM sqlos.run_system(-1)','23514')),
 ('null system budget rejected',pg_temp.scheduler_error('SELECT * FROM sqlos.run_system(NULL)','23514')),
 ('oversized system budget rejected',pg_temp.scheduler_error('SELECT * FROM sqlos.run_system(10001)','23514')),
 ('zero quantum rejected',pg_temp.scheduler_error('SELECT * FROM sqlos.set_quantum(0)','23514')),
 ('null quantum rejected',pg_temp.scheduler_error('SELECT * FROM sqlos.set_quantum(NULL)','23514')),
 ('oversized quantum rejected',pg_temp.scheduler_error('SELECT * FROM sqlos.set_quantum(1001)','23514')),
 ('failed spawn rejected',pg_temp.scheduler_error('SELECT sqlos.spawn(''absent-program'')','23502'));
INSERT INTO checks SELECT 'failed spawn leaves no partial process', count(*)=2 FROM sqlos.process;
INSERT INTO checks SELECT 'all runtime functions remain SQL', bool_and(l.lanname='sql')
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace JOIN pg_language l ON l.oid=p.prolang
WHERE n.nspname='sqlos';
INSERT INTO checks SELECT 'assertion coverage',count(*)=46 FROM checks;
SELECT count(*) AS scheduler_assertions FROM checks;
ROLLBACK;
