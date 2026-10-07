BEGIN;
SET LOCAL statement_timeout='90s';
SELECT singleton FROM sqlos.scheduler FOR UPDATE;
DELETE FROM sqlos.process;
DELETE FROM sqlos.console_output;
UPDATE sqlos.scheduler SET ticks=0,instructions=0,cursor=0,used=0,quantum=2;
CREATE TEMP TABLE checks(name text PRIMARY KEY,passed boolean NOT NULL CHECK(passed));
CREATE TEMP TABLE ids(pid bigint);
INSERT INTO ids SELECT sqlos.spawn('file_demo',64);
CREATE TEMP TABLE before_fs AS TABLE sqlos.inode;
CREATE TEMP TABLE preview AS SELECT * FROM sqlos.world_frames(500);
INSERT INTO checks SELECT 'preview does not create files',NOT EXISTS(TABLE sqlos.inode EXCEPT TABLE before_fs);
CREATE TEMP TABLE events AS SELECT * FROM sqlos.run_system(90);
INSERT INTO events SELECT * FROM sqlos.run_system(500);
INSERT INTO checks SELECT 'guest creates and writes exact bytes',data=convert_to('hello from SQLCPU'||chr(10),'UTF8') FROM sqlos.fs_tree WHERE path='/tmp/hello';
INSERT INTO checks SELECT 'guest reads file and prints its contents',count(*)=1 AND bool_and(data=convert_to('hello from SQLCPU'||chr(10),'UTF8')) FROM sqlos.console_output;
INSERT INTO checks SELECT 'file demo exits successfully',state='EXITED' AND exit_code=0 AND cycles=117 FROM sqlos.ps;
INSERT INTO checks SELECT 'terminal process releases all descriptors',count(*)=13 AND bool_and(inode IS NULL) FROM sqlos.fd;
INSERT INTO checks SELECT 'split budgets preserve all world rows',NOT EXISTS(
 (SELECT bank,pid,address,value,inode_kind,inode_parent,inode_name,inode_path,inode_data,fd_inode,fd_position,fd_readable,fd_writable
  FROM sqlos.world_frames(0)
 EXCEPT SELECT bank,pid,address,value,inode_kind,inode_parent,inode_name,inode_path,inode_data,fd_inode,fd_position,fd_readable,fd_writable
  FROM preview WHERE tick=(SELECT max(tick) FROM preview))
 UNION ALL
 (SELECT bank,pid,address,value,inode_kind,inode_parent,inode_name,inode_path,inode_data,fd_inode,fd_position,fd_readable,fd_writable
  FROM preview WHERE tick=(SELECT max(tick) FROM preview)
 EXCEPT SELECT bank,pid,address,value,inode_kind,inode_parent,inode_name,inode_path,inode_data,fd_inode,fd_position,fd_readable,fd_writable FROM sqlos.world_frames(0)));

-- Fixtures call real guest TRAP instructions; helpers only prepare debugger state.
INSERT INTO sqlos.program(name) VALUES('test_fs_trap');
INSERT INTO sqlos.instruction(program_id,address,opcode) SELECT id,0,'TRAP' FROM sqlos.program WHERE name='test_fs_trap';
DELETE FROM sqlos.process;
TRUNCATE ids;
INSERT INTO ids SELECT sqlos.spawn('test_fs_trap',256);
CREATE FUNCTION pg_temp.put(at integer,bytes bytea) RETURNS void LANGUAGE SQL AS $$
 UPDATE sqlos.cell SET value=get_byte(bytes,address-at) WHERE machine_id=(SELECT pid FROM ids)
 AND bank='m' AND address>=at AND address<at+octet_length(bytes);
$$;
CREATE FUNCTION pg_temp.call(n integer,a integer,b integer DEFAULT 0,c integer DEFAULT 0) RETURNS integer LANGUAGE SQL AS $$
 UPDATE sqlos.machine SET pc=0 WHERE id=(SELECT pid FROM ids);
 UPDATE sqlos.cell SET value=CASE address WHEN 0 THEN a WHEN 1 THEN b WHEN 2 THEN c ELSE n END
 WHERE machine_id=(SELECT pid FROM ids) AND bank='r' AND address IN(0,1,2,7);
 SELECT count(*) FROM sqlos.run_system(1);
 SELECT value FROM sqlos.registers WHERE machine_id=(SELECT pid FROM ids) AND register=0;
$$;
SELECT pg_temp.put(0,convert_to('/tmp/hello','UTF8'));
INSERT INTO checks VALUES('OPEN lowest free descriptor',pg_temp.call(3,0,10,0)=3);
INSERT INTO checks VALUES('second OPEN has independent offset',pg_temp.call(3,0,10,2)=4);
INSERT INTO checks VALUES('READ advances first descriptor',pg_temp.call(4,3,64,5)=5);
INSERT INTO checks SELECT 'READ copies guest bytes',array_agg(value ORDER BY address)=ARRAY[104,101,108,108,111] FROM sqlos.memory WHERE machine_id=(SELECT pid FROM ids) AND address BETWEEN 64 AND 68;
INSERT INTO checks SELECT 'second descriptor did not advance',position=0 FROM sqlos.fd WHERE pid=(SELECT pid FROM ids) AND fd=4;
INSERT INTO checks VALUES('read-only descriptor rejects WRITE',pg_temp.call(1,3,64,5)=-9);
INSERT INTO checks VALUES('short READ at EOF',pg_temp.call(4,3,64,100)=13);
INSERT INTO checks VALUES('EOF returns zero',pg_temp.call(4,3,64,1)=0);
INSERT INTO checks VALUES('invalid read buffer',pg_temp.call(4,4,256,1)=-14);
INSERT INTO checks VALUES('negative read length',pg_temp.call(4,4,0,-1)=-22);
INSERT INTO checks VALUES('CLOSE succeeds',pg_temp.call(5,3)=0);
INSERT INTO checks VALUES('double close rejects descriptor',pg_temp.call(5,3)=-9);
INSERT INTO checks VALUES('closed descriptor rejects READ',pg_temp.call(4,3,64,1)=-9);
INSERT INTO checks VALUES('OPEN reuses closed descriptor',pg_temp.call(3,0,10,9)=3);
INSERT INTO checks VALUES('write-only descriptor rejects READ',pg_temp.call(4,3,64,1)=-9);
INSERT INTO checks SELECT 'truncate visible to other descriptors',size=0 FROM sqlos.fs_tree WHERE path='/tmp/hello';
SELECT pg_temp.put(64,decode('00ff41','hex'));
INSERT INTO checks VALUES('binary WRITE succeeds',pg_temp.call(1,3,64,3)=3);
INSERT INTO checks SELECT 'binary file bytes preserved',encode(data,'hex')='00ff41' FROM sqlos.fs_tree WHERE path='/tmp/hello';
SELECT pg_temp.put(0,convert_to('/missing/file','UTF8'));
INSERT INTO checks VALUES('missing parent rejected',pg_temp.call(3,0,13,5)=-2);
SELECT pg_temp.put(0,convert_to('/tmp/hello/child','UTF8'));
INSERT INTO checks VALUES('file is not a directory',pg_temp.call(3,0,16,5)=-20);
SELECT pg_temp.put(0,convert_to('/tmp','UTF8'));
INSERT INTO checks VALUES('cannot open directory as file',pg_temp.call(3,0,4,0)=-21);
INSERT INTO checks VALUES('existing directory mkdir rejected',pg_temp.call(6,0,4)=-17);
SELECT pg_temp.put(0,convert_to('/tmp/new','UTF8'));
INSERT INTO checks VALUES('MKDIR creates directory',pg_temp.call(6,0,8)=0);
SELECT pg_temp.put(0,convert_to('/tmp//new/file','UTF8'));
INSERT INTO checks VALUES('nested path and repeated slashes',pg_temp.call(3,0,14,6)=5);
INSERT INTO checks SELECT 'hierarchy has proper parent relation',parent=(SELECT id FROM sqlos.fs_tree WHERE path='/tmp/new') FROM sqlos.fs_tree WHERE path='/tmp/new/file';
SELECT pg_temp.put(0,convert_to('/tmp/../file','UTF8'));
INSERT INTO checks VALUES('dot-dot is explicitly unsupported',pg_temp.call(3,0,12,4)=-22);
INSERT INTO checks VALUES('path buffer bounds validated',pg_temp.call(3,250,10,0)=-14);
SELECT pg_temp.put(0,decode('2fff','hex'));
INSERT INTO checks VALUES('non-ASCII path rejected without SQL exception',pg_temp.call(3,0,2,4)=-22);
SELECT pg_temp.put(0,convert_to('/tmp/hello','UTF8'));
INSERT INTO checks VALUES('invalid open flags rejected',pg_temp.call(3,0,10,3)=-22);
INSERT INTO checks VALUES('read-only truncate rejected',pg_temp.call(3,0,10,8)=-22);
UPDATE sqlos.fd SET position=4096 WHERE pid=(SELECT pid FROM ids) AND fd=3;
INSERT INTO checks VALUES('file size limit is a guest error',pg_temp.call(1,3,64,1)=-27);
UPDATE sqlos.fd SET inode=(SELECT id FROM sqlos.fs_tree WHERE path='/tmp/hello'),readable=true
 WHERE pid=(SELECT pid FROM ids) AND inode IS NULL;
INSERT INTO checks VALUES('descriptor exhaustion is a guest error',pg_temp.call(3,0,10,0)=-24);

-- A single batch creates a file; another guest opens and reads that new content.
DELETE FROM sqlos.process;
DELETE FROM sqlos.console_output;
INSERT INTO sqlos.program(name) VALUES('test_fs_reader');
INSERT INTO sqlos.instruction(program_id,address,opcode) SELECT id,n,'NOP' FROM sqlos.program CROSS JOIN generate_series(0,99) n WHERE name='test_fs_reader';
INSERT INTO sqlos.instruction(program_id,address,opcode,dst,a,imm)
SELECT p.id,100+c.n,c.op,c.dst,c.a,c.imm FROM sqlos.program p CROSS JOIN (VALUES
 (0,'LI',7,NULL::integer,3),(1,'LI',0,NULL,0),(2,'LI',1,NULL,10),(3,'LI',2,NULL,0),(4,'TRAP',NULL,NULL,NULL),
 (5,'LI',7,NULL,4),(6,'LI',1,NULL,32),(7,'LI',2,NULL,18),(8,'TRAP',NULL,NULL,NULL),
 (9,'MOV',2,0,NULL),(10,'LI',0,NULL,1),(11,'LI',7,NULL,1),(12,'TRAP',NULL,NULL,NULL),(13,'HALT',NULL,NULL,NULL)
) c(n,op,dst,a,imm) WHERE p.name='test_fs_reader';
-- Remove the old test file via admin fixtures so neither guest can see it at batch start.
UPDATE sqlos.inode SET kind=NULL,parent=NULL,name=NULL,data='' WHERE name='hello' AND parent=2;
SELECT sqlos.spawn('file_demo',64);
TRUNCATE ids;
INSERT INTO ids SELECT sqlos.spawn('test_fs_reader',64);
SELECT pg_temp.put(0,convert_to('/tmp/hello','UTF8'));
SELECT * FROM sqlos.set_quantum(1);
SAVEPOINT before_batch;
SELECT count(*) FROM sqlos.run_system(500);
INSERT INTO checks SELECT 'both guests see file created within same batch',count(*)=2 AND bool_and(data=convert_to('hello from SQLCPU'||chr(10),'UTF8')) FROM sqlos.console_output;
-- Savepoint rollback also removes this assertion, so repeat its check independently later.
ROLLBACK TO before_batch;
INSERT INTO checks SELECT 'rollback undoes filesystem and output',NOT EXISTS(SELECT FROM sqlos.fs_tree WHERE path='/tmp/hello') AND NOT EXISTS(TABLE sqlos.console_output);
SELECT count(*) FROM sqlos.run_system(500);
INSERT INTO checks SELECT 'cross-process visibility in one batch',count(*)=2 AND bool_and(data=convert_to('hello from SQLCPU'||chr(10),'UTF8')) FROM sqlos.console_output;
INSERT INTO checks SELECT 'runtime remains entirely SQL',bool_and(l.lanname='sql') FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace JOIN pg_language l ON l.oid=p.prolang WHERE n.nspname='sqlos';
SELECT count(*) AS filesystem_assertions FROM checks;
ROLLBACK;
