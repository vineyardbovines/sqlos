-- Materialize one relational frame per recursive iteration, then derive the
-- selected instruction's effects ONCE. CPU cells, FS and descriptors stay rows.
BEGIN;
CREATE OR REPLACE FUNCTION sqlos.world_frames(budget sqlos.cycle_budget)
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
   SELECT * FROM (
     -- Exactly one recursive reference; this iteration-local CTE can be joined
     -- repeatedly without repeating either recursion or the instruction effect.
     WITH current_frame AS MATERIALIZED (
       SELECT * FROM frames WHERE tick<$1
     ), clock AS MATERIALIZED (
       SELECT tick,ticks,cursor,used,quantum FROM current_frame LIMIT 1
     ), processes AS MATERIALIZED (
       SELECT * FROM current_frame WHERE bank='r' AND address=0
     ), timing AS MATERIALIZED (
       SELECT k.*,CASE WHEN EXISTS(SELECT FROM processes WHERE status='READY'
         OR (status='WAITING' AND wake_at<=k.ticks)) THEN k.ticks
         ELSE greatest(k.ticks,(SELECT min(wake_at) FROM processes WHERE status='WAITING')) END AS dispatch_time
       FROM clock k
     ), chosen AS MATERIALIZED (
       SELECT p.pid AS chosen,p.pc AS chosen_pc,p.program_id AS chosen_program,
         p.memory_words AS chosen_words,p.input_cursor AS chosen_input_cursor,t.dispatch_time
       FROM timing t CROSS JOIN LATERAL (
         SELECT * FROM processes WHERE status='READY' OR (status='WAITING' AND wake_at<=t.dispatch_time)
         ORDER BY CASE WHEN pid=t.cursor AND t.used<t.quantum THEN 0 WHEN pid>t.cursor THEN 1 ELSE 2 END,pid LIMIT 1
       ) p
     ), dispatch AS MATERIALIZED (
       SELECT c.*,i.opcode,i.dst,i.imm,i.target,r.*,
         CASE WHEN i.opcode='LOAD' THEN (SELECT value FROM current_frame
           WHERE pid=c.chosen AND bank='m' AND address=r.av) END AS loaded
       FROM chosen c LEFT JOIN sqlos.instruction i ON i.program_id=c.chosen_program AND i.address=c.chosen_pc
       CROSS JOIN LATERAL (
         SELECT max(value) FILTER(WHERE address=i.a) AS av,max(value) FILTER(WHERE address=i.b) AS bv,
           max(value) FILTER(WHERE address=0) AS r0,max(value) FILTER(WHERE address=1) AS r1,
           max(value) FILTER(WHERE address=2) AS r2,max(value) FILTER(WHERE address=7) AS r7
         FROM current_frame WHERE bank='r' AND pid=c.chosen
       ) r
     ), cpu AS MATERIALIZED (
       SELECT ce.* FROM dispatch d CROSS JOIN LATERAL sqlos.cpu_effect(
         d.chosen_pc,d.chosen_words,d.opcode,d.imm,d.target,d.av,d.bv,d.loaded) ce
       WHERE d.opcode IS DISTINCT FROM 'TRAP'
     ), traps AS MATERIALIZED (
       SELECT * FROM dispatch WHERE opcode='TRAP'
     ), write_buffer AS MATERIALIZED (
       SELECT b.* FROM traps t CROSS JOIN LATERAL (
         SELECT coalesce(bool_and(value BETWEEN 0 AND 255),true) AS valid_bytes,
           decode(coalesce(string_agg(CASE WHEN value BETWEEN 0 AND 255 THEN lpad(to_hex(value),2,'0') ELSE '00' END,'' ORDER BY address),''),'hex') AS payload
         FROM current_frame WHERE bank='m' AND pid=t.chosen AND address>=t.r1 AND address::bigint<t.r1::bigint+t.r2
       ) b WHERE t.r7=1
     ), path_buffer AS MATERIALIZED (
       SELECT b.* FROM traps t CROSS JOIN LATERAL (
         SELECT coalesce(bool_and(value BETWEEN 32 AND 126),true) AS valid_bytes,
           coalesce(string_agg(CASE WHEN value BETWEEN 32 AND 126 THEN chr(value) ELSE '?' END,'' ORDER BY address),'') AS path_text
         FROM current_frame WHERE bank='m' AND pid=t.chosen AND address>=t.r0 AND address::bigint<t.r0::bigint+t.r1
       ) b WHERE t.r7 IN(3,6)
     ), path AS MATERIALIZED (
       SELECT b.valid_bytes AS path_bytes_valid,p.* FROM path_buffer b CROSS JOIN LATERAL sqlos.path_info(b.path_text) p
     ), fs_calls AS MATERIALIZED (
       SELECT * FROM traps WHERE r7 IN(3,5,6) OR (r7=4 AND r0<>0) OR (r7=1 AND r0<>1)
     ), inodes AS MATERIALIZED (
       SELECT address AS id,inode_kind AS kind,inode_parent AS parent,inode_path AS path,inode_data AS data
       FROM current_frame WHERE bank='i' AND EXISTS(SELECT FROM fs_calls)
     ), descriptors AS MATERIALIZED (
       SELECT f.address AS fd,f.fd_inode AS inode,f.fd_position AS position,f.fd_readable AS readable,f.fd_writable AS writable
       FROM current_frame f JOIN fs_calls t ON f.pid=t.chosen WHERE f.bank='d'
     ), fs_args AS MATERIALIZED (
       SELECT t.*,b.payload,coalesce(b.valid_bytes,true) AS valid_bytes,p.path_bytes_valid,p.valid AS path_valid,p.has_trailing,
         p.path AS path_target,p.name AS path_name,
         target.id AS target_id,target.kind AS target_kind,parent.id AS parent_id,parent.kind AS parent_kind,
         (SELECT count(*) FROM inodes WHERE kind='dir' AND path=ANY(p.ancestors))=cardinality(p.ancestors) AS ancestors_ok,
         EXISTS(SELECT FROM inodes WHERE kind='file' AND path=ANY(p.ancestors)) AS ancestor_file,
         (SELECT min(id) FROM inodes WHERE kind IS NULL) AS free_inode,
         (SELECT min(fd) FROM descriptors WHERE inode IS NULL) AS free_fd,
         fd.inode AS opened_inode,fd.position AS opened_pos,fd.readable AS can_read,fd.writable AS can_write,opened.data AS contents
       FROM fs_calls t LEFT JOIN write_buffer b ON true LEFT JOIN path p ON true
       LEFT JOIN inodes target ON target.path=p.path LEFT JOIN inodes parent ON parent.path=p.parent
       LEFT JOIN descriptors fd ON fd.fd=t.r0 LEFT JOIN inodes opened ON opened.id=fd.inode
     ), fs AS MATERIALIZED (
       SELECT s.free_inode,s.free_fd,s.target_id,s.parent_id,s.path_name,s.path_target,s.opened_inode,fe.*
       FROM fs_args s CROSS JOIN LATERAL sqlos.fs_effect(s.r7,s.r0,s.r1,s.r2,s.chosen_words,
         s.payload,s.valid_bytes,s.path_bytes_valid,s.path_valid,s.has_trailing,
         s.target_id,s.target_kind,s.parent_id,s.parent_kind,s.ancestors_ok,s.ancestor_file,
         s.free_inode,s.free_fd,s.opened_inode,s.opened_pos,s.can_read,s.can_write,s.contents) fe
     ), kernel AS MATERIALIZED (
       SELECT ke.* FROM traps t LEFT JOIN write_buffer b ON true CROSS JOIN LATERAL sqlos.kernel_effect(
         t.r7,t.r0,t.r1,t.r2,t.chosen_words,t.dispatch_time+1,b.payload,coalesce(b.valid_bytes,true)) ke
     ), input AS MATERIALIZED (
       SELECT ie.* FROM traps t CROSS JOIN LATERAL sqlos.input_effect(
         t.chosen,t.r7,t.r0,t.r1,t.r2,t.chosen_words,t.chosen_input_cursor) ie
       WHERE t.r7=4 AND t.r0=0
     ), effects AS MATERIALIZED (
       SELECT d.*,
         CASE WHEN d.opcode='TRAP' THEN d.chosen_pc+CASE WHEN d.r7=4 AND d.r0=0 AND ie.blocked THEN 0 ELSE 1 END ELSE ce.next_pc END AS next_pc,
         CASE WHEN d.opcode='TRAP' THEN CASE WHEN d.r7=4 AND d.r0=0 AND ie.blocked THEN 'BLOCKED' ELSE ke.state END ELSE ce.next_status END AS next_status,
         CASE WHEN d.opcode='TRAP' THEN NULL::text ELSE ce.reason END AS reason,ce.result AS cpu_result,
         CASE WHEN d.r7=4 AND d.r0=0 THEN ie.result WHEN d.r7 IN(3,4,5,6) OR (d.r7=1 AND d.r0<>1) THEN fe.result ELSE ke.result END AS result,
         CASE WHEN d.r7=4 AND d.r0=0 THEN ie.data ELSE fe.read_data END AS read_data,
         ke.result AS kernel_result,ke.wake_at AS next_wake_at,ke.exit_code AS next_exit_code,ke.output AS console_output,
         ie.next_cursor,fe.free_inode,fe.free_fd,fe.target_id,fe.parent_id,fe.path_name,fe.path_target,fe.opened_inode,
         fe.action,fe.new_data,fe.result AS fs_result
       FROM dispatch d LEFT JOIN cpu ce ON true LEFT JOIN kernel ke ON true LEFT JOIN fs fe ON true LEFT JOIN input ie ON true
     )
     SELECT s.tick+1,e.dispatch_time+1,e.chosen,
       CASE WHEN e.opcode='TRAP' AND e.r7=2 AND e.kernel_result=0 THEN s.quantum
         WHEN e.chosen=s.cursor AND s.used<s.quantum THEN s.used+1 ELSE 1 END,
       s.quantum,s.pid,s.program_id,s.memory_words,
       CASE WHEN s.pid=e.chosen THEN e.next_pc ELSE s.pc END,
       s.cycles+CASE WHEN s.pid=e.chosen THEN 1 ELSE 0 END,
       CASE WHEN s.pid=e.chosen THEN e.next_status
         WHEN s.status='WAITING' AND s.wake_at<=e.dispatch_time+1 THEN 'READY' ELSE s.status END,
       CASE WHEN s.pid=e.chosen THEN e.reason ELSE s.fault END,
       s.bank,s.address,
       CASE WHEN s.pid<>e.chosen OR e.reason IS NOT NULL THEN s.value
         WHEN e.opcode='TRAP' AND s.bank='r' AND s.address=0 THEN e.result
         WHEN e.opcode='TRAP' AND e.r7=4 AND s.bank='m' AND s.address>=e.r1 AND s.address::bigint<e.r1::bigint+e.result THEN get_byte(e.read_data,s.address-e.r1)
         WHEN s.bank='r' AND s.address=e.dst THEN e.cpu_result
         WHEN e.opcode='STORE' AND s.bank='m' AND s.address=e.av THEN e.bv ELSE s.value END,
       e.chosen,CASE WHEN s.pid=e.chosen THEN s.pc END,CASE WHEN s.pid=e.chosen THEN e.opcode END,
       s.instructions+1,
       CASE WHEN s.pid=e.chosen THEN CASE WHEN e.opcode='TRAP' THEN e.next_wake_at END
         WHEN s.status='WAITING' AND s.wake_at<=e.dispatch_time+1 THEN NULL ELSE s.wake_at END,
       CASE WHEN s.pid=e.chosen THEN CASE WHEN e.opcode='TRAP' THEN e.next_exit_code END ELSE s.exit_code END,
       CASE WHEN s.pid=e.chosen AND e.opcode='TRAP' THEN e.r7 END,
       CASE WHEN s.pid=e.chosen AND e.opcode='TRAP' THEN e.result END,
       CASE WHEN s.pid=e.chosen AND e.opcode='TRAP' AND e.r7=1 AND e.r0=1 THEN e.console_output END,
       CASE WHEN n.allocate THEN CASE WHEN e.action='mkdir' THEN 'dir' ELSE 'file' END ELSE s.inode_kind END,
       CASE WHEN n.allocate THEN e.parent_id ELSE s.inode_parent END,
       CASE WHEN n.allocate THEN e.path_name ELSE s.inode_name END,
       CASE WHEN n.allocate THEN e.path_target ELSE s.inode_path END,
       CASE WHEN n.allocate OR (s.bank='i' AND s.address=e.target_id AND e.action='open' AND (e.r2 & 8)<>0) THEN ''::bytea
         WHEN s.bank='i' AND s.address=e.opened_inode AND e.action='write' THEN e.new_data ELSE s.inode_data END,
       CASE WHEN n.release THEN NULL WHEN n.open THEN coalesce(e.target_id,e.free_inode) ELSE s.fd_inode END,
       CASE WHEN n.release OR n.open THEN 0
         WHEN s.bank='d' AND s.pid=e.chosen AND s.address=e.r0 AND e.action IN('read','write') THEN s.fd_position+e.fs_result ELSE s.fd_position END,
       CASE WHEN n.release THEN false WHEN n.open THEN (e.r2 & 3) IN(0,2) ELSE s.fd_readable END,
       CASE WHEN n.release THEN false WHEN n.open THEN (e.r2 & 3) IN(1,2) ELSE s.fd_writable END,
       CASE WHEN s.pid=e.chosen AND e.opcode='TRAP' AND e.r7=4 AND e.r0=0 THEN e.next_cursor ELSE s.input_cursor END
     FROM current_frame s CROSS JOIN effects e CROSS JOIN LATERAL (SELECT
       s.bank='i' AND s.address=e.free_inode AND e.action IN('create','mkdir') AS allocate,
       s.bank='d' AND s.pid=e.chosen AND s.address=e.free_fd AND e.action IN('create','open') AS open,
       s.bank='d' AND s.pid=e.chosen AND (e.next_status IN('HALTED','FAULTED','EXITED') OR (e.action='close' AND s.address=e.r0)) AS release
     ) n
   ) next_frame
 ) SELECT * FROM frames;
$$;
COMMIT;
