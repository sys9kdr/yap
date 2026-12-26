.PHONY: test test-sequential lint

test:
	nvim -l tests/run.lua

test-sequential:
	YAP_TEST_JOBS=1 nvim -l tests/run.lua

lint:
	stylua --check lua after tests
	selene lua after tests
