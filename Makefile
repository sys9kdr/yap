.PHONY: test lint

test:
	nvim -l tests/run.lua

lint:
	stylua --check lua after tests
	selene lua after tests
