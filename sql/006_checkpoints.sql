-- One explicit, relational snapshot of the virtual machine. No long-lived
-- transaction/savepoint. Program code is not versioned; loaded code is immutable
-- through the assembler API and must not be edited via admin SQL between calls.
BEGIN;
CREATE TABLE sqlos.checkpoint_state(singleton boolean PRIMARY KEY CHECK(singleton),saved boolean NOT NULL);
INSERT INTO sqlos.checkpoint_state VALUES(true,false);
CREATE TABLE sqlos.saved_machine AS TABLE sqlos.machine WITH NO DATA;
CREATE TABLE sqlos.saved_cell AS TABLE sqlos.cell WITH NO DATA;
CREATE TABLE sqlos.saved_process AS TABLE sqlos.process WITH NO DATA;
CREATE TABLE sqlos.saved_scheduler AS TABLE sqlos.scheduler WITH NO DATA;
CREATE TABLE sqlos.saved_inode AS TABLE sqlos.inode WITH NO DATA;
CREATE TABLE sqlos.saved_fd AS TABLE sqlos.fd WITH NO DATA;
CREATE TABLE sqlos.saved_input AS TABLE sqlos.terminal_input WITH NO DATA;
CREATE TABLE sqlos.saved_output AS TABLE sqlos.console_output WITH NO DATA;
CREATE FUNCTION sqlos.checkpoint() RETURNS boolean LANGUAGE SQL VOLATILE AS $$
 SELECT singleton FROM sqlos.scheduler FOR UPDATE;
 DELETE FROM sqlos.saved_machine;
 DELETE FROM sqlos.saved_cell;
 DELETE FROM sqlos.saved_process;
 DELETE FROM sqlos.saved_scheduler;
 DELETE FROM sqlos.saved_inode;
 DELETE FROM sqlos.saved_fd;
 DELETE FROM sqlos.saved_input;
 DELETE FROM sqlos.saved_output;
 INSERT INTO sqlos.saved_machine TABLE sqlos.machine;
 INSERT INTO sqlos.saved_cell TABLE sqlos.cell;
 INSERT INTO sqlos.saved_process TABLE sqlos.process;
 INSERT INTO sqlos.saved_scheduler TABLE sqlos.scheduler;
 INSERT INTO sqlos.saved_inode TABLE sqlos.inode;
 INSERT INTO sqlos.saved_fd TABLE sqlos.fd;
 INSERT INTO sqlos.saved_input TABLE sqlos.terminal_input;
 INSERT INTO sqlos.saved_output TABLE sqlos.console_output;
 UPDATE sqlos.checkpoint_state SET saved=true RETURNING saved;
$$;
CREATE FUNCTION sqlos.restore_checkpoint() RETURNS boolean LANGUAGE SQL VOLATILE AS $$
 SELECT singleton FROM sqlos.scheduler FOR UPDATE;
 -- Cascades remove descriptors, input, cells, and output before restoration.
 DELETE FROM sqlos.process WHERE (SELECT saved FROM sqlos.checkpoint_state);
 DELETE FROM sqlos.machine WHERE (SELECT saved FROM sqlos.checkpoint_state);
 INSERT INTO sqlos.machine OVERRIDING SYSTEM VALUE SELECT * FROM sqlos.saved_machine WHERE (SELECT saved FROM sqlos.checkpoint_state);
 INSERT INTO sqlos.cell SELECT * FROM sqlos.saved_cell WHERE (SELECT saved FROM sqlos.checkpoint_state);
 INSERT INTO sqlos.process SELECT * FROM sqlos.saved_process WHERE (SELECT saved FROM sqlos.checkpoint_state);
 UPDATE sqlos.inode i SET kind=s.kind,parent=s.parent,name=s.name,data=s.data FROM sqlos.saved_inode s
 WHERE i.id=s.id AND (SELECT saved FROM sqlos.checkpoint_state);
 INSERT INTO sqlos.fd SELECT * FROM sqlos.saved_fd WHERE (SELECT saved FROM sqlos.checkpoint_state);
 INSERT INTO sqlos.terminal_input OVERRIDING SYSTEM VALUE SELECT * FROM sqlos.saved_input WHERE (SELECT saved FROM sqlos.checkpoint_state);
 INSERT INTO sqlos.console_output SELECT * FROM sqlos.saved_output WHERE (SELECT saved FROM sqlos.checkpoint_state);
 UPDATE sqlos.scheduler k SET ticks=s.ticks,cursor=s.cursor,used=s.used,quantum=s.quantum,instructions=s.instructions
 FROM sqlos.saved_scheduler s WHERE (SELECT saved FROM sqlos.checkpoint_state);
 SELECT saved FROM sqlos.checkpoint_state;
$$;
COMMIT;
