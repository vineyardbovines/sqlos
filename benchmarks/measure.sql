-- Loaded by both harnesses. Each call restores the identical queued input and RAM.
CREATE TEMP TABLE measurements(phase text,ms double precision,instructions bigint);
CREATE FUNCTION pg_temp.measure(label text) RETURNS void LANGUAGE SQL VOLATILE AS $$
 SELECT sqlos.restore_checkpoint();
 WITH start AS MATERIALIZED (SELECT clock_timestamp() AS at),
 executed AS MATERIALIZED (
   SELECT count(*) AS n FROM start s CROSS JOIN LATERAL
     sqlos.run_system(CASE WHEN s.at IS NOT NULL THEN 2048 ELSE 0 END) r
 )
 INSERT INTO measurements SELECT label,extract(epoch FROM clock_timestamp()-s.at)*1000,e.n
 FROM start s CROSS JOIN executed e;
$$;
