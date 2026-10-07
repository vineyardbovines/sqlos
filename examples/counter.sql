-- Counts to ten, publishing each value in private memory[0].
WITH p AS (
  INSERT INTO sqlos.program(name) VALUES ('counter')
  ON CONFLICT (name) DO NOTHING RETURNING id
)
INSERT INTO sqlos.instruction(program_id, address, opcode, dst, a, b, imm, target)
SELECT p.id, code.* FROM p CROSS JOIN (VALUES
  (0, 'LI',     0, NULL, NULL,    0, NULL),
  (1, 'LI',     1, NULL, NULL,    1, NULL),
  (2, 'LI',     2, NULL, NULL,   10, NULL),
  (3, 'LI',     3, NULL, NULL,    0, NULL),
  (4, 'ADD',    0,    0,    1, NULL, NULL),
  (5, 'STORE',NULL,    3,    0, NULL, NULL),
  (6, 'JLT',  NULL,    0,    2, NULL,    4),
  (7, 'HALT', NULL,NULL, NULL, NULL, NULL)
) code(address, opcode, dst, a, b, imm, target);
