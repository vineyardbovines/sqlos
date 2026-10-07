-- Loader only: computation happens when SQLCPU fetches these instruction rows.
-- Repeatable; never modifies existing program code.
WITH p AS (
  INSERT INTO sqlos.program(name) VALUES ('fibonacci')
  ON CONFLICT (name) DO NOTHING RETURNING id
)
INSERT INTO sqlos.instruction(program_id, address, opcode, dst, a, b, imm, target)
SELECT p.id, code.* FROM p CROSS JOIN (VALUES
  ( 0, 'LI',    0, NULL, NULL,    0, NULL), -- a = 0
  ( 1, 'LI',    1, NULL, NULL,    1, NULL), -- b = 1
  ( 2, 'LI',    2, NULL, NULL,    0, NULL), -- memory cursor
  ( 3, 'LI',    3, NULL, NULL,   12, NULL), -- number of terms
  ( 4, 'LI',    4, NULL, NULL,    1, NULL), -- constant one
  ( 5, 'STORE', NULL, 2,    0, NULL, NULL), -- memory[cursor] = a
  ( 6, 'ADD',   5,    0,    1, NULL, NULL), -- next = a + b
  ( 7, 'MOV',   0,    1, NULL, NULL, NULL), -- a = b
  ( 8, 'MOV',   1,    5, NULL, NULL, NULL), -- b = next
  ( 9, 'ADD',   2,    2,    4, NULL, NULL), -- cursor++
  (10, 'SUB',   3,    3,    4, NULL, NULL), -- remaining--
  (11, 'JNZ', NULL,   3, NULL, NULL,    5),
  (12, 'HALT',NULL,NULL, NULL, NULL, NULL)
) AS code(address, opcode, dst, a, b, imm, target);
