.PHONY: check test test-sequential lint static-audit startup-audit perf-audit

TEST_FLAGS ?=

check: static-audit test test-sequential startup-audit perf-audit lint

test:
	nvim -l tests/run.lua $(TEST_FLAGS)

test-sequential:
	YAP_TEST_JOBS=1 nvim -l tests/run.lua --sequential $(TEST_FLAGS)

lint:
	stylua --check lua after tests
	selene lua after tests

static-audit:
	nvim -l tests/static-audit.lua

startup-audit:
	nvim -l tests/startup-audit.lua

perf-audit:
	nvim -l tests/perf-audit.lua
