"""Native PostgreSQL tests. Python orchestrates clients, never guest execution.

Creates and drops ONLY a fresh uniquely named database. Requires CREATE DATABASE.
Uses a held transaction and observes the other session waiting on a lock; no
timing-only assumption about whether the two execution calls overlapped.
"""
import argparse
import json
import os
from pathlib import Path
import select
import shlex
import subprocess
import time
import uuid


parser = argparse.ArgumentParser()
parser.add_argument('--psql', default='psql')
args = parser.parse_args()
base = shlex.split(args.psql) + ['-X', '-q', '-A', '-t', '-v', 'ON_ERROR_STOP=1']
database = 'sqlos_concurrency_' + uuid.uuid4().hex[:12]
client = base + ['-d', database]


def query(sql, command=None):
    return subprocess.run(command or client, input=sql, text=True,
                          capture_output=True, check=True, timeout=30).stdout.strip()


def overlap(first_sql, second_sql):
    first = subprocess.Popen(client, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    second = None
    try:
        first.stdin.write(('BEGIN;\n' + first_sql + ';\n\\echo LOCK_HELD\n').encode())
        first.stdin.flush()
        output = b''
        deadline = time.monotonic() + 10
        while b'LOCK_HELD' not in output:
            assert time.monotonic() < deadline, 'first session did not reach its transaction barrier'
            if select.select([first.stdout], [], [], 0.1)[0]:
                data = os.read(first.stdout.fileno(), 4096)
                assert data, 'first session exited: ' + first.stderr.read().decode()
                output += data

        app = 'sqlos_waiter_' + uuid.uuid4().hex[:12]
        second = subprocess.Popen(client, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        second.stdin.write((f"SET application_name='{app}'; SET statement_timeout='15s';\n"
                            + second_sql + ';\n').encode())
        second.stdin.close()
        second.stdin = None
        deadline = time.monotonic() + 10
        while query(f"SELECT count(*) FROM pg_stat_activity WHERE application_name='{app}' AND wait_event_type='Lock'") != '1':
            assert second.poll() is None, 'second call did not wait for the lock'
            assert time.monotonic() < deadline, 'second session never waited on the lock'
            time.sleep(0.03)

        first.stdin.write(b'COMMIT;\n')
        first.stdin.close()
        first.stdin = None
        first_out, first_err = first.communicate(timeout=20)
        second_out, second_err = second.communicate(timeout=20)
        assert first.returncode == 0, first_err.decode()
        assert second.returncode == 0, second_err.decode()
        return second_out.decode().strip()
    finally:
        for process in (first, second):
            if process is not None and process.poll() is None:
                process.kill()
                process.communicate()


query(f'CREATE DATABASE {database}', base)
try:
    for path in ('sql/001_sqlcpu.sql', 'sql/002_processes.sql', 'sql/003_syscalls.sql', 'sql/004_sqlfs.sql', 'sql/005_terminal.sql', 'sql/006_checkpoints.sql', 'sql/007_execution.sql'):
        query(Path(path).read_text())
    query("""
      INSERT INTO sqlos.program(name) VALUES ('loop');
      INSERT INTO sqlos.instruction(program_id,address,opcode,target)
      SELECT id,0,'JMP',0 FROM sqlos.program WHERE name='loop';
    """)
    machine = int(query("SELECT sqlos.boot('loop',1)"))
    overlap(f'SELECT count(*) FROM sqlos.run({machine},5)',
            f'SELECT count(*) FROM sqlos.run({machine},7)')
    assert query(f'SELECT cycles FROM sqlos.machine WHERE id={machine}') == '12'
    print('PASS: concurrent standalone runners serialize and preserve 12 cycles')

    query("SELECT sqlos.spawn('loop',1)")
    query("SELECT sqlos.spawn('loop',1)")
    query('SELECT * FROM sqlos.set_quantum(3)')
    expected = json.loads(query('SELECT json_agg(t ORDER BY tick) FROM sqlos.system_trace(12) t'))
    query('CREATE TABLE observed AS SELECT * FROM sqlos.system_trace(0)')
    overlap('INSERT INTO observed SELECT * FROM sqlos.run_system(5)',
            'INSERT INTO observed SELECT * FROM sqlos.run_system(7)')
    observed = json.loads(query('SELECT json_agg(t ORDER BY tick) FROM observed t'))
    assert observed == expected, 'concurrent schedule differs from uninterrupted execution'
    assert query('SELECT ticks FROM sqlos.scheduler') == '12'
    assert query('SELECT bool_and(cycles=6) FROM sqlos.ps') == 't'
    print('PASS: concurrent system runners preserve event order, quantum and both contexts')

    # Spawn must wait too: a newly created context enters only after the running
    # batch commits, instead of appearing part way through its working relation.
    overlap('SELECT count(*) FROM sqlos.run_system(2)', "SELECT sqlos.spawn('loop',1)")
    assert query('SELECT count(*) FROM sqlos.process') == '3'
    assert query('SELECT cycles FROM sqlos.ps ORDER BY pid DESC LIMIT 1') == '0'
    assert query('SELECT ticks FROM sqlos.scheduler') == '14'
    print('PASS: spawn serializes with execution and begins with zero cycles')
    # Exercise commit visibility for console effects and logical sleep deadlines.
    query('DELETE FROM sqlos.process')
    query(Path('examples/printers.sql').read_text())
    query("SELECT sqlos.spawn('printer_a',2)")
    query("SELECT sqlos.spawn('printer_b',2)")
    query('SELECT * FROM sqlos.set_quantum(2)')
    query('TRUNCATE observed')
    expected = json.loads(query('SELECT json_agg(t ORDER BY tick) FROM sqlos.system_trace(200) t'))
    expected_output = json.loads(query("""
      SELECT json_agg(t ORDER BY tick) FROM (
        SELECT tick,pid,encode(output,'hex') AS bytes FROM sqlos.kernel_trace(200)
        WHERE output IS NOT NULL
      ) t
    """))
    overlap('INSERT INTO observed SELECT * FROM sqlos.run_system(32)',
            'INSERT INTO observed SELECT * FROM sqlos.run_system(200)')
    assert json.loads(query('SELECT json_agg(t ORDER BY tick) FROM observed t')) == expected
    assert json.loads(query("""
      SELECT json_agg(t ORDER BY tick) FROM (
        SELECT tick,pid,encode(data,'hex') AS bytes FROM sqlos.console_output
      ) t
    """)) == expected_output
    assert query("SELECT bool_and(state='EXITED' AND cycles=41) FROM sqlos.ps") == 't'
    print('PASS: concurrent kernel batches preserve wakeups and commit each WRITE exactly once')
finally:
    query(f'DROP DATABASE {database} WITH (FORCE)', base)
