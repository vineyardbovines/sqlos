SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
PSQL ?= docker compose exec -T postgres psql -X -v ON_ERROR_STOP=1 -U sqlos -d sqlos

.PHONY: up down install upgrade upgrade-v01 upgrade-v02 upgrade-v04 upgrade-execution benchmark demo demo-kernel snake demo-processes demo-cpu test test-concurrency psql test-wasm demo-wasm
up:
	docker compose up -d --wait
down:
	docker compose down
install:
	cat sql/001_sqlcpu.sql sql/002_processes.sql sql/003_syscalls.sql sql/004_sqlfs.sql sql/005_terminal.sql sql/006_checkpoints.sql sql/007_execution.sql | $(PSQL)
upgrade:
	cat sql/004_sqlfs.sql sql/005_terminal.sql sql/006_checkpoints.sql sql/007_execution.sql | $(PSQL)
upgrade-v02:
	cat sql/003_syscalls.sql sql/004_sqlfs.sql sql/005_terminal.sql sql/006_checkpoints.sql sql/007_execution.sql | $(PSQL)
upgrade-v04:
	cat sql/005_terminal.sql sql/006_checkpoints.sql sql/007_execution.sql | $(PSQL)
upgrade-v01:
	cat sql/002_processes.sql sql/003_syscalls.sql sql/004_sqlfs.sql sql/005_terminal.sql sql/006_checkpoints.sql sql/007_execution.sql | $(PSQL)
upgrade-execution:
	$(PSQL) < sql/007_execution.sql
benchmark:
	npm run benchmark
demo:
	cat examples/file-program.sql examples/filesystem.sql | $(PSQL)
demo-kernel:
	cat examples/printers.sql examples/kernel.sql | $(PSQL)
snake:
	npm run snake
demo-processes:
	cat examples/fibonacci.sql examples/counter.sql examples/processes.sql | $(PSQL)
demo-cpu:
	cat examples/fibonacci.sql examples/demo.sql | $(PSQL)
test:
	cat examples/fibonacci.sql examples/counter.sql examples/printers.sql examples/file-program.sql tests/sqlcpu.sql tests/processes.sql tests/kernel.sql tests/filesystem.sql tests/terminal.sql | $(PSQL)
test-concurrency:
	python3 tests/concurrency.py --psql "$(PSQL)"
psql:
	docker compose exec postgres psql -X -U sqlos -d sqlos
test-wasm:
	npm test
demo-wasm:
	npm run demo
