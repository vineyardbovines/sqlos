-- Two guest programs construct their own buffers, then WRITE/SLEEP three times.
-- The only host involvement is loading these instruction rows.
BEGIN;
INSERT INTO sqlos.program(name) VALUES ('printer_a'),('printer_b') ON CONFLICT(name) DO NOTHING;
DELETE FROM sqlos.instruction WHERE program_id IN
  (SELECT id FROM sqlos.program WHERE name IN ('printer_a','printer_b'));
INSERT INTO sqlos.instruction(program_id,address,opcode,dst,a,b,imm,target)
SELECT p.id, code.* FROM sqlos.program p CROSS JOIN LATERAL (VALUES
 (0, 'LI',    6, NULL::integer,NULL::integer,0, NULL::integer),
 (1, 'LI',    0, NULL,NULL,CASE p.name WHEN 'printer_a' THEN 65 ELSE 66 END,NULL),
 (2, 'STORE', NULL,6,0,NULL,NULL),
 (3, 'LI',    6, NULL,NULL,1,NULL),
 (4, 'LI',    0, NULL,NULL,10,NULL),
 (5, 'STORE', NULL,6,0,NULL,NULL),
 (6, 'LI',    3, NULL,NULL,3,NULL), -- repetitions
 (7, 'LI',    4, NULL,NULL,1,NULL),
 (8, 'LI',    7, NULL,NULL,1,NULL), -- WRITE(1,0,2)
 (9, 'LI',    0, NULL,NULL,1,NULL),
 (10,'LI',    1, NULL,NULL,0,NULL),
 (11,'LI',    2, NULL,NULL,2,NULL),
 (12,'TRAP', NULL,NULL,NULL,NULL,NULL),
 (13,'LI',    7, NULL,NULL,2,NULL), -- SLEEP(period)
 (14,'LI',    0, NULL,NULL,CASE p.name WHEN 'printer_a' THEN 20 ELSE 45 END,NULL),
 (15,'TRAP', NULL,NULL,NULL,NULL,NULL),
 (16,'SUB',   3,3,4,NULL,NULL),
 (17,'JNZ', NULL,3,NULL,NULL,8),
 (18,'LI',    7,NULL,NULL,0,NULL), -- EXIT(0)
 (19,'LI',    0,NULL,NULL,0,NULL),
 (20,'TRAP', NULL,NULL,NULL,NULL,NULL)
) code(address,opcode,dst,a,b,imm,target)
WHERE p.name IN ('printer_a','printer_b');
COMMIT;
