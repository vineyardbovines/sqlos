BEGIN;
SET LOCAL statement_timeout='60s';
SELECT singleton FROM sqlos.scheduler FOR UPDATE;
CREATE TEMP TABLE checks(name text PRIMARY KEY,passed boolean NOT NULL CHECK(passed));
CREATE FUNCTION pg_temp.clear_system() RETURNS void LANGUAGE SQL AS $$
 DELETE FROM sqlos.process;
 DELETE FROM sqlos.console_output;
 UPDATE sqlos.scheduler SET ticks=0,instructions=0,cursor=0,used=0,quantum=3;
$$;
SELECT pg_temp.clear_system();
INSERT INTO sqlos.program(name) VALUES ('test_trap'),('test_nop');
INSERT INTO sqlos.instruction(program_id,address,opcode)
SELECT p.id,c.address,c.opcode FROM sqlos.program p CROSS JOIN (VALUES(0,'TRAP'),(1,'HALT')) c(address,opcode)
WHERE p.name='test_trap';
INSERT INTO sqlos.instruction(program_id,address,opcode)
SELECT p.id,c.address,c.opcode FROM sqlos.program p CROSS JOIN (VALUES(0,'NOP'),(1,'HALT')) c(address,opcode)
WHERE p.name='test_nop';
CREATE TEMP TABLE pids(name text PRIMARY KEY,pid bigint NOT NULL);
INSERT INTO pids VALUES ('bare',sqlos.boot('test_trap',4));
SELECT count(*) FROM sqlos.run((SELECT pid FROM pids WHERE name='bare'),10);
INSERT INTO checks SELECT 'standalone TRAP faults without a kernel',
 status='FAULTED' AND fault='NO_KERNEL' AND pc=0 AND cycles=1
FROM sqlos.machine WHERE id=(SELECT pid FROM pids WHERE name='bare');

-- Exhaustive buffer/error fixtures execute the actual TRAP instruction. Registers
-- and memory are seeded as debugger fixtures; the demo constructs them in guest code.
CREATE TEMP TABLE cases(name text PRIMARY KEY,call integer,fd integer,ptr integer,len integer,word integer,expected integer,bytes text);
INSERT INTO cases VALUES
 ('ascii',1,1,0,2,65,2,'4100'),
 ('binary',1,1,0,2,255,2,'ff00'),
 ('bad_fd',1,2,0,1,65,-9,NULL),
 ('negative_length',1,1,0,-1,65,-22,NULL),
 ('negative_pointer',1,1,-1,1,65,-14,NULL),
 ('overflow_pointer',1,1,2147483647,2147483647,65,-14,NULL),
 ('past_end',1,1,3,2,65,-14,NULL),
 ('invalid_byte',1,1,0,2,256,-22,NULL),
 ('negative_byte',1,1,0,1,-1,-22,NULL),
 ('empty_at_end',1,1,4,0,65,0,NULL),
 ('empty_past_end',1,1,5,0,65,-14,NULL),
 ('last_byte',1,1,3,1,65,1,'00'),
 ('unknown',123,1,0,1,65,-38,NULL),
 ('negative_sleep',2,-1,0,0,65,-22,NULL);
INSERT INTO pids SELECT name,sqlos.spawn('test_trap',4) FROM cases ORDER BY name;
UPDATE sqlos.cell c SET value=CASE c.address WHEN 0 THEN t.fd WHEN 1 THEN t.ptr WHEN 2 THEN t.len WHEN 7 THEN t.call ELSE 0 END
FROM cases t JOIN pids p USING(name) WHERE c.machine_id=p.pid AND c.bank='r';
UPDATE sqlos.cell c SET value=t.word FROM cases t JOIN pids p USING(name)
WHERE c.machine_id=p.pid AND c.bank='m' AND c.address=0;
CREATE TEMP TABLE expected AS SELECT * FROM sqlos.kernel_trace(100);
INSERT INTO checks SELECT 'preview neither prints nor advances time',
 NOT EXISTS(TABLE sqlos.console_output) AND (SELECT ticks=0 AND instructions=0 FROM sqlos.scheduler);
INSERT INTO checks SELECT 'all WRITE and syscall error results match',count(*)=14 AND bool_and(
 e.result=t.expected AND e.next_pc=1 AND e.state='READY' AND encode(e.output,'hex') IS NOT DISTINCT FROM t.bytes)
FROM expected e JOIN pids p USING(pid) JOIN cases t USING(name) WHERE opcode='TRAP';
SELECT count(*) FROM sqlos.run_system(100);
INSERT INTO checks SELECT 'syscall errors leave guests alive to reach HALT',count(*)=14 AND bool_and(state='HALTED' AND cycles=2 AND fault IS NULL) FROM sqlos.ps;
INSERT INTO checks SELECT 'return values are in R0',count(*)=14 AND bool_and(r.value=t.expected)
FROM cases t JOIN pids p USING(name) JOIN sqlos.registers r ON r.machine_id=p.pid AND r.register=0;
INSERT INTO checks SELECT 'only successful nonempty writes emit output',count(*)=3 FROM sqlos.console_output;
INSERT INTO checks SELECT 'output preserves binary data and order', NOT EXISTS(
 (SELECT tick,pid,output FROM expected WHERE output IS NOT NULL EXCEPT SELECT tick,pid,data FROM sqlos.console_output)
 UNION ALL (SELECT tick,pid,data FROM sqlos.console_output EXCEPT SELECT tick,pid,output FROM expected WHERE output IS NOT NULL));
UPDATE sqlos.cell SET value=90 WHERE bank='m';
INSERT INTO checks SELECT 'console retains copied bytes after guest memory changes',bool_and(encode(o.data,'hex')=t.bytes)
FROM sqlos.console_output o JOIN pids p USING(pid) JOIN cases t USING(name);

-- EXIT consumes one instruction and records a signed code; HALT stays distinct.
SELECT pg_temp.clear_system();
INSERT INTO pids VALUES ('exit',sqlos.spawn('test_trap',1)),('halt',sqlos.spawn('test_nop',1));
UPDATE sqlos.cell SET value=-17 WHERE machine_id=(SELECT pid FROM pids WHERE name='exit') AND bank='r' AND address=0;
SELECT count(*) FROM sqlos.run_system(10);
INSERT INTO checks SELECT 'EXIT records status and signed code',state='EXITED' AND exit_code=-17 AND pc=1 AND cycles=1 AND wake_at IS NULL
FROM sqlos.ps WHERE pid=(SELECT pid FROM pids WHERE name='exit');
INSERT INTO checks SELECT 'HALT has no exit code',state='HALTED' AND exit_code IS NULL AND cycles=2
FROM sqlos.ps WHERE pid=(SELECT pid FROM pids WHERE name='halt');
INSERT INTO checks SELECT 'terminal system stops',NOT EXISTS(SELECT FROM sqlos.run_system(100));

-- An all-sleeping system jumps logical time without burning the instruction budget.
SELECT pg_temp.clear_system();
INSERT INTO pids VALUES ('longsleep',sqlos.spawn('test_trap',1));
UPDATE sqlos.cell SET value=CASE address WHEN 0 THEN 1000000 ELSE 2 END
WHERE machine_id=(SELECT pid FROM pids WHERE name='longsleep') AND bank='r' AND address IN(0,7);
SELECT count(*) FROM sqlos.run_system(1);
INSERT INTO checks SELECT 'SLEEP blocks after advancing PC',state='WAITING' AND pc=1 AND cycles=1 AND wake_at=1000001
FROM sqlos.ps;
INSERT INTO checks SELECT 'SLEEP returns zero',value=0 FROM sqlos.registers WHERE machine_id=(SELECT pid FROM pids WHERE name='longsleep') AND register=0;
INSERT INTO checks SELECT 'zero budget does not wake sleepers',NOT EXISTS(SELECT FROM sqlos.run_system(0)) AND (SELECT ticks=1 FROM sqlos.scheduler);
CREATE TEMP TABLE wake_event AS SELECT * FROM sqlos.run_system(1);
INSERT INTO checks SELECT 'idle jump spends only one instruction',tick=1000002 AND opcode='HALT' AND cycles=2 FROM wake_event;
INSERT INTO checks SELECT 'time differs from executed instructions',ticks=1000002 AND instructions=2 FROM sqlos.scheduler;
INSERT INTO checks SELECT 'wakeup clears deadline',state='HALTED' AND wake_at IS NULL FROM sqlos.ps;

-- SLEEP(0) yields immediately; positive sleep gives peers the remaining slice.
SELECT pg_temp.clear_system();
INSERT INTO pids VALUES ('yield',sqlos.spawn('test_trap',1)),('peer',sqlos.spawn('test_nop',1));
UPDATE sqlos.cell SET value=2 WHERE machine_id=(SELECT pid FROM pids WHERE name='yield') AND bank='r' AND address=7;
CREATE TEMP TABLE yields AS SELECT * FROM sqlos.run_system(4);
INSERT INTO checks SELECT 'zero sleep yields unused quantum',array_agg(p.name ORDER BY e.tick)=ARRAY['yield','peer','peer','yield']
FROM yields e JOIN pids p USING(pid);
INSERT INTO checks SELECT 'zero sleep creates no idle gap',ticks=4 AND instructions=4 FROM sqlos.scheduler;

SELECT pg_temp.clear_system();
INSERT INTO pids VALUES ('sleeper',sqlos.spawn('test_trap',1)),('worker',sqlos.spawn('test_nop',1));
UPDATE sqlos.cell SET value=CASE address WHEN 0 THEN 1 ELSE 2 END
WHERE machine_id=(SELECT pid FROM pids WHERE name='sleeper') AND bank='r' AND address IN(0,7);
SELECT count(*) FROM sqlos.run_system(2);
INSERT INTO checks SELECT 'peer instruction wakes due process at completion',state='READY' AND wake_at IS NULL AND cycles=1 FROM sqlos.ps
WHERE pid=(SELECT pid FROM pids WHERE name='sleeper');
CREATE TEMP TABLE remaining AS SELECT * FROM sqlos.run_system(10);
INSERT INTO checks SELECT 'waking process does not preempt current slice',array_agg(p.name ORDER BY e.tick)=ARRAY['worker','sleeper'] FROM remaining e JOIN pids p USING(pid);

-- Equal deadlines use PID round robin; shorter deadlines wake first.
SELECT pg_temp.clear_system();
INSERT INTO pids VALUES ('slow',sqlos.spawn('test_trap',1)),('fast1',sqlos.spawn('test_trap',1)),('fast2',sqlos.spawn('test_trap',1));
UPDATE sqlos.cell c SET value=CASE WHEN address=7 THEN 2 WHEN p.name='slow' THEN 100 WHEN p.name='fast1' THEN 10 ELSE 9 END
FROM pids p WHERE c.machine_id=p.pid AND p.name IN('slow','fast1','fast2') AND c.bank='r' AND c.address IN(0,7);
CREATE TEMP TABLE sleepers AS SELECT * FROM sqlos.run_system(10);
INSERT INTO checks SELECT 'earliest wake and equal deadline PID ordering',array_agg(p.name ORDER BY e.tick)=ARRAY['slow','fast1','fast2','fast1','fast2','slow'] FROM sleepers e JOIN pids p USING(pid);
INSERT INTO checks SELECT 'idle deadlines determine event ticks',array_agg(tick ORDER BY tick)=ARRAY[1,2,3,13,14,102]::bigint[] FROM sleepers;

-- Real guest programs construct and print buffers, loop, sleep, and exit.
SELECT pg_temp.clear_system();
INSERT INTO pids VALUES ('printer_a',sqlos.spawn('printer_a',2)),('printer_b',sqlos.spawn('printer_b',2));
SELECT * FROM sqlos.set_quantum(2);
CREATE TEMP TABLE preview_frames AS SELECT * FROM sqlos.kernel_frames(200);
CREATE TEMP TABLE preview_events AS SELECT * FROM sqlos.system_trace(200);
CREATE TEMP TABLE preview_output AS SELECT ticks AS tick,pid,output AS data FROM preview_frames
 WHERE tick>0 AND pid=executed_pid AND bank='r' AND address=0 AND output IS NOT NULL;
CREATE TEMP TABLE actual AS SELECT * FROM sqlos.run_system(31);
INSERT INTO actual SELECT * FROM sqlos.run_system(1);
INSERT INTO checks SELECT 'both printers are WAITING at batch boundary',count(*)=2 AND bool_and(state='WAITING') FROM sqlos.ps;
INSERT INTO actual SELECT * FROM sqlos.run_system(1);
INSERT INTO actual SELECT * FROM sqlos.run_system(7);
INSERT INTO actual SELECT * FROM sqlos.run_system(200);
INSERT INTO checks SELECT 'split budgets preserve trace including idle jumps',NOT EXISTS(
 (TABLE actual EXCEPT TABLE preview_events) UNION ALL (TABLE preview_events EXCEPT TABLE actual));
INSERT INTO checks SELECT 'split budgets preserve output exactly once',NOT EXISTS(
 (TABLE sqlos.console_output EXCEPT TABLE preview_output) UNION ALL (TABLE preview_output EXCEPT TABLE sqlos.console_output));
INSERT INTO checks SELECT 'both printers exit after 41 instructions',count(*)=2 AND bool_and(state='EXITED' AND exit_code=0 AND cycles=41) FROM sqlos.ps;
INSERT INTO checks SELECT 'each printer emits three independent buffers',count(*)=2 AND bool_and(n=3 AND bytes IN('410a','420a')) FROM
 (SELECT pid,count(*) n,min(encode(data,'hex')) bytes FROM sqlos.console_output GROUP BY pid) grouped;
INSERT INTO checks SELECT 'saved cells match recursive final frame',NOT EXISTS(
 (SELECT c.machine_id,c.bank,c.address,c.value FROM sqlos.cell c JOIN sqlos.process p ON p.pid=c.machine_id
 EXCEPT SELECT pid,bank,address,value FROM preview_frames WHERE tick=(SELECT max(tick) FROM preview_frames))
 UNION ALL (SELECT pid,bank,address,value FROM preview_frames WHERE tick=(SELECT max(tick) FROM preview_frames)
 EXCEPT SELECT c.machine_id,c.bank,c.address,c.value FROM sqlos.cell c JOIN sqlos.process p ON p.pid=c.machine_id));
INSERT INTO checks SELECT 'clock counts all 82 instructions including traps',instructions=82 AND ticks>instructions FROM sqlos.scheduler;

-- Rollback includes console inserts and waiting/exited contexts, not just CPU cells.
INSERT INTO pids VALUES ('rollback_printer',sqlos.spawn('printer_a',2));
CREATE TEMP TABLE before_clock AS TABLE sqlos.scheduler;
CREATE TEMP TABLE before_machine AS TABLE sqlos.machine;
CREATE TEMP TABLE before_cells AS TABLE sqlos.cell;
CREATE TEMP TABLE before_output AS TABLE sqlos.console_output;
SAVEPOINT batch;
SELECT count(*) FROM sqlos.run_system(200);
ROLLBACK TO batch;
INSERT INTO checks SELECT 'rollback restores entire machine and console',
 NOT EXISTS(TABLE sqlos.scheduler EXCEPT TABLE before_clock)
 AND NOT EXISTS(TABLE sqlos.machine EXCEPT TABLE before_machine)
 AND NOT EXISTS(TABLE sqlos.cell EXCEPT TABLE before_cells)
 AND NOT EXISTS(TABLE sqlos.console_output EXCEPT TABLE before_output);
INSERT INTO checks SELECT 'all runtime functions are still SQL',bool_and(l.lanname='sql')
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace JOIN pg_language l ON l.oid=p.prolang WHERE n.nspname='sqlos';
CREATE FUNCTION pg_temp.kernel_constraint(command text) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
 EXECUTE command;
 RETURN false;
EXCEPTION WHEN check_violation THEN RETURN true;
END;
$$;
INSERT INTO checks VALUES
 ('TRAP rejects extraneous operands',pg_temp.kernel_constraint(
   'UPDATE sqlos.instruction SET dst=0 WHERE opcode=''TRAP''')),
 ('WAITING requires a deadline',pg_temp.kernel_constraint(
   'UPDATE sqlos.machine SET status=''WAITING'' WHERE status=''READY''')),
 ('READY forbids a deadline',pg_temp.kernel_constraint(
   'UPDATE sqlos.machine SET wake_at=10 WHERE status=''READY''')),
 ('EXITED requires an exit code',pg_temp.kernel_constraint(
   'UPDATE sqlos.machine SET exit_code=NULL WHERE status=''EXITED''')),
 ('READY forbids an exit code',pg_temp.kernel_constraint(
   'UPDATE sqlos.machine SET exit_code=0 WHERE status=''READY'''));
INSERT INTO checks SELECT 'assertion coverage',count(*)=37 FROM checks;
SELECT count(*) AS kernel_assertions FROM checks;
ROLLBACK;
