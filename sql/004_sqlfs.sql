-- v0.4: relational filesystem and process-local file descriptors. Apply once.
BEGIN;
-- Fixed slots let the recursive working relation retain its row identities.
-- A NULL kind denotes a free inode. Root is permanent; no hard links/rename yet.
CREATE TABLE sqlos.inode (
 id integer PRIMARY KEY CHECK(id BETWEEN 1 AND 64),
 kind text CHECK(kind IN('file','dir')),
 parent integer REFERENCES sqlos.inode(id),
 name text,
 data bytea NOT NULL DEFAULT '' CHECK(octet_length(data)<=4096),
 UNIQUE(parent,name),
 CHECK (CASE WHEN kind IS NULL THEN parent IS NULL AND name IS NULL AND data=''::bytea
   WHEN id=1 THEN kind='dir' AND parent IS NULL AND name=''
   ELSE parent IS NOT NULL AND parent<>id AND name IS NOT NULL AND length(name) BETWEEN 1 AND 63
     AND name NOT IN('.','..') AND position('/' IN name)=0 END),
 CHECK(kind='file' OR data=''::bytea)
);
INSERT INTO sqlos.inode(id) SELECT generate_series(1,64);
UPDATE sqlos.inode SET kind='dir',name='' WHERE id=1;
UPDATE sqlos.inode SET kind='dir',parent=1,name=CASE id WHEN 2 THEN 'tmp' ELSE 'etc' END WHERE id IN(2,3);
UPDATE sqlos.inode SET kind='file',parent=3,name='motd',data=convert_to('Welcome to SQLOS.'||chr(10),'UTF8') WHERE id=4;

CREATE VIEW sqlos.fs_tree AS
WITH RECURSIVE tree AS (
 SELECT id,parent,name,kind,data,'/'::text AS path FROM sqlos.inode WHERE id=1 AND kind='dir'
 UNION ALL
 SELECT i.id,i.parent,i.name,i.kind,i.data,
   CASE WHEN p.path='/' THEN '/' ELSE p.path||'/' END||i.name
 FROM tree p JOIN sqlos.inode i ON i.parent=p.id WHERE i.kind IS NOT NULL
)
SELECT id,parent,name,kind,path,octet_length(data) AS size,data FROM tree;

CREATE TABLE sqlos.fd (
 pid bigint NOT NULL REFERENCES sqlos.process(pid) ON DELETE CASCADE,
 fd integer NOT NULL CHECK(fd BETWEEN 3 AND 15),
 inode integer REFERENCES sqlos.inode(id),
 position integer NOT NULL DEFAULT 0 CHECK(position BETWEEN 0 AND 4096),
 readable boolean NOT NULL DEFAULT false,
 writable boolean NOT NULL DEFAULT false,
 PRIMARY KEY(pid,fd),
 CHECK(CASE WHEN inode IS NULL THEN position=0 AND NOT readable AND NOT writable
            ELSE readable OR writable END)
);
INSERT INTO sqlos.fd(pid,fd) SELECT pid,generate_series(3,15) FROM sqlos.process;
CREATE OR REPLACE FUNCTION sqlos.spawn(program_name text, words sqlos.memory_size DEFAULT 256)
RETURNS bigint LANGUAGE SQL VOLATILE AS $$
 SELECT singleton FROM sqlos.scheduler FOR UPDATE;
 WITH p AS (INSERT INTO sqlos.process(pid) VALUES(sqlos.boot($1,$2)) RETURNING pid),
 descriptors AS (INSERT INTO sqlos.fd(pid,fd) SELECT pid,generate_series(3,15) FROM p RETURNING pid)
 SELECT pid FROM p;
$$;

-- Path recursion constructs the prefixes to validate against the current frame.
-- Only the path string is tokenized: inode/descriptor state stays in rows.
-- Absolute ASCII paths; repeated slashes allowed; dot/dot-dot deliberately absent.
CREATE FUNCTION sqlos.path_info(input text)
RETURNS TABLE(path text,parent text,name text,ancestors text[],valid boolean,has_trailing boolean)
LANGUAGE SQL IMMUTABLE PARALLEL SAFE AS $$
 WITH RECURSIVE parts AS (
   SELECT array(SELECT p FROM regexp_split_to_table(input,'/+') p WHERE p<>'') AS a
 ), walk AS (
   SELECT 0 AS depth,'/'::text AS path FROM parts
   UNION ALL
   SELECT depth+1,CASE WHEN depth=0 THEN '/' ELSE path||'/' END||a[depth+1]
   FROM walk CROSS JOIN parts WHERE depth<cardinality(a)
 )
 SELECT (SELECT w.path FROM walk w ORDER BY depth DESC LIMIT 1),
        (SELECT w.path FROM walk w WHERE depth=greatest(cardinality(a)-1,0)),
        coalesce(a[cardinality(a)],''),
        array(SELECT w.path FROM walk w WHERE depth<cardinality(a) ORDER BY depth),
        left(input,1)='/' AND length(input)<=255 AND input !~ '[^ -~]'
          AND NOT EXISTS(SELECT FROM unnest(a) p WHERE length(p)>63 OR p IN('.','..')),
        right(input,1)='/'
 FROM parts;
$$;

-- Pure syscall decision/effect, using operands and filesystem facts from the
-- recursive frame. No function here reads or mutates persistent FS state.
CREATE FUNCTION sqlos.fs_effect(
 call integer,arg0 integer,arg1 integer,arg2 integer,words integer,
 payload bytea,valid_bytes boolean,path_bytes_valid boolean,path_valid boolean,has_trailing boolean,
 target integer,target_kind text,parent integer,parent_kind text,ancestors_ok boolean,ancestor_file boolean,
 free_inode integer,free_fd integer,opened_inode integer,pos integer,can_read boolean,can_write boolean,contents bytea
) RETURNS TABLE(result integer,action text,read_data bytea,new_data bytea)
LANGUAGE SQL IMMUTABLE PARALLEL SAFE AS $$
 WITH decision AS (
 SELECT CASE
 WHEN call IN(3,6) THEN CASE
   WHEN arg1<0 THEN -22
   WHEN arg0<0 OR arg0::bigint+arg1>words THEN -14
   WHEN NOT path_bytes_valid OR NOT path_valid THEN -22
   WHEN call=3 AND ((arg2 & ~15)<>0 OR (arg2 & 3)=3 OR ((arg2 & 8)<>0 AND (arg2 & 3)=0)) THEN -22
   WHEN ancestor_file THEN -20
   WHEN NOT ancestors_ok OR parent IS NULL OR parent_kind<>'dir' THEN -2
   WHEN call=6 AND target IS NOT NULL THEN -17
   WHEN call=3 AND target_kind='dir' THEN -21
   WHEN call=3 AND has_trailing THEN CASE WHEN target IS NULL THEN -2 ELSE -20 END
   WHEN call=3 AND target IS NULL AND (arg2 & 4)=0 THEN -2
   WHEN call=3 AND free_fd IS NULL THEN -24
   WHEN target IS NULL AND free_inode IS NULL THEN -28
   ELSE NULL::integer END
 WHEN call IN(1,4) THEN CASE
   WHEN opened_inode IS NULL OR (call=1 AND NOT can_write) OR (call=4 AND NOT can_read) THEN -9
   WHEN arg2<0 THEN -22
   WHEN arg1<0 OR arg1::bigint+arg2>words THEN -14
   WHEN call=1 AND NOT valid_bytes THEN -22
   WHEN call=1 AND arg2>0 AND pos::bigint+arg2>4096 THEN -27
   ELSE NULL::integer END
 WHEN call=5 THEN CASE WHEN opened_inode IS NULL THEN -9 ELSE NULL::integer END
 ELSE -38 END AS error
 ), outcome AS (
 SELECT coalesce(error,CASE call
   WHEN 1 THEN arg2 WHEN 3 THEN free_fd
   WHEN 4 THEN least(arg2,greatest(octet_length(contents)-pos,0))
   ELSE 0 END) AS result,
 CASE WHEN error IS NULL THEN CASE call
   WHEN 1 THEN CASE WHEN arg2>0 THEN 'write' END
   WHEN 3 THEN CASE WHEN target IS NULL THEN 'create' ELSE 'open' END
   WHEN 4 THEN 'read' WHEN 5 THEN 'close' WHEN 6 THEN 'mkdir' END END AS action
 FROM decision
 )
 SELECT result,action,
   CASE WHEN action='read' THEN substring(contents FROM pos+1 FOR result) END,
   CASE WHEN action='write' THEN substring(contents FROM 1 FOR pos)
     ||decode(repeat('00',greatest(pos-octet_length(contents),0)),'hex')
     ||payload||substring(contents FROM pos+arg2+1) END
 FROM outcome;
$$;

-- bank r/m = CPU cells; i = global inode slot (pid 0); d = descriptor slot.
-- Each recursive iteration carries the whole relational world, including free
-- slots. Creating/closing a resource changes a slot's fields, not query shape.
CREATE FUNCTION sqlos.world_frames(budget sqlos.cycle_budget)
RETURNS TABLE (
 tick integer,ticks bigint,cursor bigint,used integer,quantum integer,
 pid bigint,program_id bigint,memory_words integer,pc integer,cycles bigint,status text,fault text,
 bank text,address integer,value integer,
 executed_pid bigint,executed_pc integer,executed_opcode text,
 instructions bigint,wake_at bigint,exit_code integer,syscall integer,syscall_result integer,output bytea,
 inode_kind text,inode_parent integer,inode_name text,inode_path text,inode_data bytea,
 fd_inode integer,fd_position integer,fd_readable boolean,fd_writable boolean
) LANGUAGE SQL STABLE AS $$
 WITH RECURSIVE seed AS (
   SELECT p.pid,m.program_id,m.memory_words::integer,m.pc,m.cycles,m.status,m.fault,
     c.bank,c.address,c.value,m.wake_at,m.exit_code,
     NULL::text AS inode_kind,NULL::integer AS inode_parent,NULL::text AS inode_name,
     NULL::text AS inode_path,NULL::bytea AS inode_data,
     NULL::integer AS fd_inode,NULL::integer AS fd_position,NULL::boolean AS fd_readable,NULL::boolean AS fd_writable
   FROM sqlos.process p JOIN sqlos.machine m ON m.id=p.pid JOIN sqlos.cell c ON c.machine_id=p.pid
   UNION ALL
   SELECT p.pid,m.program_id,m.memory_words::integer,m.pc,m.cycles,m.status,m.fault,
     'd',f.fd,0,m.wake_at,m.exit_code,NULL,NULL,NULL,NULL,NULL,f.inode,f.position,f.readable,f.writable
   FROM sqlos.process p JOIN sqlos.machine m ON m.id=p.pid JOIN sqlos.fd f ON f.pid=p.pid
   UNION ALL
   SELECT 0::bigint,0::bigint,0,0,0::bigint,'SYSTEM',NULL,
     'i',i.id,0,NULL::bigint,NULL,i.kind,i.parent,i.name,t.path,i.data,NULL,NULL,NULL,NULL
   FROM sqlos.inode i LEFT JOIN sqlos.fs_tree t ON t.id=i.id
 ), frames AS (
   SELECT 0 AS tick,k.ticks,k.cursor,k.used,k.quantum::integer,
     s.pid,s.program_id,s.memory_words,s.pc,s.cycles,s.status,s.fault,s.bank,s.address,s.value,
     NULL::bigint AS executed_pid,NULL::integer AS executed_pc,NULL::text AS executed_opcode,
     k.instructions,s.wake_at,s.exit_code,NULL::integer AS syscall,NULL::integer AS syscall_result,NULL::bytea AS output,
     s.inode_kind,s.inode_parent,s.inode_name,s.inode_path,s.inode_data,
     s.fd_inode,s.fd_position,s.fd_readable,s.fd_writable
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
       WHEN s.opcode='TRAP' AND fe.action='read' AND s.bank='m'
         AND s.address>=s.r1 AND s.address::bigint<s.r1::bigint+fe.result
         THEN get_byte(fe.read_data,s.address-s.r1)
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
     CASE WHEN n.release THEN false WHEN n.open THEN (s.r2 & 3) IN(1,2) ELSE s.fd_writable END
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
         CROSS JOIN LATERAL sqlos.path_info(path_text) p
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
   CROSS JOIN LATERAL (SELECT
     CASE WHEN s.opcode='TRAP' THEN s.chosen_pc+1 ELSE ce.next_pc END AS next_pc,
     CASE WHEN s.opcode='TRAP' THEN ke.state ELSE ce.next_status END AS next_status,
     CASE WHEN s.opcode='TRAP' THEN NULL::text ELSE ce.reason END AS reason,
     CASE WHEN s.r7 IN(3,4,5,6) OR (s.r7=1 AND s.r0<>1) THEN fe.result ELSE ke.result END AS result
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
   UPDATE sqlos.machine m SET pc=f.pc,cycles=f.cycles,status=f.status,fault=f.fault,wake_at=f.wake_at,exit_code=f.exit_code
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
COMMIT;
