CREATE TEMP TABLE demo_file AS SELECT sqlos.spawn('file_demo',64) AS pid;
SELECT count(*) AS executed FROM sqlos.run_system(500);
SELECT path,kind,size FROM sqlos.fs_tree ORDER BY path;
SELECT convert_from(data,'UTF8') AS guest_output FROM sqlos.console_output WHERE pid=(SELECT pid FROM demo_file) ORDER BY tick;
SELECT p.* FROM sqlos.ps p JOIN demo_file d USING(pid);
DROP TABLE demo_file;
