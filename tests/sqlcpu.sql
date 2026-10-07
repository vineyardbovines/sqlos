-- Same suite runs through psql or PGlite. Everything is rolled back.
-- CHECK failures show the named failing assertion and abort the test runner.
BEGIN;
SET LOCAL statement_timeout = '60s';
CREATE TEMP TABLE assertions (
  name text PRIMARY KEY,
  passed boolean NOT NULL CHECK (passed)
);
CREATE TEMP TABLE machines (name text PRIMARY KEY, id bigint NOT NULL);
INSERT INTO machines VALUES ('fib', sqlos.boot('fibonacci', 16));

INSERT INTO assertions
SELECT 'boot zeroes every cell', count(*) = 24 AND bool_and(value = 0)
FROM sqlos.cell WHERE machine_id = (SELECT id FROM machines WHERE name = 'fib');

-- Trace must compute, but may not mutate the persisted machine or cells.
CREATE TEMP TABLE fib_trace AS
SELECT * FROM sqlos.trace((SELECT id FROM machines WHERE name = 'fib'), 100);
INSERT INTO assertions
SELECT 'trace halts after exactly 90 instructions',
  max(tick) = 90 AND count(*) = 91 * 24 FROM fib_trace;
INSERT INTO assertions
SELECT 'trace leaves storage untouched', m.cycles = 0 AND m.pc = 0 AND m.status = 'READY'
  AND NOT EXISTS (SELECT FROM sqlos.cell WHERE machine_id = m.id AND value <> 0)
FROM sqlos.machine m WHERE id = (SELECT id FROM machines WHERE name = 'fib');

SELECT * FROM sqlos.run((SELECT id FROM machines WHERE name = 'fib'), 0);
INSERT INTO assertions
SELECT 'zero budget is a no-op', cycles = 0 AND pc = 0 AND status = 'READY'
FROM sqlos.machine WHERE id = (SELECT id FROM machines WHERE name = 'fib');

SELECT * FROM sqlos.run((SELECT id FROM machines WHERE name = 'fib'), 17);
INSERT INTO assertions
SELECT 'bounded execution yields READY', cycles = 17 AND status = 'READY'
FROM sqlos.machine WHERE id = (SELECT id FROM machines WHERE name = 'fib');
SELECT * FROM sqlos.run((SELECT id FROM machines WHERE name = 'fib'), 73);
INSERT INTO assertions
SELECT 'HALT at exact budget boundary', pc = 12 AND cycles = 90 AND status = 'HALTED' AND fault IS NULL
FROM sqlos.machine WHERE id = (SELECT id FROM machines WHERE name = 'fib');
INSERT INTO assertions
SELECT 'Fibonacci stored by guest STORE instructions',
  array_agg(value ORDER BY address) = ARRAY[0,1,1,2,3,5,8,13,21,34,55,89]
FROM sqlos.memory WHERE machine_id = (SELECT id FROM machines WHERE name = 'fib') AND address < 12;
INSERT INTO assertions
SELECT 'chunked run equals one uninterrupted trace', NOT EXISTS (
  (SELECT bank, address, value FROM sqlos.cell WHERE machine_id = (SELECT id FROM machines WHERE name = 'fib')
   EXCEPT SELECT bank, address, value FROM fib_trace WHERE tick = 90)
  UNION ALL
  (SELECT bank, address, value FROM fib_trace WHERE tick = 90
   EXCEPT SELECT bank, address, value FROM sqlos.cell WHERE machine_id = (SELECT id FROM machines WHERE name = 'fib'))
);
SELECT * FROM sqlos.run((SELECT id FROM machines WHERE name = 'fib'), 100);
INSERT INTO assertions
SELECT 'HALTED machine does not execute again', cycles = 90 AND status = 'HALTED'
FROM sqlos.machine WHERE id = (SELECT id FROM machines WHERE name = 'fib');

-- Each case is a real four-instruction program, not a call to an ALU helper.
CREATE TEMP TABLE arithmetic_cases (name text, opcode text, x integer, y integer, expected integer);
INSERT INTO arithmetic_cases VALUES
 ('add', 'ADD', 10, 20, 30),
 ('add_wrap', 'ADD', 2147483647, 1, -2147483648),
 ('sub', 'SUB', 5, 12, -7),
 ('sub_wrap', 'SUB', -2147483648, 1, 2147483647),
 ('multiply', 'MUL', -3, 7, -21),
 ('mul_wrap', 'MUL', 65536, 65536, 0),
 ('mul_extreme', 'MUL', -2147483648, -2147483648, 0),
 ('div', 'DIV', 20, 3, 6),
 ('div_signed', 'DIV', -7, 3, -2),
 ('div_negative_divisor', 'DIV', 7, -3, -2),
 ('div_wrap', 'DIV', -2147483648, -1, -2147483648),
 ('mod', 'MOD', 20, 3, 2),
 ('mod_signed', 'MOD', -7, 3, -1),
 ('mod_negative_divisor', 'MOD', 7, -3, 1),
 ('mod_extreme', 'MOD', -2147483648, -1, 0);
INSERT INTO sqlos.program(name) SELECT 'test_' || name FROM arithmetic_cases;
INSERT INTO sqlos.instruction(program_id,address,opcode,dst,a,b,imm)
SELECT p.id, i.address, i.opcode, i.dst, i.a, i.b, i.imm
FROM arithmetic_cases c JOIN sqlos.program p ON p.name = 'test_' || c.name
CROSS JOIN LATERAL (VALUES
  (0, 'LI', 0, NULL::integer, NULL::integer, c.x),
  (1, 'LI', 1, NULL, NULL, c.y),
  (2, c.opcode, 2, 0, 1, NULL),
  (3, 'HALT', NULL, NULL, NULL, NULL)
) i(address,opcode,dst,a,b,imm);
INSERT INTO machines SELECT name, sqlos.boot('test_' || name, 1) FROM arithmetic_cases;
SELECT r.* FROM machines m JOIN arithmetic_cases c USING (name)
CROSS JOIN LATERAL sqlos.run(m.id, 10) r;
INSERT INTO assertions
SELECT 'arithmetic: ' || c.name, r.value = c.expected AND vm.cycles = 4 AND vm.status = 'HALTED'
FROM arithmetic_cases c JOIN machines m USING (name)
JOIN sqlos.registers r ON r.machine_id = m.id AND r.register = 2
JOIN sqlos.machine vm ON vm.id = m.id;

INSERT INTO sqlos.program(name) VALUES ('test_control');
INSERT INTO sqlos.instruction(program_id,address,opcode,dst,a,b,imm,target)
SELECT p.id, code.* FROM sqlos.program p CROSS JOIN (VALUES
 (0,'LI',0,NULL,NULL,0,NULL),
 (1,'JNZ',NULL,0,NULL,NULL,30),
 (2,'JZ',NULL,0,NULL,NULL,4),
 (3,'HALT',NULL,NULL,NULL,NULL,NULL),
 (4,'LI',1,NULL,NULL,-2,NULL),
 (5,'LI',2,NULL,NULL,3,NULL),
 (6,'JLT',NULL,1,2,NULL,8),
 (7,'HALT',NULL,NULL,NULL,NULL,NULL),
 (8,'JLT',NULL,2,1,NULL,30),
 (9,'JZ',NULL,2,NULL,NULL,30),
 (10,'JNZ',NULL,2,NULL,NULL,12),
 (11,'HALT',NULL,NULL,NULL,NULL,NULL),
 (12,'JMP',NULL,NULL,NULL,NULL,14),
 (13,'HALT',NULL,NULL,NULL,NULL,NULL),
 (14,'LI',3,NULL,NULL,7,NULL),
 (15,'STORE',NULL,3,1,NULL,NULL),
 (16,'LOAD',3,3,NULL,NULL,NULL),
 (17,'MOV',4,3,NULL,NULL,NULL),
 (18,'ADD',4,4,4,NULL,NULL),
 (19,'NOP',NULL,NULL,NULL,NULL,NULL),
 (20,'HALT',NULL,NULL,NULL,NULL,NULL),
 (30,'LI',7,NULL,NULL,-1,NULL),
 (31,'HALT',NULL,NULL,NULL,NULL,NULL)
) code(address,opcode,dst,a,b,imm,target) WHERE p.name = 'test_control';
INSERT INTO machines VALUES ('control',sqlos.boot('test_control',8));
SELECT * FROM sqlos.run((SELECT id FROM machines WHERE name='control'),100);
INSERT INTO assertions
SELECT 'branches taken and untaken, JMP and NOP', pc = 20 AND cycles = 17 AND status = 'HALTED'
FROM sqlos.machine WHERE id = (SELECT id FROM machines WHERE name='control');
INSERT INTO assertions
SELECT 'LOAD, MOV and aliased register operands',
  array_agg(value ORDER BY register) = ARRAY[0,-2,3,-2,-4,0,0,0]
FROM sqlos.registers WHERE machine_id = (SELECT id FROM machines WHERE name='control');
INSERT INTO assertions
SELECT 'STORE at last allocated word', value = -2
FROM sqlos.memory WHERE machine_id = (SELECT id FROM machines WHERE name='control') AND address = 7;

-- Faults preserve cells and PC, consume one cycle, and are terminal.
CREATE TEMP TABLE fault_cases (name text, opcode text, operand integer, expected text);
INSERT INTO fault_cases VALUES
 ('negative_load','LOAD',-1,'MEMORY_BOUNDS'),
 ('high_load','LOAD',8,'MEMORY_BOUNDS'),
 ('negative_store','STORE',-1,'MEMORY_BOUNDS'),
 ('high_store','STORE',8,'MEMORY_BOUNDS'),
 ('zero_div','DIV',3,'DIVISION_BY_ZERO'),
 ('zero_mod','MOD',3,'DIVISION_BY_ZERO');
INSERT INTO sqlos.program(name) SELECT 'test_' || name FROM fault_cases;
INSERT INTO sqlos.instruction(program_id,address,opcode,dst,a,b,imm)
SELECT p.id, i.* FROM fault_cases c JOIN sqlos.program p ON p.name = 'test_' || c.name
CROSS JOIN LATERAL (VALUES
 (0,'LI',0,NULL::integer,NULL::integer,c.operand),
 (1,c.opcode,CASE WHEN c.opcode='STORE' THEN NULL ELSE 2 END,0,
  CASE WHEN c.opcode='LOAD' THEN NULL ELSE 1 END,NULL)
) i(address,opcode,dst,a,b,imm);
INSERT INTO machines SELECT name,sqlos.boot('test_' || name,8) FROM fault_cases;
SELECT r.* FROM machines m JOIN fault_cases c USING(name) CROSS JOIN LATERAL sqlos.run(m.id,1) r;
CREATE TEMP TABLE before_fault AS
SELECT c.* FROM sqlos.cell c JOIN machines m ON m.id=c.machine_id JOIN fault_cases f USING(name);
SELECT r.* FROM machines m JOIN fault_cases c USING(name) CROSS JOIN LATERAL sqlos.run(m.id,10) r;
INSERT INTO assertions
SELECT 'fault: ' || f.name, vm.fault=f.expected AND vm.status='FAULTED' AND vm.pc=1 AND vm.cycles=2
FROM fault_cases f JOIN machines m USING(name) JOIN sqlos.machine vm ON vm.id=m.id;
INSERT INTO assertions
SELECT 'faults have no partial cell writes', NOT EXISTS (
 SELECT FROM before_fault b JOIN sqlos.cell c USING(machine_id,bank,address) WHERE b.value<>c.value
);
SELECT r.* FROM machines m JOIN fault_cases c USING(name) CROSS JOIN LATERAL sqlos.run(m.id,10) r;
INSERT INTO assertions
SELECT 'faulted machines stay stopped', bool_and(vm.cycles=2)
FROM machines m JOIN fault_cases c USING(name) JOIN sqlos.machine vm ON vm.id=m.id;

INSERT INTO sqlos.program(name) VALUES ('test_empty'),('test_fallthrough'),('test_jump_hole'),('test_loop');
INSERT INTO sqlos.instruction(program_id,address,opcode,target)
SELECT id,0,CASE WHEN name='test_fallthrough' THEN 'NOP' ELSE 'JMP' END,
 CASE name WHEN 'test_jump_hole' THEN 65535 WHEN 'test_loop' THEN 0 END
FROM sqlos.program WHERE name IN ('test_fallthrough','test_jump_hole','test_loop');
INSERT INTO machines SELECT name,sqlos.boot(name,1) FROM sqlos.program
WHERE name IN ('test_empty','test_fallthrough','test_jump_hole','test_loop');
SELECT r.* FROM machines m CROSS JOIN LATERAL sqlos.run(m.id,10) r
WHERE m.name IN ('test_empty','test_fallthrough','test_jump_hole','test_loop');
INSERT INTO assertions
SELECT 'invalid PC: ' || m.name, vm.status='FAULTED' AND vm.fault='INVALID_PC'
 AND vm.cycles=CASE m.name WHEN 'test_empty' THEN 1 ELSE 2 END
 AND vm.pc=CASE m.name WHEN 'test_empty' THEN 0 WHEN 'test_jump_hole' THEN 65535 ELSE 1 END
FROM machines m JOIN sqlos.machine vm ON vm.id=m.id
WHERE m.name IN ('test_empty','test_fallthrough','test_jump_hole');
INSERT INTO assertions
SELECT 'infinite loop is bounded', status='READY' AND cycles=10 AND pc=0
FROM sqlos.machine WHERE id=(SELECT id FROM machines WHERE name='test_loop');

-- Transaction rollback is a machine-state rollback, including RAM.
INSERT INTO machines VALUES ('rollback',sqlos.boot('fibonacci',16));
SAVEPOINT before_run;
SELECT * FROM sqlos.run((SELECT id FROM machines WHERE name='rollback'),100);
ROLLBACK TO before_run;
INSERT INTO assertions
SELECT 'rollback restores control and memory', vm.pc=0 AND vm.cycles=0 AND vm.status='READY'
 AND NOT EXISTS (SELECT FROM sqlos.cell WHERE machine_id=vm.id AND value<>0)
FROM sqlos.machine vm WHERE id=(SELECT id FROM machines WHERE name='rollback');
INSERT INTO assertions
SELECT 'machines are isolated', cycles=90 AND status='HALTED'
FROM sqlos.machine WHERE id=(SELECT id FROM machines WHERE name='fib');
INSERT INTO assertions
SELECT 'unknown machine returns no rows', NOT EXISTS(SELECT FROM sqlos.run(-1,10));

-- Procedural code is ONLY a test helper for catching expected SQL exceptions.
-- No installed runtime function uses PL/pgSQL.
CREATE FUNCTION pg_temp.expect_error(command text, expected_state text)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE command;
  RETURN false;
EXCEPTION WHEN OTHERS THEN
  IF SQLSTATE <> expected_state THEN RAISE; END IF;
  RETURN true;
END;
$$;
INSERT INTO assertions VALUES
 ('reject negative budget',pg_temp.expect_error('SELECT * FROM sqlos.run(-1,-1)','23514')),
 ('reject excessive budget',pg_temp.expect_error('SELECT * FROM sqlos.run(-1,10001)','23514')),
 ('reject null budget',pg_temp.expect_error('SELECT * FROM sqlos.run(-1,NULL)','23514')),
 ('reject zero memory',pg_temp.expect_error('SELECT sqlos.boot(''fibonacci'',0)','23514')),
 ('reject oversized memory',pg_temp.expect_error('SELECT sqlos.boot(''fibonacci'',4097)','23514')),
 ('reject null memory',pg_temp.expect_error('SELECT sqlos.boot(''fibonacci'',NULL)','23514')),
 ('reject unknown program',pg_temp.expect_error('SELECT sqlos.boot(''does-not-exist'')','23502'));
INSERT INTO assertions
SELECT 'reject malformed instruction: ' || label, pg_temp.expect_error(
 'INSERT INTO sqlos.instruction(program_id,address,opcode,dst,a,b,imm,target) VALUES (' ||
 (SELECT id FROM sqlos.program WHERE name='test_empty') || ',0,' || args || ')','23514')
FROM (VALUES
 ('unknown opcode','''WAT'',NULL,NULL,NULL,NULL,NULL'),
 ('missing operand','''ADD'',0,1,NULL,NULL,NULL'),
 ('extra operand','''HALT'',NULL,NULL,NULL,1,NULL'),
 ('register index','''LI'',8,NULL,NULL,1,NULL'),
 ('negative target','''JMP'',NULL,NULL,NULL,NULL,-1'),
 ('missing immediate','''LI'',0,NULL,NULL,NULL,NULL')
) c(label,args);
INSERT INTO assertions
SELECT 'all installed functions are SQL', bool_and(l.lanname='sql')
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace JOIN pg_language l ON l.oid=p.prolang
WHERE n.nspname='sqlos';

-- A missing fixture/join must not silently reduce the number of test cases.
INSERT INTO assertions SELECT 'assertion coverage', count(*)=56 FROM assertions;
SELECT count(*) AS passed_assertions FROM assertions;
ROLLBACK;
