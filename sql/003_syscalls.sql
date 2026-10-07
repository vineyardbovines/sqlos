-- v0.3: SQL kernel traps. Apply once after 002; existing contexts are preserved.
BEGIN;
ALTER TABLE sqlos.instruction DROP CONSTRAINT instruction_shape;
ALTER TABLE sqlos.instruction ADD CONSTRAINT instruction_shape CHECK (
    CASE
      WHEN opcode = 'LI' THEN
        dst IS NOT NULL AND imm IS NOT NULL AND a IS NULL AND b IS NULL AND target IS NULL
      WHEN opcode IN ('MOV', 'LOAD') THEN
        dst IS NOT NULL AND a IS NOT NULL AND b IS NULL AND imm IS NULL AND target IS NULL
      WHEN opcode IN ('ADD', 'SUB', 'MUL', 'DIV', 'MOD') THEN
        dst IS NOT NULL AND a IS NOT NULL AND b IS NOT NULL AND imm IS NULL AND target IS NULL
      WHEN opcode = 'STORE' THEN
        dst IS NULL AND a IS NOT NULL AND b IS NOT NULL AND imm IS NULL AND target IS NULL
      WHEN opcode = 'JMP' THEN
        dst IS NULL AND a IS NULL AND b IS NULL AND imm IS NULL AND target IS NOT NULL
      WHEN opcode IN ('JZ', 'JNZ') THEN
        dst IS NULL AND a IS NOT NULL AND b IS NULL AND imm IS NULL AND target IS NOT NULL
      WHEN opcode = 'JLT' THEN
        dst IS NULL AND a IS NOT NULL AND b IS NOT NULL AND imm IS NULL AND target IS NOT NULL
      WHEN opcode IN ('NOP', 'HALT', 'TRAP') THEN
        dst IS NULL AND a IS NULL AND b IS NULL AND imm IS NULL AND target IS NULL
      ELSE false
    END
  );

ALTER TABLE sqlos.machine DROP CONSTRAINT machine_status_check;
ALTER TABLE sqlos.machine ADD CONSTRAINT machine_status_check
  CHECK (status IN ('READY','WAITING','EXITED','HALTED','FAULTED'));
ALTER TABLE sqlos.machine ADD COLUMN wake_at bigint;
ALTER TABLE sqlos.machine ADD COLUMN exit_code integer;
ALTER TABLE sqlos.machine ADD CONSTRAINT sleeping_context
  CHECK ((status = 'WAITING') = (wake_at IS NOT NULL));
ALTER TABLE sqlos.machine ADD CONSTRAINT exited_context
  CHECK ((status = 'EXITED') = (exit_code IS NOT NULL));
ALTER TABLE sqlos.machine ADD CONSTRAINT nonnegative_wakeup CHECK (wake_at >= 0);
ALTER TABLE sqlos.scheduler ADD COLUMN instructions bigint NOT NULL DEFAULT 0 CHECK (instructions >= 0);
-- Before SLEEP existed every logical tick was one executed instruction.
UPDATE sqlos.scheduler SET instructions = ticks;

CREATE TABLE sqlos.console_output (
  tick bigint PRIMARY KEY CHECK (tick > 0),
  pid bigint NOT NULL REFERENCES sqlos.machine(id) ON DELETE CASCADE,
  data bytea NOT NULL CHECK (octet_length(data) > 0)
);
CREATE OR REPLACE VIEW sqlos.ps AS
SELECT p.pid, m.status AS state, pr.name AS command, m.pc, m.cycles, m.fault,
       m.wake_at, m.exit_code
FROM sqlos.process p JOIN sqlos.machine m ON m.id = p.pid
JOIN sqlos.program pr ON pr.id = m.program_id;

CREATE OR REPLACE FUNCTION sqlos.cpu_effect(
  pc integer, words integer, opcode text, imm integer, target integer,
  av integer, bv integer, loaded integer
) RETURNS TABLE(next_pc integer, next_status text, reason text, result integer)
LANGUAGE SQL IMMUTABLE PARALLEL SAFE AS $$
  SELECT
    CASE WHEN f.reason IS NOT NULL OR opcode = 'HALT' THEN pc
         WHEN opcode = 'JMP' OR (opcode = 'JZ' AND av = 0)
           OR (opcode = 'JNZ' AND av <> 0) OR (opcode = 'JLT' AND av < bv)
           THEN target
         ELSE pc + 1 END,
    CASE WHEN f.reason IS NOT NULL THEN 'FAULTED'
         WHEN opcode = 'HALT' THEN 'HALTED' ELSE 'READY' END,
    f.reason,
    CASE WHEN f.reason IS NULL THEN sqlos.word(CASE opcode
      WHEN 'LI' THEN imm::bigint WHEN 'MOV' THEN av::bigint
      WHEN 'ADD' THEN av::bigint + bv WHEN 'SUB' THEN av::bigint - bv
      WHEN 'MUL' THEN av::bigint * bv
      WHEN 'DIV' THEN av::bigint / nullif(bv, 0)
      WHEN 'MOD' THEN av::bigint % nullif(bv, 0)
      WHEN 'LOAD' THEN loaded::bigint END) END
  FROM (SELECT CASE
    WHEN opcode IS NULL THEN 'INVALID_PC'
    WHEN opcode = 'TRAP' THEN 'NO_KERNEL'
    WHEN opcode IN ('LOAD', 'STORE') AND (av < 0 OR av >= words) THEN 'MEMORY_BOUNDS'
    WHEN opcode IN ('DIV', 'MOD') AND bv = 0 THEN 'DIVISION_BY_ZERO'
    ELSE NULL::text END AS reason) f;
$$;

-- R7: 0 EXIT(R0), 1 WRITE(R0=fd,R1=address,R2=length), 2 SLEEP(R0=ticks).
-- Return R0: count/0, or -9 EBADF, -14 EFAULT, -22 EINVAL, -38 ENOSYS.
-- No state is changed by this function. The recursive query applies its effects.
CREATE FUNCTION sqlos.kernel_effect(
  syscall integer, arg0 integer, arg1 integer, arg2 integer, words integer,
  completed_at bigint, payload bytea, valid_bytes boolean
) RETURNS TABLE(state text, result integer, wake_at bigint, exit_code integer, output bytea)
LANGUAGE SQL IMMUTABLE PARALLEL SAFE AS $$
  SELECT
    CASE WHEN syscall=0 THEN 'EXITED'
         WHEN syscall=2 AND arg0>0 THEN 'WAITING' ELSE 'READY' END,
    CASE WHEN syscall=0 THEN arg0
         WHEN syscall=1 THEN coalesce(error, arg2)
         WHEN syscall=2 THEN CASE WHEN arg0<0 THEN -22 ELSE 0 END
         ELSE -38 END,
    CASE WHEN syscall=2 AND arg0>0 THEN completed_at + arg0 END,
    CASE WHEN syscall=0 THEN arg0 END,
    CASE WHEN syscall=1 AND error IS NULL AND arg2>0 THEN payload END
  FROM (SELECT CASE
    WHEN arg0<>1 THEN -9
    WHEN arg2<0 THEN -22
    WHEN arg1<0 OR arg1::bigint+arg2>words THEN -14
    WHEN NOT valid_bytes THEN -22
    ELSE NULL::integer END AS error) validation;
$$;

CREATE FUNCTION sqlos.kernel_frames(budget sqlos.cycle_budget)
RETURNS TABLE (
  tick integer, ticks bigint, cursor bigint, used integer, quantum integer,
  pid bigint, program_id bigint, memory_words integer,
  pc integer, cycles bigint, status text, fault text,
  bank text, address integer, value integer,
  executed_pid bigint, executed_pc integer, executed_opcode text,
  instructions bigint, wake_at bigint, exit_code integer,
  syscall integer, syscall_result integer, output bytea
) LANGUAGE SQL STABLE AS $$
  WITH RECURSIVE frames AS (
    SELECT 0 AS tick, k.ticks, k.cursor, k.used, k.quantum::integer,
           p.pid, m.program_id, m.memory_words::integer, m.pc, m.cycles, m.status, m.fault,
           c.bank, c.address, c.value,
           NULL::bigint AS executed_pid, NULL::integer AS executed_pc, NULL::text AS executed_opcode,
           k.instructions, m.wake_at, m.exit_code,
           NULL::integer AS syscall, NULL::integer AS syscall_result, NULL::bytea AS output
    FROM sqlos.scheduler k CROSS JOIN sqlos.process p
    JOIN sqlos.machine m ON m.id=p.pid JOIN sqlos.cell c ON c.machine_id=p.pid
    UNION ALL
    SELECT s.tick+1, s.dispatch_time+1, s.chosen,
           CASE WHEN max(CASE WHEN s.pid=s.chosen AND s.opcode='TRAP' AND s.r7=2
                               AND ke.result=0 THEN 1 ELSE 0 END) OVER () = 1 THEN s.quantum
                WHEN s.chosen=s.cursor AND s.used<s.quantum THEN s.used+1 ELSE 1 END,
           s.quantum, s.pid, s.program_id, s.memory_words,
           CASE WHEN s.pid=s.chosen THEN e.next_pc ELSE s.pc END,
           s.cycles + CASE WHEN s.pid=s.chosen THEN 1 ELSE 0 END,
           CASE WHEN s.pid=s.chosen THEN e.next_status
                WHEN s.status='WAITING' AND s.wake_at<=s.dispatch_time+1 THEN 'READY'
                ELSE s.status END,
           CASE WHEN s.pid=s.chosen THEN e.reason ELSE s.fault END,
           s.bank, s.address,
           CASE WHEN s.pid<>s.chosen OR e.reason IS NOT NULL THEN s.value
                WHEN s.opcode='TRAP' AND s.bank='r' AND s.address=0 THEN ke.result
                WHEN s.bank='r' AND s.address=s.dst THEN ce.result
                WHEN s.opcode='STORE' AND s.bank='m' AND s.address=s.av THEN s.bv
                ELSE s.value END,
           s.chosen, CASE WHEN s.pid=s.chosen THEN s.pc END, s.opcode,
           s.instructions+1,
           CASE WHEN s.pid=s.chosen THEN CASE WHEN s.opcode='TRAP' THEN ke.wake_at END
                WHEN s.status='WAITING' AND s.wake_at<=s.dispatch_time+1 THEN NULL
                ELSE s.wake_at END,
           CASE WHEN s.pid=s.chosen THEN CASE WHEN s.opcode='TRAP' THEN ke.exit_code END
                ELSE s.exit_code END,
           CASE WHEN s.opcode='TRAP' THEN s.r7 END,
           CASE WHEN s.opcode='TRAP' THEN ke.result END,
           CASE WHEN s.opcode='TRAP' THEN ke.output END
    FROM (
      SELECT operands.*,
        max(value) FILTER (WHERE bank='m' AND address=av) OVER (PARTITION BY pid) AS loaded,
        -- One guest word represents one byte for WRITE. Validate without casting
        -- invalid words to bytes; a bad buffer returns EINVAL, not a SQL error.
        coalesce(bool_and(value BETWEEN 0 AND 255) FILTER (
          WHERE bank='m' AND address>=r1 AND address::bigint<r1::bigint+r2
        ) OVER (PARTITION BY pid),true) AS valid_bytes,
        decode(coalesce(string_agg(
          CASE WHEN value BETWEEN 0 AND 255 THEN lpad(to_hex(value),2,'0') ELSE '00' END,''
        ) FILTER (WHERE opcode='TRAP' AND r7=1 AND bank='m'
                    AND address>=r1 AND address::bigint<r1::bigint+r2)
          OVER (PARTITION BY pid ORDER BY bank,address
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING),''),'hex') AS payload
      FROM (
        SELECT picked.*, i.opcode, i.dst, i.imm, i.target,
          max(picked.value) FILTER (WHERE picked.bank='r' AND picked.address=i.a)
            OVER (PARTITION BY picked.pid) AS av,
          max(picked.value) FILTER (WHERE picked.bank='r' AND picked.address=i.b)
            OVER (PARTITION BY picked.pid) AS bv,
          max(picked.value) FILTER (WHERE picked.bank='r' AND picked.address=0)
            OVER (PARTITION BY picked.pid) AS r0,
          max(picked.value) FILTER (WHERE picked.bank='r' AND picked.address=1)
            OVER (PARTITION BY picked.pid) AS r1,
          max(picked.value) FILTER (WHERE picked.bank='r' AND picked.address=2)
            OVER (PARTITION BY picked.pid) AS r2,
          max(picked.value) FILTER (WHERE picked.bank='r' AND picked.address=7)
            OVER (PARTITION BY picked.pid) AS r7
        FROM (
          SELECT timed.*, coalesce(
            max(pid) FILTER (WHERE (status='READY' OR (status='WAITING' AND wake_at<=dispatch_time))
              AND pid=cursor AND used<quantum) OVER (),
            min(pid) FILTER (WHERE (status='READY' OR (status='WAITING' AND wake_at<=dispatch_time))
              AND pid>cursor) OVER (),
            min(pid) FILTER (WHERE status='READY' OR (status='WAITING' AND wake_at<=dispatch_time)) OVER ()
          ) AS chosen
          FROM (
            SELECT r.*, CASE
              WHEN bool_or(status='READY' OR (status='WAITING' AND wake_at<=ticks)) OVER () THEN ticks
              ELSE greatest(ticks,min(wake_at) FILTER (WHERE status='WAITING') OVER ())
            END AS dispatch_time
            FROM frames r WHERE r.tick<$1
          ) timed
        ) picked
        LEFT JOIN sqlos.instruction i ON picked.pid=picked.chosen
          AND i.program_id=picked.program_id AND i.address=picked.pc
        WHERE picked.chosen IS NOT NULL
      ) operands
    ) s
    CROSS JOIN LATERAL sqlos.cpu_effect(
      s.pc,s.memory_words,s.opcode,s.imm,s.target,s.av,s.bv,s.loaded
    ) ce
    CROSS JOIN LATERAL sqlos.kernel_effect(
      s.r7,s.r0,s.r1,s.r2,s.memory_words,s.dispatch_time+1,s.payload,s.valid_bytes
    ) ke
    CROSS JOIN LATERAL (SELECT
      CASE WHEN s.opcode='TRAP' THEN s.pc+1 ELSE ce.next_pc END AS next_pc,
      CASE WHEN s.opcode='TRAP' THEN ke.state ELSE ce.next_status END AS next_status,
      CASE WHEN s.opcode='TRAP' THEN NULL::text ELSE ce.reason END AS reason
    ) e
  )
  SELECT * FROM frames;
$$;

-- Preserve the v0.2 frame/trace API shapes for existing callers.
CREATE OR REPLACE FUNCTION sqlos.system_frames(budget sqlos.cycle_budget)
RETURNS TABLE (
  tick integer, ticks bigint, cursor bigint, used integer, quantum integer,
  pid bigint, program_id bigint, memory_words integer,
  pc integer, cycles bigint, status text, fault text,
  bank text, address integer, value integer,
  executed_pid bigint, executed_pc integer, executed_opcode text
) LANGUAGE SQL STABLE AS $$
  SELECT tick,ticks,cursor,used,quantum,pid,program_id,memory_words,pc,cycles,status,fault,
         bank,address,value,executed_pid,executed_pc,executed_opcode
  FROM sqlos.kernel_frames($1);
$$;

CREATE FUNCTION sqlos.kernel_trace(budget sqlos.cycle_budget)
RETURNS TABLE (
  tick bigint, pid bigint, pc integer, opcode text, next_pc integer, state text, cycles bigint,
  instruction bigint, syscall integer, result integer, wake_at bigint, exit_code integer, output bytea
) LANGUAGE SQL STABLE AS $$
  SELECT ticks,pid,executed_pc,executed_opcode,pc,status,cycles,
         instructions,syscall,syscall_result,wake_at,exit_code,output
  FROM sqlos.kernel_frames($1)
  WHERE tick>0 AND pid=executed_pid AND bank='r' AND address=0;
$$;

CREATE OR REPLACE FUNCTION sqlos.run_system(budget sqlos.cycle_budget DEFAULT 1000)
RETURNS TABLE(tick bigint, pid bigint, pc integer, opcode text, next_pc integer, state text, cycles bigint)
LANGUAGE SQL VOLATILE AS $$
  SELECT singleton FROM sqlos.scheduler FOR UPDATE;
  WITH execution AS MATERIALIZED (
    SELECT * FROM sqlos.kernel_frames($1)
  ), final_frame AS MATERIALIZED (
    SELECT * FROM execution WHERE tick=(SELECT max(tick) FROM execution)
  ), saved_cells AS (
    UPDATE sqlos.cell c SET value=f.value FROM final_frame f
    WHERE c.machine_id=f.pid AND c.bank=f.bank AND c.address=f.address
      AND c.value IS DISTINCT FROM f.value RETURNING c.machine_id
  ), saved_contexts AS (
    UPDATE sqlos.machine m SET pc=f.pc,cycles=f.cycles,status=f.status,fault=f.fault,
      wake_at=f.wake_at,exit_code=f.exit_code
    FROM final_frame f WHERE m.id=f.pid AND f.bank='r' AND f.address=0 RETURNING m.id
  ), saved_scheduler AS (
    UPDATE sqlos.scheduler k SET ticks=f.ticks,cursor=f.cursor,used=f.used,instructions=f.instructions
    FROM (SELECT ticks,cursor,used,instructions FROM final_frame LIMIT 1) f RETURNING k.singleton
  ), saved_output AS (
    INSERT INTO sqlos.console_output(tick,pid,data)
    SELECT ticks,pid,output FROM execution
    WHERE tick>0 AND pid=executed_pid AND bank='r' AND address=0 AND output IS NOT NULL
    RETURNING tick
  )
  SELECT ticks,pid,executed_pc,executed_opcode,pc,status,cycles
  FROM execution WHERE tick>0 AND pid=executed_pid AND bank='r' AND address=0 ORDER BY ticks;
$$;
COMMIT;
