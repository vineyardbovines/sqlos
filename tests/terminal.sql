BEGIN;
SET LOCAL statement_timeout='90s';
SELECT singleton FROM sqlos.scheduler FOR UPDATE;
DELETE FROM sqlos.process;
DELETE FROM sqlos.console_output;
CREATE TEMP TABLE checks(name text PRIMARY KEY,passed boolean NOT NULL CHECK(passed));
SELECT sqlos.assemble('test_terminal',$asm$
; Labels and preloaded bytes are assembled by SQL.
.text 8 "Hi!"
.word 12 -17
start:
LI R7, 4
LI R0, 0
LI R1, 0
LI R2, 2
TRAP
MOV R3, R0
LI R0, 0
TRAP
MOV R4, R0
HALT
$asm$);
CREATE TEMP TABLE ids AS SELECT sqlos.spawn('test_terminal',16) AS pid;
INSERT INTO checks SELECT 'assembler initializes bytes and words',
 (SELECT array_agg(value ORDER BY address)=ARRAY[72,105,33] FROM sqlos.memory WHERE machine_id=(SELECT pid FROM ids) AND address BETWEEN 8 AND 10)
 AND (SELECT value=-17 FROM sqlos.memory WHERE machine_id=(SELECT pid FROM ids) AND address=12);
SELECT count(*) FROM sqlos.run_system(100);
INSERT INTO checks SELECT 'empty stdin blocks at the TRAP',state='BLOCKED' AND pc=4 AND cycles=5 FROM sqlos.ps;
INSERT INTO checks SELECT 'blocked system consumes no more cycles',NOT EXISTS(SELECT FROM sqlos.run_system(10));
CREATE TEMP TABLE before_clock AS TABLE sqlos.scheduler;
SELECT sqlos.feed_input((SELECT pid FROM ids),decode('0061ff','hex'));
INSERT INTO checks SELECT 'input delivery wakes process without advancing clock',
 (SELECT state='READY' FROM sqlos.ps) AND NOT EXISTS(TABLE sqlos.scheduler EXCEPT TABLE before_clock);
CREATE TEMP TABLE expected AS SELECT * FROM sqlos.kernel_trace(100);
INSERT INTO checks SELECT 'preview leaves input consumption unchanged',input_cursor=0 FROM sqlos.machine WHERE id=(SELECT pid FROM ids);
SELECT count(*) FROM sqlos.run_system(100);
INSERT INTO checks SELECT 'stdin reads available bytes without waiting for full request',
 (SELECT value=2 FROM sqlos.registers WHERE machine_id=(SELECT pid FROM ids) AND register=3)
 AND (SELECT value=1 FROM sqlos.registers WHERE machine_id=(SELECT pid FROM ids) AND register=4);
INSERT INTO checks SELECT 'stdin preserves binary order and short read destination',array_agg(value ORDER BY address)=ARRAY[255,97]
 FROM sqlos.memory WHERE machine_id=(SELECT pid FROM ids) AND address IN(0,1);
INSERT INTO checks SELECT 'input cursor consumes bytes once',input_cursor=(SELECT max(seq) FROM sqlos.terminal_input) FROM sqlos.machine WHERE id=(SELECT pid FROM ids);

CREATE FUNCTION pg_temp.rejected(command text) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN EXECUTE command; RETURN false; EXCEPTION WHEN OTHERS THEN RETURN true; END;
$$;
INSERT INTO checks VALUES
 ('unknown mnemonic rejected',pg_temp.rejected('SELECT sqlos.assemble(''bad1'',''NOPE R0'')')),
 ('extra operands rejected',pg_temp.rejected('SELECT sqlos.assemble(''bad2'',''HALT R0'')')),
 ('undefined label rejected',pg_temp.rejected('SELECT sqlos.assemble(''bad3'',''JMP missing'')')),
 ('bad register rejected',pg_temp.rejected('SELECT sqlos.assemble(''bad4'',''LI R9, 1'')')),
 ('duplicate labels rejected',pg_temp.rejected('SELECT sqlos.assemble(''bad5'',E''x:\nNOP\nx:\nHALT'')')),
 ('overlapping initial data rejected',pg_temp.rejected('SELECT sqlos.assemble(''bad6'',E''.text 0 "ab"\n.word 1 3\nHALT'')')),
 ('small memory rejected',pg_temp.rejected('SELECT sqlos.boot(''test_terminal'',4)'));
INSERT INTO checks SELECT 'invalid assembly is atomic',NOT EXISTS(SELECT FROM sqlos.program WHERE name LIKE 'bad%');

-- Checkpoint is the whole virtual world, including open files and I/O queues.
SELECT sqlos.checkpoint();
UPDATE sqlos.inode SET data=decode('deadbeef','hex') WHERE id=4;
UPDATE sqlos.machine SET pc=99 WHERE id=(SELECT pid FROM ids);
INSERT INTO sqlos.console_output(tick,pid,data) SELECT ticks+1,(SELECT pid FROM ids),decode('ff','hex') FROM sqlos.scheduler;
SELECT sqlos.spawn('test_terminal',16);
SELECT sqlos.restore_checkpoint();
INSERT INTO checks SELECT 'checkpoint restores process membership',count(*)=1 FROM sqlos.process;
INSERT INTO checks SELECT 'checkpoint restores complete machine state',NOT EXISTS(TABLE sqlos.machine EXCEPT TABLE sqlos.saved_machine)
 AND NOT EXISTS(TABLE sqlos.cell EXCEPT TABLE sqlos.saved_cell) AND NOT EXISTS(TABLE sqlos.scheduler EXCEPT TABLE sqlos.saved_scheduler);
INSERT INTO checks SELECT 'checkpoint restores filesystem and descriptors',NOT EXISTS(TABLE sqlos.inode EXCEPT TABLE sqlos.saved_inode)
 AND NOT EXISTS(TABLE sqlos.fd EXCEPT TABLE sqlos.saved_fd);
INSERT INTO checks SELECT 'checkpoint restores input and output',NOT EXISTS(TABLE sqlos.terminal_input EXCEPT TABLE sqlos.saved_input)
 AND NOT EXISTS(TABLE sqlos.console_output EXCEPT TABLE sqlos.saved_output);
SELECT count(*) AS terminal_assertions FROM checks;
ROLLBACK;
