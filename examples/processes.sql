-- Every displayed event is an instruction selected and executed by SQL.
SELECT sqlos.spawn('fibonacci', 16) AS fibonacci_pid;
SELECT sqlos.spawn('counter', 1) AS counter_pid;
SELECT * FROM sqlos.run_system(16) ORDER BY tick;
SELECT * FROM sqlos.ps ORDER BY pid;
SELECT count(*) AS further_instructions FROM sqlos.run_system(1000);
SELECT * FROM sqlos.ps ORDER BY pid;
SELECT p.pid, p.command, m.address, m.value
FROM sqlos.ps p JOIN sqlos.memory m ON m.machine_id = p.pid
WHERE (p.command = 'fibonacci' AND m.address < 12)
   OR (p.command = 'counter' AND m.address = 0)
ORDER BY p.pid, m.address;
