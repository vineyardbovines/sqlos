-- v0.2 migration: apply once after 001, including on an existing v0.1 database.
BEGIN;
CREATE DOMAIN sqlos.quantum_size AS integer
  CHECK (VALUE IS NOT NULL AND VALUE BETWEEN 1 AND 1000);

-- Exactly one virtual CPU. cursor is the current/last PID (0 before first run).
-- Retaining used across calls makes budget boundaries invisible to scheduling.
CREATE TABLE sqlos.scheduler (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  ticks bigint NOT NULL DEFAULT 0 CHECK (ticks >= 0),
  cursor bigint NOT NULL DEFAULT 0 CHECK (cursor >= 0),
  used integer NOT NULL DEFAULT 0 CHECK (used BETWEEN 0 AND quantum),
  quantum sqlos.quantum_size NOT NULL DEFAULT 2
);
INSERT INTO sqlos.scheduler DEFAULT VALUES;

-- A v0.1 machine row becomes a process's saved CPU context. PID = context ID.
-- Standalone v0.1 machines remain valid and are excluded from the scheduler.
CREATE TABLE sqlos.process (
  pid bigint PRIMARY KEY REFERENCES sqlos.machine(id) ON DELETE CASCADE
);
CREATE VIEW sqlos.ps AS
SELECT p.pid, m.status AS state, pr.name AS command, m.pc, m.cycles, m.fault
FROM sqlos.process p JOIN sqlos.machine m ON m.id = p.pid
JOIN sqlos.program pr ON pr.id = m.program_id;

CREATE FUNCTION sqlos.spawn(program_name text, words sqlos.memory_size DEFAULT 256)
RETURNS bigint LANGUAGE SQL VOLATILE AS $$
  SELECT singleton FROM sqlos.scheduler FOR UPDATE;
  INSERT INTO sqlos.process(pid) VALUES (sqlos.boot($1, $2)) RETURNING pid;
$$;

CREATE FUNCTION sqlos.set_quantum(size sqlos.quantum_size)
RETURNS SETOF sqlos.scheduler LANGUAGE SQL VOLATILE AS $$
  UPDATE sqlos.scheduler SET quantum = $1, used = 0 RETURNING *;
$$;

-- Shared ISA semantics for the standalone CPU and the scheduler. This function
-- has no state or execution loop: its scalar arguments are operands read by SQL.
CREATE FUNCTION sqlos.cpu_effect(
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
    WHEN opcode IN ('LOAD', 'STORE') AND (av < 0 OR av >= words) THEN 'MEMORY_BOUNDS'
    WHEN opcode IN ('DIV', 'MOD') AND bv = 0 THEN 'DIVISION_BY_ZERO'
    ELSE NULL::text END AS reason) f;
$$;

-- One recursive working relation contains all process contexts and all cells.
-- Each iteration executes ONE instruction on ONE process, carrying others through.
CREATE FUNCTION sqlos.system_frames(budget sqlos.cycle_budget)
RETURNS TABLE (
  tick integer, ticks bigint, cursor bigint, used integer, quantum integer,
  pid bigint, program_id bigint, memory_words integer,
  pc integer, cycles bigint, status text, fault text,
  bank text, address integer, value integer,
  executed_pid bigint, executed_pc integer, executed_opcode text
) LANGUAGE SQL STABLE AS $$
  WITH RECURSIVE frames AS (
    SELECT 0 AS tick, k.ticks, k.cursor, k.used, k.quantum::integer,
           p.pid, m.program_id, m.memory_words::integer, m.pc, m.cycles, m.status, m.fault,
           c.bank, c.address, c.value,
           NULL::bigint AS executed_pid, NULL::integer AS executed_pc, NULL::text AS executed_opcode
    FROM sqlos.scheduler k CROSS JOIN sqlos.process p
    JOIN sqlos.machine m ON m.id = p.pid JOIN sqlos.cell c ON c.machine_id = p.pid
    UNION ALL
    SELECT s.tick + 1, s.ticks + 1, s.chosen,
           CASE WHEN s.chosen = s.cursor AND s.used < s.quantum THEN s.used + 1 ELSE 1 END,
           s.quantum, s.pid, s.program_id, s.memory_words,
           CASE WHEN s.pid = s.chosen THEN e.next_pc ELSE s.pc END,
           s.cycles + CASE WHEN s.pid = s.chosen THEN 1 ELSE 0 END,
           CASE WHEN s.pid = s.chosen THEN e.next_status ELSE s.status END,
           CASE WHEN s.pid = s.chosen THEN e.reason ELSE s.fault END,
           s.bank, s.address,
           CASE WHEN s.pid <> s.chosen OR e.reason IS NOT NULL THEN s.value
                WHEN s.bank = 'r' AND s.address = s.dst THEN e.result
                WHEN s.opcode = 'STORE' AND s.bank = 'm' AND s.address = s.av THEN s.bv
                ELSE s.value END,
           s.chosen, CASE WHEN s.pid = s.chosen THEN s.pc END, s.opcode
    FROM (
      SELECT operands.*,
             max(value) FILTER (WHERE bank = 'm' AND address = av) OVER (PARTITION BY pid) AS loaded
      FROM (
        SELECT picked.*, i.opcode, i.dst, i.imm, i.target,
               max(picked.value) FILTER (WHERE picked.bank = 'r' AND picked.address = i.a)
                 OVER (PARTITION BY picked.pid) AS av,
               max(picked.value) FILTER (WHERE picked.bank = 'r' AND picked.address = i.b)
                 OVER (PARTITION BY picked.pid) AS bv
        FROM (
          SELECT r.*, coalesce(
            max(pid) FILTER (WHERE status = 'READY' AND pid = cursor AND used < quantum) OVER (),
            min(pid) FILTER (WHERE status = 'READY' AND pid > cursor) OVER (),
            min(pid) FILTER (WHERE status = 'READY') OVER ()
          ) AS chosen
          FROM frames r WHERE r.tick < $1
        ) picked
        LEFT JOIN sqlos.instruction i ON picked.pid = picked.chosen
          AND i.program_id = picked.program_id AND i.address = picked.pc
        WHERE picked.chosen IS NOT NULL
      ) operands
    ) s
    CROSS JOIN LATERAL sqlos.cpu_effect(
      s.pc, s.memory_words, s.opcode, s.imm, s.target, s.av, s.bv, s.loaded
    ) e
  )
  SELECT * FROM frames;
$$;

CREATE FUNCTION sqlos.system_trace(budget sqlos.cycle_budget)
RETURNS TABLE(tick bigint, pid bigint, pc integer, opcode text, next_pc integer, state text, cycles bigint)
LANGUAGE SQL STABLE AS $$
  SELECT ticks, pid, executed_pc, executed_opcode, pc, status, cycles
  FROM sqlos.system_frames($1)
  WHERE tick > 0 AND pid = executed_pid AND bank = 'r' AND address = 0;
$$;

CREATE FUNCTION sqlos.run_system(budget sqlos.cycle_budget DEFAULT 1000)
RETURNS TABLE(tick bigint, pid bigint, pc integer, opcode text, next_pc integer, state text, cycles bigint)
LANGUAGE SQL VOLATILE AS $$
  -- spawn/set_quantum/runners serialize on this lock. The next statement uses
  -- a fresh snapshot at READ COMMITTED, after any previous runner commits.
  SELECT singleton FROM sqlos.scheduler FOR UPDATE;

  WITH execution AS MATERIALIZED (
    SELECT * FROM sqlos.system_frames($1)
  ), final_frame AS MATERIALIZED (
    SELECT * FROM execution WHERE tick = (SELECT max(tick) FROM execution)
  ), saved_cells AS (
    UPDATE sqlos.cell c SET value = f.value FROM final_frame f
    WHERE c.machine_id = f.pid AND c.bank = f.bank AND c.address = f.address
      AND c.value IS DISTINCT FROM f.value
    RETURNING c.machine_id
  ), saved_contexts AS (
    UPDATE sqlos.machine m SET pc = f.pc, cycles = f.cycles, status = f.status, fault = f.fault
    FROM final_frame f WHERE m.id = f.pid AND f.bank = 'r' AND f.address = 0
    RETURNING m.id
  ), saved_scheduler AS (
    UPDATE sqlos.scheduler k SET ticks = f.ticks, cursor = f.cursor, used = f.used
    FROM (SELECT ticks, cursor, used FROM final_frame LIMIT 1) f
    RETURNING k.singleton
  )
  SELECT ticks, pid, executed_pc, executed_opcode, pc, status, cycles
  FROM execution WHERE tick > 0 AND pid = executed_pid AND bank = 'r' AND address = 0
  ORDER BY ticks;
$$;
CREATE OR REPLACE FUNCTION sqlos.trace(machine_id bigint, budget sqlos.cycle_budget)
RETURNS TABLE (
  tick integer, pc integer, cycles bigint, status text, fault text,
  bank text, address integer, value integer
) LANGUAGE SQL STABLE AS $$
  WITH RECURSIVE frames AS (
    SELECT 0 AS tick, m.program_id, m.memory_words, m.pc, m.cycles, m.status, m.fault,
           c.bank, c.address, c.value
    FROM sqlos.machine m JOIN sqlos.cell c ON c.machine_id = m.id
    WHERE m.id = $1
    UNION ALL
    SELECT s.tick + 1, s.program_id, s.memory_words,
           e.next_pc, s.cycles + 1, e.next_status, e.reason,
           s.bank, s.address,
           CASE WHEN e.reason IS NOT NULL THEN s.value
                WHEN s.bank = 'r' AND s.address = s.dst THEN e.result
                WHEN s.opcode = 'STORE' AND s.bank = 'm' AND s.address = s.av THEN s.bv
                ELSE s.value END
    FROM (
      SELECT operands.*,
             max(value) FILTER (WHERE bank = 'm' AND address = av) OVER () AS loaded
      FROM (
        SELECT r.*, i.opcode, i.dst, i.a, i.b, i.imm, i.target,
               max(r.value) FILTER (WHERE r.bank = 'r' AND r.address = i.a) OVER () AS av,
               max(r.value) FILTER (WHERE r.bank = 'r' AND r.address = i.b) OVER () AS bv
        FROM frames r
        LEFT JOIN sqlos.instruction i ON i.program_id = r.program_id AND i.address = r.pc
        WHERE r.status = 'READY' AND r.tick < $2
      ) operands
    ) s
    CROSS JOIN LATERAL sqlos.cpu_effect(
      s.pc, s.memory_words::integer, s.opcode, s.imm, s.target, s.av, s.bv, s.loaded
    ) e
  )
  SELECT tick, pc, cycles, status, fault, bank, address, value FROM frames;
$$;

CREATE OR REPLACE FUNCTION sqlos.run(machine_id bigint, budget sqlos.cycle_budget DEFAULT 1000)
RETURNS SETOF sqlos.machine LANGUAGE SQL VOLATILE AS $$
  -- A separate statement is intentional: after waiting, the next statement
  -- takes a fresh READ COMMITTED snapshot of the locked machine and its cells.
  SELECT id FROM sqlos.machine WHERE id = $1
    AND NOT EXISTS (SELECT FROM sqlos.process WHERE pid = $1) FOR UPDATE;

  WITH execution AS MATERIALIZED (
    SELECT * FROM sqlos.trace($1, $2)
    WHERE NOT EXISTS (SELECT FROM sqlos.process WHERE pid = $1)
  ), final_frame AS MATERIALIZED (
    SELECT * FROM execution WHERE tick = (SELECT max(tick) FROM execution)
  ), saved_cells AS (
    UPDATE sqlos.cell c SET value = f.value
    FROM final_frame f
    WHERE c.machine_id = $1 AND c.bank = f.bank AND c.address = f.address
      AND c.value IS DISTINCT FROM f.value
    RETURNING c.machine_id
  )
  UPDATE sqlos.machine m
  SET pc = f.pc, cycles = f.cycles, status = f.status, fault = f.fault
  FROM final_frame f
  WHERE m.id = $1 AND f.bank = 'r' AND f.address = 0
  RETURNING m.*;
$$;

COMMIT;
