.PHONY: test lint

test:
	nvim -l tests/run.lua

lint:
	stylua --check lua tests
	selene lua tests
