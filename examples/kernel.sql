SELECT sqlos.spawn('printer_a',2) AS printer_a;
SELECT sqlos.spawn('printer_b',2) AS printer_b;
SELECT * FROM sqlos.set_quantum(2);
-- Both programs have prepared buffers, printed and entered SLEEP after 32 instructions.
SELECT count(*) AS executed FROM sqlos.run_system(32);
SELECT * FROM sqlos.ps ORDER BY pid;
-- Preview actual syscall effects. No output is committed by this query.
SELECT tick,pid,syscall,result,state,wake_at,encode(output,'escape') AS bytes
FROM sqlos.kernel_trace(200) WHERE syscall IS NOT NULL ORDER BY tick;
SELECT count(*) AS executed FROM sqlos.run_system(200);
SELECT tick,pid,encode(data,'escape') AS console_bytes FROM sqlos.console_output ORDER BY tick;
SELECT * FROM sqlos.ps ORDER BY pid;
SELECT ticks AS logical_time,instructions AS executed_instructions FROM sqlos.scheduler;
