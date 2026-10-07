-- General guest programming and terminal I/O prerequisites (no game logic).
BEGIN;
CREATE DOMAIN sqlos.required AS boolean CHECK(VALUE IS TRUE);
CREATE TABLE sqlos.program_data (
 program_id bigint NOT NULL REFERENCES sqlos.program(id),
 address integer NOT NULL CHECK(address BETWEEN 0 AND 4095),
 value integer NOT NULL,
 PRIMARY KEY(program_id,address)
);
CREATE FUNCTION sqlos.source_lines(source text)
RETURNS TABLE(line bigint,body text,tokens text[],label text,address integer,is_data boolean)
LANGUAGE SQL IMMUTABLE AS $$
 WITH lines AS (
 SELECT n,trim(t) AS body FROM regexp_split_to_table(source,E'\n') WITH ORDINALITY s(t,n)
 WHERE trim(t)<>'' AND left(trim(t),1)<>';' 
 ), classified AS (
 SELECT *,body ~ '^[A-Za-z_][A-Za-z_0-9]*:$' AS is_label,left(body,1)='.' AS is_data FROM lines
 )
 SELECT n,body,regexp_split_to_array(replace(body,',',' '),'\s+'),
 CASE WHEN is_label THEN left(body,length(body)-1) END,
 (count(*) FILTER(WHERE NOT is_label AND NOT is_data) OVER(ORDER BY n)
   -CASE WHEN NOT is_label AND NOT is_data THEN 1 ELSE 0 END)::integer,is_data
 FROM classified;
$$;
CREATE FUNCTION sqlos.assemble(program_name text,source text) RETURNS bigint LANGUAGE SQL VOLATILE AS $$
 -- Validation statements deliberately evaluate a CHECK domain, so malformed
 -- source cannot silently disappear through a filtering predicate.
 SELECT (count(*)>0)::sqlos.required FROM sqlos.source_lines($2) WHERE label IS NULL AND NOT is_data;
 SELECT (count(*)=count(DISTINCT label))::sqlos.required FROM sqlos.source_lines($2) WHERE label IS NOT NULL;
 SELECT bool_and(CASE WHEN label IS NOT NULL THEN true
   WHEN is_data THEN body ~ '^\.text\s+[0-9]+\s+".*"$' OR body ~ '^\.word\s+[0-9]+\s+-?[0-9]+$'
   ELSE cardinality(tokens)=CASE upper(tokens[1])
     WHEN 'LI' THEN 3 WHEN 'MOV' THEN 3 WHEN 'LOAD' THEN 3 WHEN 'STORE' THEN 3
     WHEN 'ADD' THEN 4 WHEN 'SUB' THEN 4 WHEN 'MUL' THEN 4 WHEN 'DIV' THEN 4 WHEN 'MOD' THEN 4
     WHEN 'JMP' THEN 2 WHEN 'JZ' THEN 3 WHEN 'JNZ' THEN 3 WHEN 'JLT' THEN 4
     WHEN 'NOP' THEN 1 WHEN 'HALT' THEN 1 WHEN 'TRAP' THEN 1 ELSE -1 END END)::sqlos.required
 FROM sqlos.source_lines($2);
 WITH lines AS MATERIALIZED (SELECT * FROM sqlos.source_lines($2)),
 p AS (INSERT INTO sqlos.program(name) VALUES($1) RETURNING id),
 code AS (
 INSERT INTO sqlos.instruction(program_id,address,opcode,dst,a,b,imm,target)
 SELECT p.id,l.address,op,
 CASE WHEN op IN('LI','MOV','LOAD','ADD','SUB','MUL','DIV','MOD') THEN substring(upper(t[2]) FROM '^R([0-7])$')::integer END,
 CASE WHEN op IN('MOV','LOAD','ADD','SUB','MUL','DIV','MOD') THEN substring(upper(t[3]) FROM '^R([0-7])$')::integer
      WHEN op IN('STORE','JZ','JNZ','JLT') THEN substring(upper(t[2]) FROM '^R([0-7])$')::integer END,
 CASE WHEN op IN('ADD','SUB','MUL','DIV','MOD') THEN substring(upper(t[4]) FROM '^R([0-7])$')::integer
      WHEN op IN('STORE','JLT') THEN substring(upper(t[3]) FROM '^R([0-7])$')::integer END,
 CASE WHEN op='LI' THEN t[3]::integer END,
 CASE WHEN op IN('JMP','JZ','JNZ','JLT') THEN CASE WHEN t[cardinality(t)] ~ '^[0-9]+$' THEN t[cardinality(t)]::integer
      ELSE (SELECT address FROM lines WHERE label=t[cardinality(t)]) END END
 FROM lines l CROSS JOIN p CROSS JOIN LATERAL (SELECT upper(tokens[1]) AS op,tokens AS t) parsed
 WHERE l.label IS NULL AND NOT l.is_data RETURNING program_id
 ), initial_data AS (
 INSERT INTO sqlos.program_data(program_id,address,value)
 SELECT p.id,(tokens[2])::integer, tokens[3]::integer FROM lines CROSS JOIN p WHERE tokens[1]='.word'
 UNION ALL
 SELECT p.id,(tokens[2])::integer+b,get_byte(bytes,b)
 FROM lines CROSS JOIN p CROSS JOIN LATERAL (
   SELECT convert_to((substring(body FROM '^\.text\s+[0-9]+\s+(".*")$')::jsonb #>> '{}'),'UTF8') AS bytes
 ) text_bytes CROSS JOIN LATERAL generate_series(0,octet_length(bytes)-1) b
 WHERE tokens[1]='.text' RETURNING program_id
 ) SELECT id FROM p;
$$;
CREATE OR REPLACE FUNCTION sqlos.boot(program_name text,words sqlos.memory_size DEFAULT 256)
RETURNS bigint LANGUAGE SQL VOLATILE AS $$
 SELECT (coalesce(max(d.address),-1)<$2)::sqlos.required FROM sqlos.program_data d
 JOIN sqlos.program p ON p.id=d.program_id WHERE p.name=$1;
 WITH m AS (
   INSERT INTO sqlos.machine(program_id,memory_words)
   VALUES((SELECT id FROM sqlos.program WHERE name=$1),$2) RETURNING id,program_id,memory_words
 ), cells AS (
   INSERT INTO sqlos.cell(machine_id,bank,address,value)
   SELECT id,'r',r,0 FROM m CROSS JOIN generate_series(0,7) r
   UNION ALL
   SELECT m.id,'m',a,coalesce(d.value,0) FROM m CROSS JOIN LATERAL generate_series(0,m.memory_words-1) a
   LEFT JOIN sqlos.program_data d ON d.program_id=m.program_id AND d.address=a RETURNING machine_id
 ) SELECT id FROM m;
$$;

ALTER TABLE sqlos.machine DROP CONSTRAINT machine_status_check;
ALTER TABLE sqlos.machine ADD CONSTRAINT machine_status_check CHECK(status IN('READY','WAITING','BLOCKED','EXITED','HALTED','FAULTED'));
ALTER TABLE sqlos.machine ADD COLUMN input_cursor bigint NOT NULL DEFAULT 0 CHECK(input_cursor>=0);
CREATE TABLE sqlos.terminal_input (
 seq bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 pid bigint NOT NULL REFERENCES sqlos.process(pid) ON DELETE CASCADE,
 byte integer NOT NULL CHECK(byte BETWEEN 0 AND 255)
);
CREATE INDEX terminal_input_by_process ON sqlos.terminal_input(pid,seq);
CREATE FUNCTION sqlos.feed_input(target_pid bigint,bytes bytea) RETURNS bigint LANGUAGE SQL VOLATILE AS $$
 SELECT singleton FROM sqlos.scheduler FOR UPDATE;
 WITH added AS (
 INSERT INTO sqlos.terminal_input(pid,byte)
 SELECT $1,get_byte($2,n) FROM generate_series(0,octet_length($2)-1) n
 WHERE EXISTS(SELECT FROM sqlos.ps WHERE pid=$1 AND state IN('READY','WAITING','BLOCKED')) ORDER BY n
 RETURNING seq
 ), wake AS (
 UPDATE sqlos.machine SET status='READY' WHERE id=$1 AND status='BLOCKED' AND EXISTS(SELECT FROM added) RETURNING id
 ) SELECT count(*) FROM added;
$$;
CREATE FUNCTION sqlos.input_effect(target_pid bigint,call integer,fd integer,addr integer,len integer,words integer,cursor bigint)
RETURNS TABLE(result integer,blocked boolean,next_cursor bigint,data bytea)
LANGUAGE SQL STABLE AS $$
 WITH bytes AS MATERIALIZED (
 SELECT seq,byte FROM sqlos.terminal_input WHERE pid=target_pid AND seq>cursor AND call=4 AND fd=0
   AND len>=0 AND addr>=0 AND addr::bigint+len<=words ORDER BY seq LIMIT greatest(least(len,words),0)
 ), buffer AS (
 SELECT count(*)::integer AS n,coalesce(max(seq),cursor) AS last,
   decode(coalesce(string_agg(lpad(to_hex(byte),2,'0'),'' ORDER BY seq),''),'hex') AS data FROM bytes
 ) SELECT CASE WHEN len<0 THEN -22 WHEN addr<0 OR addr::bigint+len>words THEN -14 ELSE n END,
   call=4 AND fd=0 AND len>0 AND addr>=0 AND addr::bigint+len<=words AND n=0,last,data FROM buffer;
$$;

ALTER FUNCTION sqlos.world_frames(sqlos.cycle_budget) RENAME TO world_frames_v04;
CREATE FUNCTION sqlos.world_frames(budget sqlos.cycle_budget)
RETURNS TABLE (
 tick integer,ticks bigint,cursor bigint,used integer,quantum integer,
 pid bigint,program_id bigint,memory_words integer,pc integer,cycles bigint,status text,fault text,
 bank text,address integer,value integer,
 executed_pid bigint,executed_pc integer,executed_opcode text,
 instructions bigint,wake_at bigint,exit_code integer,syscall integer,syscall_result integer,output bytea,
 inode_kind text,inode_parent integer,inode_name text,inode_path text,inode_data bytea,
 fd_inode integer,fd_position integer,fd_readable boolean,fd_writable boolean,input_cursor bigint
) LANGUAGE SQL STABLE AS $$
 WITH RECURSIVE seed AS (
   SELECT p.pid,m.program_id,m.memory_words::integer,m.pc,m.cycles,m.status,m.fault,
     c.bank,c.address,c.value,m.wake_at,m.exit_code,
     NULL::text AS inode_kind,NULL::integer AS inode_parent,NULL::text AS inode_name,
     NULL::text AS inode_path,NULL::bytea AS inode_data,
     NULL::integer AS fd_inode,NULL::integer AS fd_position,NULL::boolean AS fd_readable,NULL::boolean AS fd_writable,m.input_cursor
   FROM sqlos.process p JOIN sqlos.machine m ON m.id=p.pid JOIN sqlos.cell c ON c.machine_id=p.pid
   UNION ALL
   SELECT p.pid,m.program_id,m.memory_words::integer,m.pc,m.cycles,m.status,m.fault,
     'd',f.fd,0,m.wake_at,m.exit_code,NULL,NULL,NULL,NULL,NULL,f.inode,f.position,f.readable,f.writable,m.input_cursor
   FROM sqlos.process p JOIN sqlos.machine m ON m.id=p.pid JOIN sqlos.fd f ON f.pid=p.pid
   UNION ALL
   SELECT 0::bigint,0::bigint,0,0,0::bigint,'SYSTEM',NULL,
     'i',i.id,0,NULL::bigint,NULL,i.kind,i.parent,i.name,t.path,i.data,NULL,NULL,NULL,NULL,0::bigint
   FROM sqlos.inode i LEFT JOIN sqlos.fs_tree t ON t.id=i.id
 ), frames AS (
   SELECT 0 AS tick,k.ticks,k.cursor,k.used,k.quantum::integer,
     s.pid,s.program_id,s.memory_words,s.pc,s.cycles,s.status,s.fault,s.bank,s.address,s.value,
     NULL::bigint AS executed_pid,NULL::integer AS executed_pc,NULL::text AS executed_opcode,
     k.instructions,s.wake_at,s.exit_code,NULL::integer AS syscall,NULL::integer AS syscall_result,NULL::bytea AS output,
     s.inode_kind,s.inode_parent,s.inode_name,s.inode_path,s.inode_data,
     s.fd_inode,s.fd_position,s.fd_readable,s.fd_writable,s.input_cursor
   FROM seed s CROSS JOIN sqlos.scheduler k
   UNION ALL
   SELECT s.tick+1,s.dispatch_time+1,s.chosen,
     CASE WHEN s.opcode='TRAP' AND s.r7=2 AND ke.result=0 THEN s.quantum
       WHEN s.chosen=s.cursor AND s.used<s.quantum THEN s.used+1 ELSE 1 END,
     s.quantum,s.pid,s.program_id,s.memory_words,
     CASE WHEN s.pid=s.chosen THEN e.next_pc ELSE s.pc END,
     s.cycles+CASE WHEN s.pid=s.chosen THEN 1 ELSE 0 END,
     CASE WHEN s.pid=s.chosen THEN e.next_status
       WHEN s.status='WAITING' AND s.wake_at<=s.dispatch_time+1 THEN 'READY' ELSE s.status END,
     CASE WHEN s.pid=s.chosen THEN e.reason ELSE s.fault END,
     s.bank,s.address,
     CASE WHEN s.pid<>s.chosen OR e.reason IS NOT NULL THEN s.value
       WHEN s.opcode='TRAP' AND s.bank='r' AND s.address=0 THEN e.result
       WHEN s.opcode='TRAP' AND s.r7=4 AND s.bank='m'
         AND s.address>=s.r1 AND s.address::bigint<s.r1::bigint+e.result
         THEN get_byte(e.read_data,s.address-s.r1)
       WHEN s.bank='r' AND s.address=s.dst THEN ce.result
       WHEN s.opcode='STORE' AND s.bank='m' AND s.address=s.av THEN s.bv
       ELSE s.value END,
     s.chosen,CASE WHEN s.pid=s.chosen THEN s.pc END,CASE WHEN s.pid=s.chosen THEN s.opcode END,
     s.instructions+1,
     CASE WHEN s.pid=s.chosen THEN CASE WHEN s.opcode='TRAP' THEN ke.wake_at END
       WHEN s.status='WAITING' AND s.wake_at<=s.dispatch_time+1 THEN NULL ELSE s.wake_at END,
     CASE WHEN s.pid=s.chosen THEN CASE WHEN s.opcode='TRAP' THEN ke.exit_code END ELSE s.exit_code END,
     CASE WHEN s.pid=s.chosen AND s.opcode='TRAP' THEN s.r7 END,
     CASE WHEN s.pid=s.chosen AND s.opcode='TRAP' THEN e.result END,
     CASE WHEN s.pid=s.chosen AND s.opcode='TRAP' AND s.r7=1 AND s.r0=1 THEN ke.output END,
     CASE WHEN n.allocate THEN CASE WHEN fe.action='mkdir' THEN 'dir' ELSE 'file' END ELSE s.inode_kind END,
     CASE WHEN n.allocate THEN s.parent_id ELSE s.inode_parent END,
     CASE WHEN n.allocate THEN s.path_name ELSE s.inode_name END,
     CASE WHEN n.allocate THEN s.path_target ELSE s.inode_path END,
     CASE WHEN n.allocate OR (s.bank='i' AND s.address=s.target_id AND fe.action='open' AND (s.r2 & 8)<>0) THEN ''::bytea
       WHEN s.bank='i' AND s.address=s.opened_inode AND fe.action='write' THEN fe.new_data ELSE s.inode_data END,
     CASE WHEN n.release THEN NULL WHEN n.open THEN coalesce(s.target_id,s.free_inode) ELSE s.fd_inode END,
     CASE WHEN n.release OR n.open THEN 0
       WHEN s.bank='d' AND s.pid=s.chosen AND s.address=s.r0 AND fe.action IN('read','write')
         THEN s.fd_position+fe.result ELSE s.fd_position END,
     CASE WHEN n.release THEN false WHEN n.open THEN (s.r2 & 3) IN(0,2) ELSE s.fd_readable END,
     CASE WHEN n.release THEN false WHEN n.open THEN (s.r2 & 3) IN(1,2) ELSE s.fd_writable END,
     CASE WHEN s.pid=s.chosen AND s.opcode='TRAP' AND s.r7=4 AND s.r0=0 THEN ie.next_cursor ELSE s.input_cursor END
   FROM (
     SELECT facts.*,
       first_value(inode_data) OVER (ORDER BY (bank='i' AND address=coalesce(opened_inode,0)) DESC) AS contents
     FROM (
       SELECT paths.*,
         max(address) FILTER(WHERE bank='i' AND inode_path=path_target) OVER() AS target_id,
         max(inode_kind) FILTER(WHERE bank='i' AND inode_path=path_target) OVER() AS target_kind,
         max(address) FILTER(WHERE bank='i' AND inode_path=path_parent) OVER() AS parent_id,
         max(inode_kind) FILTER(WHERE bank='i' AND inode_path=path_parent) OVER() AS parent_kind,
         count(*) FILTER(WHERE bank='i' AND inode_kind='dir' AND inode_path=ANY(path_ancestors)) OVER()
           =cardinality(path_ancestors) AS ancestors_ok,
         coalesce(bool_or(inode_kind='file') FILTER(WHERE bank='i' AND inode_path=ANY(path_ancestors)) OVER(),false) AS ancestor_file,
         min(address) FILTER(WHERE bank='i' AND inode_kind IS NULL) OVER() AS free_inode,
         min(address) FILTER(WHERE bank='d' AND pid=chosen AND fd_inode IS NULL) OVER() AS free_fd,
         max(fd_inode) FILTER(WHERE bank='d' AND pid=chosen AND address=r0) OVER() AS opened_inode,
         max(fd_position) FILTER(WHERE bank='d' AND pid=chosen AND address=r0) OVER() AS opened_pos,
         bool_or(fd_readable) FILTER(WHERE bank='d' AND pid=chosen AND address=r0) OVER() AS can_read,
         bool_or(fd_writable) FILTER(WHERE bank='d' AND pid=chosen AND address=r0) OVER() AS can_write
       FROM (
         SELECT buffers.*,p.path AS path_target,p.parent AS path_parent,p.name AS path_name,
           p.ancestors AS path_ancestors,p.valid AS path_valid,p.has_trailing AS path_trailing
         FROM (
           SELECT operands.*,
             max(value) FILTER(WHERE bank='m' AND pid=chosen AND address=av) OVER() AS loaded,
             coalesce(bool_and(value BETWEEN 0 AND 255) FILTER(WHERE bank='m' AND pid=chosen
               AND address>=r1 AND address::bigint<r1::bigint+r2) OVER(),true) AS valid_bytes,
             decode(coalesce(string_agg(CASE WHEN value BETWEEN 0 AND 255 THEN lpad(to_hex(value),2,'0') ELSE '00' END,'')
               FILTER(WHERE opcode='TRAP' AND r7=1 AND bank='m' AND pid=chosen
                 AND address>=r1 AND address::bigint<r1::bigint+r2)
               OVER(ORDER BY pid,bank,address ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING),''),'hex') AS payload,
             coalesce(bool_and(value BETWEEN 32 AND 126) FILTER(WHERE bank='m' AND pid=chosen
               AND address>=r0 AND address::bigint<r0::bigint+r1) OVER(),true) AS path_bytes_valid,
             coalesce(string_agg(CASE WHEN value BETWEEN 32 AND 126 THEN chr(value) ELSE '?' END,'')
               FILTER(WHERE opcode='TRAP' AND r7 IN(3,6) AND bank='m' AND pid=chosen
                 AND address>=r0 AND address::bigint<r0::bigint+r1)
               OVER(ORDER BY pid,bank,address ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING),'') AS path_text
           FROM (
             SELECT dispatch.*,i.opcode,i.dst,i.imm,i.target,
               max(value) FILTER(WHERE bank='r' AND pid=chosen AND dispatch.address=i.a) OVER() AS av,
               max(value) FILTER(WHERE bank='r' AND pid=chosen AND dispatch.address=i.b) OVER() AS bv
             FROM (
               SELECT picked.*,
                 max(pc) FILTER(WHERE pid=chosen) OVER() AS chosen_pc,
                 max(program_id) FILTER(WHERE pid=chosen) OVER() AS chosen_program,
                 max(memory_words) FILTER(WHERE pid=chosen) OVER() AS chosen_words,
                 max(input_cursor) FILTER(WHERE pid=chosen) OVER() AS chosen_input_cursor,
                 max(value) FILTER(WHERE bank='r' AND pid=chosen AND address=0) OVER() AS r0,
                 max(value) FILTER(WHERE bank='r' AND pid=chosen AND address=1) OVER() AS r1,
                 max(value) FILTER(WHERE bank='r' AND pid=chosen AND address=2) OVER() AS r2,
                 max(value) FILTER(WHERE bank='r' AND pid=chosen AND address=7) OVER() AS r7
               FROM (
                 SELECT timed.*,coalesce(
                   max(pid) FILTER(WHERE (status='READY' OR (status='WAITING' AND wake_at<=dispatch_time)) AND pid=cursor AND used<quantum) OVER(),
                   min(pid) FILTER(WHERE (status='READY' OR (status='WAITING' AND wake_at<=dispatch_time)) AND pid>cursor) OVER(),
                   min(pid) FILTER(WHERE status='READY' OR (status='WAITING' AND wake_at<=dispatch_time)) OVER()
                 ) AS chosen
                 FROM (
                   SELECT r.*,CASE WHEN bool_or(status='READY' OR (status='WAITING' AND wake_at<=ticks)) OVER() THEN ticks
                     ELSE greatest(ticks,min(wake_at) FILTER(WHERE status='WAITING') OVER()) END AS dispatch_time
                   FROM frames r WHERE r.tick<$1
                 ) timed
               ) picked WHERE chosen IS NOT NULL
             ) dispatch
             LEFT JOIN sqlos.instruction i ON i.program_id=chosen_program AND i.address=chosen_pc
           ) operands
         ) buffers
         LEFT JOIN LATERAL (SELECT * FROM sqlos.path_info(path_text)
           WHERE opcode='TRAP' AND r7 IN(3,6) OFFSET 0) p ON true
       ) paths
     ) facts
   ) s
   CROSS JOIN LATERAL sqlos.cpu_effect(s.chosen_pc,s.chosen_words,s.opcode,s.imm,s.target,s.av,s.bv,s.loaded) ce
   CROSS JOIN LATERAL sqlos.kernel_effect(s.r7,s.r0,s.r1,s.r2,s.chosen_words,s.dispatch_time+1,s.payload,s.valid_bytes) ke
   CROSS JOIN LATERAL sqlos.fs_effect(
     CASE WHEN s.opcode='TRAP' AND (s.r7<>1 OR s.r0<>1) THEN s.r7 END,
     s.r0,s.r1,s.r2,s.chosen_words,s.payload,s.valid_bytes,s.path_bytes_valid,s.path_valid,s.path_trailing,
     s.target_id,s.target_kind,s.parent_id,s.parent_kind,s.ancestors_ok,s.ancestor_file,
     s.free_inode,s.free_fd,s.opened_inode,s.opened_pos,s.can_read,s.can_write,s.contents
   ) fe
   LEFT JOIN LATERAL (SELECT * FROM sqlos.input_effect(s.chosen,s.r7,s.r0,s.r1,s.r2,s.chosen_words,s.chosen_input_cursor)
     WHERE s.opcode='TRAP' AND s.r7=4 AND s.r0=0 OFFSET 0) ie ON true
   CROSS JOIN LATERAL (SELECT
     CASE WHEN s.opcode='TRAP' THEN s.chosen_pc+CASE WHEN s.r7=4 AND s.r0=0 AND ie.blocked THEN 0 ELSE 1 END ELSE ce.next_pc END AS next_pc,
     CASE WHEN s.opcode='TRAP' THEN CASE WHEN s.r7=4 AND s.r0=0 AND ie.blocked THEN 'BLOCKED' ELSE ke.state END ELSE ce.next_status END AS next_status,
     CASE WHEN s.opcode='TRAP' THEN NULL::text ELSE ce.reason END AS reason,
     CASE WHEN s.r7=4 AND s.r0=0 THEN ie.result WHEN s.r7 IN(3,4,5,6) OR (s.r7=1 AND s.r0<>1) THEN fe.result ELSE ke.result END AS result,
     CASE WHEN s.r7=4 AND s.r0=0 THEN ie.data ELSE fe.read_data END AS read_data
   ) e
   CROSS JOIN LATERAL (SELECT
     s.bank='i' AND s.address=s.free_inode AND fe.action IN('create','mkdir') AS allocate,
     s.bank='d' AND s.pid=s.chosen AND s.address=s.free_fd AND fe.action IN('create','open') AS open,
     s.bank='d' AND s.pid=s.chosen AND (e.next_status IN('HALTED','FAULTED','EXITED')
       OR (fe.action='close' AND s.address=s.r0)) AS release
   ) n
 )
 SELECT * FROM frames;
$$;

-- Existing inspection APIs keep their column shapes and expose CPU cells only.
CREATE OR REPLACE FUNCTION sqlos.kernel_frames(budget sqlos.cycle_budget)
RETURNS TABLE (
 tick integer,ticks bigint,cursor bigint,used integer,quantum integer,
 pid bigint,program_id bigint,memory_words integer,pc integer,cycles bigint,status text,fault text,
 bank text,address integer,value integer,executed_pid bigint,executed_pc integer,executed_opcode text,
 instructions bigint,wake_at bigint,exit_code integer,syscall integer,syscall_result integer,output bytea
) LANGUAGE SQL STABLE AS $$
 SELECT tick,ticks,cursor,used,quantum,pid,program_id,memory_words,pc,cycles,status,fault,
   bank,address,value,executed_pid,executed_pc,executed_opcode,instructions,wake_at,exit_code,syscall,syscall_result,output
 FROM sqlos.world_frames($1) WHERE bank IN('r','m');
$$;

CREATE OR REPLACE FUNCTION sqlos.run_system(budget sqlos.cycle_budget DEFAULT 1000)
RETURNS TABLE(tick bigint,pid bigint,pc integer,opcode text,next_pc integer,state text,cycles bigint)
LANGUAGE SQL VOLATILE AS $$
 SELECT singleton FROM sqlos.scheduler FOR UPDATE;
 WITH execution AS MATERIALIZED (SELECT * FROM sqlos.world_frames($1)),
 final_frame AS MATERIALIZED (SELECT * FROM execution WHERE tick=(SELECT max(tick) FROM execution)),
 saved_cells AS (
   UPDATE sqlos.cell c SET value=f.value FROM final_frame f
   WHERE f.bank IN('r','m') AND c.machine_id=f.pid AND c.bank=f.bank AND c.address=f.address
     AND c.value IS DISTINCT FROM f.value RETURNING c.machine_id
 ), saved_contexts AS (
   UPDATE sqlos.machine m SET pc=f.pc,cycles=f.cycles,status=f.status,fault=f.fault,wake_at=f.wake_at,exit_code=f.exit_code,input_cursor=f.input_cursor
   FROM final_frame f WHERE m.id=f.pid AND f.bank='r' AND f.address=0 RETURNING m.id
 ), saved_scheduler AS (
   UPDATE sqlos.scheduler k SET ticks=f.ticks,cursor=f.cursor,used=f.used,instructions=f.instructions
   FROM (SELECT ticks,cursor,used,instructions FROM final_frame LIMIT 1) f RETURNING k.singleton
 ), saved_inodes AS (
   UPDATE sqlos.inode i SET kind=f.inode_kind,parent=f.inode_parent,name=f.inode_name,data=f.inode_data
   FROM final_frame f WHERE f.bank='i' AND i.id=f.address
     AND (i.kind,i.parent,i.name,i.data) IS DISTINCT FROM (f.inode_kind,f.inode_parent,f.inode_name,f.inode_data)
   RETURNING i.id
 ), saved_descriptors AS (
   UPDATE sqlos.fd d SET inode=f.fd_inode,position=f.fd_position,readable=f.fd_readable,writable=f.fd_writable
   FROM final_frame f WHERE f.bank='d' AND d.pid=f.pid AND d.fd=f.address
     AND (d.inode,d.position,d.readable,d.writable) IS DISTINCT FROM (f.fd_inode,f.fd_position,f.fd_readable,f.fd_writable)
   RETURNING d.pid
 ), saved_output AS (
   INSERT INTO sqlos.console_output(tick,pid,data) SELECT ticks,pid,output FROM execution
   WHERE tick>0 AND pid=executed_pid AND bank='r' AND address=0 AND output IS NOT NULL RETURNING tick
 )
 SELECT ticks,pid,executed_pc,executed_opcode,pc,status,cycles
 FROM execution WHERE tick>0 AND pid=executed_pid AND bank='r' AND address=0 ORDER BY ticks;
$$;

DROP FUNCTION sqlos.world_frames_v04(sqlos.cycle_budget);
COMMIT;
