-- Guest instructions initialize all strings, then create/write/read/print a file.
BEGIN;
INSERT INTO sqlos.program(name) VALUES('file_demo') ON CONFLICT(name) DO NOTHING;
DELETE FROM sqlos.instruction WHERE program_id=(SELECT id FROM sqlos.program WHERE name='file_demo');
INSERT INTO sqlos.instruction(program_id,address,opcode,dst,a,b,imm)
SELECT p.id,(c.n*3+s.n)::integer,s.opcode,s.dst,s.a,s.b,s.imm
FROM sqlos.program p CROSS JOIN (
 SELECT n-1 AS n,ascii(substr('/tmp/hellohello from SQLCPU'||chr(10),n,1)) AS byte
 FROM generate_series(1,28) n
) c CROSS JOIN LATERAL (VALUES(0,'LI',6,NULL::integer,NULL::integer,c.n),
 (1,'LI',5,NULL,NULL,c.byte),(2,'STORE',NULL,6,5,NULL)) s(n,opcode,dst,a,b,imm)
WHERE p.name='file_demo';
INSERT INTO sqlos.instruction(program_id,address,opcode,dst,a,b,imm)
SELECT p.id,84+c.n,c.op,c.dst,c.a,NULL,c.imm FROM sqlos.program p CROSS JOIN (VALUES
 (0,'LI',7,NULL::integer,3), (1,'LI',0,NULL,0), (2,'LI',1,NULL,10), (3,'LI',2,NULL,13), -- create/truncate write
 (4,'TRAP',NULL,NULL,NULL),(5,'MOV',3,0,NULL),
 (6,'LI',7,NULL,1),(7,'LI',1,NULL,10),(8,'LI',2,NULL,18),(9,'TRAP',NULL,NULL,NULL),
 (10,'MOV',0,3,NULL),(11,'LI',7,NULL,5),(12,'TRAP',NULL,NULL,NULL),
 (13,'LI',0,NULL,0),(14,'LI',1,NULL,10),(15,'LI',2,NULL,0),(16,'LI',7,NULL,3),(17,'TRAP',NULL,NULL,NULL),
 (18,'MOV',3,0,NULL),(19,'LI',7,NULL,4),(20,'LI',1,NULL,32),(21,'LI',2,NULL,18),(22,'TRAP',NULL,NULL,NULL),
 (23,'MOV',2,0,NULL),(24,'LI',0,NULL,1),(25,'LI',7,NULL,1),(26,'TRAP',NULL,NULL,NULL),
 (27,'MOV',0,3,NULL),(28,'LI',7,NULL,5),(29,'TRAP',NULL,NULL,NULL),
 (30,'LI',0,NULL,0),(31,'LI',7,NULL,0),(32,'TRAP',NULL,NULL,NULL)
) c(n,op,dst,a,imm) WHERE p.name='file_demo';
COMMIT;
