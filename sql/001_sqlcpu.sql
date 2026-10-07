-- SQLCPU v0.1. Install once into an empty database/schema, transactionally.
BEGIN;
CREATE SCHEMA sqlos;

CREATE DOMAIN sqlos.cycle_budget AS integer
  CHECK (VALUE IS NOT NULL AND VALUE BETWEEN 0 AND 10000);
CREATE DOMAIN sqlos.memory_size AS integer
  CHECK (VALUE IS NOT NULL AND VALUE BETWEEN 1 AND 4096);

CREATE TABLE sqlos.program (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name text NOT NULL UNIQUE CHECK (name <> '')
);

CREATE TABLE sqlos.instruction (
  program_id bigint NOT NULL REFERENCES sqlos.program(id),
  address integer NOT NULL CHECK (address BETWEEN 0 AND 65535),
  opcode text NOT NULL,
  dst integer CHECK (dst BETWEEN 0 AND 7),
  a integer CHECK (a BETWEEN 0 AND 7),
  b integer CHECK (b BETWEEN 0 AND 7),
  imm integer,
  target integer CHECK (target BETWEEN 0 AND 65535),
  PRIMARY KEY (program_id, address),
  CONSTRAINT instruction_shape CHECK (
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
      WHEN opcode IN ('NOP', 'HALT') THEN
        dst IS NULL AND a IS NULL AND b IS NULL AND imm IS NULL AND target IS NULL
      ELSE false
    END
  )
);

CREATE TABLE sqlos.machine (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  program_id bigint NOT NULL REFERENCES sqlos.program(id),
  memory_words sqlos.memory_size NOT NULL DEFAULT 256,
  pc integer NOT NULL DEFAULT 0 CHECK (pc BETWEEN 0 AND 65536),
  cycles bigint NOT NULL DEFAULT 0 CHECK (cycles >= 0),
  status text NOT NULL DEFAULT 'READY' CHECK (status IN ('READY', 'HALTED', 'FAULTED')),
  fault text,
  CHECK ((status = 'FAULTED') = (fault IS NOT NULL))
);

CREATE TABLE sqlos.cell (
  machine_id bigint NOT NULL REFERENCES sqlos.machine(id) ON DELETE CASCADE,
  bank text NOT NULL CHECK (bank IN ('r', 'm')),
  address integer NOT NULL,
  value integer NOT NULL DEFAULT 0,
  PRIMARY KEY (machine_id, bank, address),
  CHECK ((bank = 'r' AND address BETWEEN 0 AND 7)
      OR (bank = 'm' AND address BETWEEN 0 AND 4095))
);

CREATE VIEW sqlos.registers AS
  SELECT machine_id, address AS register, value FROM sqlos.cell WHERE bank = 'r';
CREATE VIEW sqlos.memory AS
  SELECT machine_id, address, value FROM sqlos.cell WHERE bank = 'm';

CREATE FUNCTION sqlos.boot(program_name text, words sqlos.memory_size DEFAULT 256)
RETURNS bigint LANGUAGE SQL VOLATILE AS $$
  WITH new_machine AS (
    INSERT INTO sqlos.machine(program_id, memory_words)
    VALUES ((SELECT id FROM sqlos.program WHERE name = program_name), words)
    RETURNING id, memory_words
  ), cells AS (
    INSERT INTO sqlos.cell(machine_id, bank, address)
    SELECT n.id, 'r', r FROM new_machine n CROSS JOIN generate_series(0, 7) r
    UNION ALL
    SELECT n.id, 'm', m FROM new_machine n
    CROSS JOIN LATERAL generate_series(0, n.memory_words - 1) m
    RETURNING machine_id
  )
  SELECT id FROM new_machine;
$$;

-- Interpret the low 32 bits as a signed integer. Intermediate ADD/SUB/MUL
-- of two int32 operands fits bigint; division also uses bigint below.
CREATE FUNCTION sqlos.word(value bigint)
RETURNS integer LANGUAGE SQL IMMUTABLE STRICT PARALLEL SAFE AS $$
  SELECT (((value & 4294967295::bigint) # 2147483648::bigint) - 2147483648)::integer;
$$;

-- The working table contains the ENTIRE frame as rows, not an array/JSON blob.
-- Windows read/broadcast source cells while respecting the single recursive
-- reference restriction. No side effects occur in the recursive term.
CREATE FUNCTION sqlos.trace(machine_id bigint, budget sqlos.cycle_budget)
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
           CASE WHEN f.reason IS NOT NULL OR s.opcode = 'HALT' THEN s.pc
                WHEN s.opcode = 'JMP'
                  OR (s.opcode = 'JZ' AND s.av = 0)
                  OR (s.opcode = 'JNZ' AND s.av <> 0)
                  OR (s.opcode = 'JLT' AND s.av < s.bv) THEN s.target
                ELSE s.pc + 1 END,
           s.cycles + 1,
           CASE WHEN f.reason IS NOT NULL THEN 'FAULTED'
                WHEN s.opcode = 'HALT' THEN 'HALTED' ELSE 'READY' END,
           f.reason,
           s.bank, s.address,
           CASE WHEN f.reason IS NOT NULL THEN s.value
                WHEN s.bank = 'r' AND s.address = s.dst THEN sqlos.word(
                  CASE s.opcode
                    WHEN 'LI' THEN s.imm::bigint
                    WHEN 'MOV' THEN s.av::bigint
                    WHEN 'ADD' THEN s.av::bigint + s.bv
                    WHEN 'SUB' THEN s.av::bigint - s.bv
                    WHEN 'MUL' THEN s.av::bigint * s.bv
                    WHEN 'DIV' THEN s.av::bigint / nullif(s.bv, 0)
                    WHEN 'MOD' THEN s.av::bigint % nullif(s.bv, 0)
                    WHEN 'LOAD' THEN s.loaded::bigint
                  END)
                WHEN s.opcode = 'STORE' AND s.bank = 'm' AND s.address = s.av
                  THEN s.bv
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
    CROSS JOIN LATERAL (
      SELECT CASE
        WHEN s.opcode IS NULL THEN 'INVALID_PC'
        WHEN s.opcode IN ('LOAD', 'STORE') AND (s.av < 0 OR s.av >= s.memory_words)
          THEN 'MEMORY_BOUNDS'
        WHEN s.opcode IN ('DIV', 'MOD') AND s.bv = 0 THEN 'DIVISION_BY_ZERO'
        ELSE NULL::text END AS reason
    ) f
  )
  SELECT tick, pc, cycles, status, fault, bank, address, value FROM frames;
$$;

CREATE FUNCTION sqlos.run(machine_id bigint, budget sqlos.cycle_budget DEFAULT 1000)
RETURNS SETOF sqlos.machine LANGUAGE SQL VOLATILE AS $$
  -- A separate statement is intentional: after waiting, the next statement
  -- takes a fresh READ COMMITTED snapshot of the locked machine and its cells.
  SELECT id FROM sqlos.machine WHERE id = $1 FOR UPDATE;

  WITH execution AS MATERIALIZED (
    SELECT * FROM sqlos.trace($1, $2)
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
