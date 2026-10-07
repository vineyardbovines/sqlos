-- Run after loading examples/fibonacci.sql. Fresh machine on every invocation.
CREATE TEMP TABLE demo_machine AS SELECT sqlos.boot('fibonacci') AS id;
SELECT r.* FROM demo_machine d CROSS JOIN LATERAL sqlos.run(d.id, 1000) r;
SELECT address AS term, value AS fibonacci
FROM sqlos.memory WHERE machine_id = (SELECT id FROM demo_machine) AND address < 12
ORDER BY address;
DROP TABLE demo_machine;
