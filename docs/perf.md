# Performance: plan and strategy vs `vim.pack`

`yap` competes head-on with the stock `vim.pack`: same native `start`/`opt`
mechanism, so the per-plugin `plugin/` sourcing and Neovim's own pack scanning
are identical and shared. The whole game is the manager's own startup cost and
its behavior when the shared path *fails*. This document records the benchmark
plan (single comparison target: `vim.pack`) and the optimization strategy for
making yap measurably faster than `vim.pack`, not just feature-equivalent.

Status: planning. Numbers below come from an exploratory run of the real
32-spec config (medians of 13 interleaved `--startuptime` rounds, headless,
`NVIM STARTED`):

| column                     | median | note                              |
|----------------------------|--------|-----------------------------------|
| empty nvim                 | 6.44ms | baseline                          |
| yap                        | 9.14ms | 21 installs + 3 dev dirs          |
| laze (vim.pack + wrapper)  | 9.40ms | implies vim.pack steady ≈ 9.0–9.2 |
| lazy.nvim                  | 10.63ms| full plugin state, not the target |
| vim.pack                   | —      | not yet cleanly measured (below)  |

yap's measured share: `require` 0.61ms + spec compile/plan 0.59ms + trigger
register 0.02ms ≈ 1.2ms; the remainder is the shared plugin cost. The target
for this doc is that 1.2ms, plus the failure-path story.

## Benchmark plan (vim.pack only — do not run yet)

### Environments

Two isolated XDG roots (`/root/mbench/{yap,vimpack}`), same device, installs
pre-seeded by copy; no network allowed in any timed round.

- yap tree: `data/nvim/site/pack/yap/{start,opt}` (already warm, 21/21).
- vim.pack tree: `data/nvim/site/pack/core/{opt,start}` + `nvim-pack-lock.json`.
- Private repos that `vim.pack` must see as *installed* are seeded by
  `cp -a` from a local clone into `pack/core/opt/<name>` **offline**, with
  lock entries written once during a single explicitly-allowed warmup pass.
  Timed rounds must then be pure read-only (verified below).
- Dev-dir specs (`sys9kdr/*` local checkouts) stay `dir`-based for yap and
  resolve through their GitHub src for vim.pack (no `dir` support); the spec
  sets are otherwise identical, including lazy triggers for yap and their
  absence for vim.pack (0.12 has no triggers — eager is vim.pack's model).

### Validity gates (must pass before any timed round)

1. `GIT_TRACE=<file>` for every timed round; file must contain zero
   `run_command` lines — proves no git child, no network.
2. No editor messages on stderr/stdout during timed rounds (no "will be
   installed", no repair notices, no `E5113`).
3. Same package count and same sourced `plugin/*.lua` set in both columns
   (dump `vim.g.started`-time `redir` of `scriptnames` head).
4. `vim.pack` 0.12 default `version` gotcha pinned per spec (repos defaulting
   to `main` need explicit `version = "main"`, or the lock pins it).

### Scenarios

- **S1 steady-state warm** — the headline number. Round-robin interleaved,
  21 rounds each column, report median and min. Report the `--startuptime`
  self-time table for the wrapper file too (the manager's own line item).
- **S2 config-changed** — `touch` the init/spec file before each round;
  forces plan recompute on both sides (yap cache invalidation cost vs
  vim.pack's always-recompute).
- **S3 removed install** — delete one `opt/<name>` directory in each tree;
  yap must warn once and start at warm cost; stock vim.pack will try to
  re-install synchronously at startup (the 532ms failure mode we actually
  observed with unreachable/private sources). Same for a *corrupt* install
  (e.g. nuked `.git`). This is where yap's design (manifest check, warn, keep
  booting) should dominate, and it must be shown, not asserted.
- **S3b offline** — no network route (`GIT_PROXY_COMMAND=/bin/false` or
  `GIT_ALLOW_PROTOCOL=file`): vim.pack still probes/installs depending on
  lock state; yap reads lock+manifest only. Startup delta expected ~0 for
  yap.

### Reporting

Table per scenario: median, min, delta vs empty. Plus a fixed cost
breakdown line per manager (its own sourcing time from `--startuptime`).
Noise protocol: interleaved rounds, discard first round, re-run S1 after
any env edit; medians only if min–median spread < 0.5ms.

## Optimization strategy (beat vim.pack's hot path to the ground)

`vim.pack.add()` per startup: reads+validates lock, per spec checks src match
and status, registers, collects per-plugin errors, may write lock, may run
git. yap's startup path must reduce to: read one small precomputed file,
stat/fingerprint the pack dir once, prepend rtp, register autocmds.

Ordered by expected saving (current yap overhead budget ≈ 1.2ms self cost):

1. **Hot-path cache for the compiled plan (target: compile 0.59 → ≤0.10ms).**
   After a successful compile, persist a snapshot (Lua chunk string, so the
   hot load is `load()` + execute — no JSON decode, no normalization, no
   dep resolution, no trigger parsing) containing the final `start`/`opt`
   placement, rtp path list, and trigger descriptors. Invalidate on the
   combination of: spec-table hash, lock mtime+size, manifest mtime, and one
   `fs_scandir` fingerprint of `start/`+`opt/` (directory mtime changes on
   add/remove — catches hand-deleted installs without per-plugin `fs_stat`
   loops). A stale cache must never load an unverified tree: the scandir
   fingerprint is the cheap correctness gate; anything unexpected falls back
   to full compile. This also beats vim.pack structurally — it has no such
   fast path and re-derives everything each startup.

2. **Single-syscall install fingerprint (kill the per-plugin stat loop).**
   *(Attempted and reverted — negative result. Instrumented `setup()` on the
   real specs does 11 `fs_stat` total and 3 `fs_scandir`: the per-plugin stat
   loop this item assumed does not run at startup. `find_plugin_dir` is only
   reached for eager `start` packages with hooks and for `opt` activation at
   trigger time, so swapping stats for one scandir per kind measured as a
   wash: 21-round interleaved A/B gave median 8.39 → 8.12ms but min 7.67 →
   7.69ms, i.e. noise. The change also introduced stale-set edge cases for
   mid-session installs. Only worth doing as part of the plan snapshot's
   invalidation gate, not on its own.)*
   Steady-state verification must be: one `vim.uv.fs_scandir` per of
   `start/`/`opt/` (2 syscalls + names) compared against the cached name
   set, instead of N `fs_stat`/`isdirectory` calls. Per-plugin stat only in
   the fallback path.

3. **Hot module diet (target: require 0.61 → ≤0.30ms).**
   One small `yap/init.lua` hot path that requires only the compile/register
   core. `installer`, `git`, `sync`, `status`, `extras` and all `vim.*`
   helpers not needed at startup stay behind lazy `require` inside their
   entry points (status/sync already re-require — keep). Prefer plain local
   helpers over `vim.tbl_*`/`vim.deepcopy`/`vim.iter` in the hot loop; those
   pull the big `vim._.*` modules. Measure the require graph with
   `--startuptime` + `package.loaded` diff before cutting, don't guess.

4. **Lock off the hot path.** Startup should read the manifest (what is on
   disk) and the cache only; `yap-lock.json` is only needed by sync/update/
   status. If a future revision wants lock info at startup, it goes through
   the cache, never raw `io.open`+decode in `setup()`.

5. **Allocation discipline in compile.** Reuse metatables for trigger
   descriptors, avoid per-spec temporary tables where keys are enumerable
   statically, intern repeated strings (`"start"`/`"opt"`, join separators).
   These are ~10–50µs items each; keep them but only after 1–3 land, and
   only where a µs-level `uv.hrtime` probe (1000-iteration micro harness,
   `--startuptime` unaffected) shows real cost.

6. **Let `vim.loader` do its job for both columns.** Keep all yap modules as
   plain rtp Lua so the user's `vim.loader.enable()` byte-caches them
   (measured: chunk source is preserved, self-update check unaffected).
   **Confirmed and applied:** the loader scans 'runtimepath' at
   `vim.loader.enable()` time, so a bootstrap that enables the loader
   *before* prepending the manager checkout leaves the manager permanently
   uncached. Correct order is prepend → enable → require. With that order,
   `require('yap')` self-time dropped 0.61ms → 0.086ms (median of 13, real
   config) and total startup 8.70ms → 8.59ms. First startup after editing a
   cached file recompiles that file synchronously (the standard vim.loader
   dev-loop cost; benchmark harnesses need warmup rounds after any edit).
   vim.pack is runtime Lua and gets the same benefit; report both loader
   on/off if the delta moves.

### Explicit non-goals

- No custom replacement for Neovim's native pack loading (shared cost; also
  the plugin's reason to exist is native `start`/`opt`).
- No deferred/async trigger registration behind `UserBusy` — a trigger that
  misses its window is a correctness bug, not a perf win.
- No skipping manifest verification to save the fingerprint; S3 exists
  precisely to keep that honest, and the target is that verification costs
  ≤0.05ms via strategy 2.
- No LuaJIT bytecode files committed to disk for the cache *by default*
  (version-fragile); `string.dump` output only inside the session, and only
  if the plain Lua-chunk cache proves >0.05ms on its own.

### Expected end state

Steady-state yap self cost ≈ 0.5ms (cache hit: load chunk + scandir
fingerprint + rtp + autocmds) vs vim.pack's always-recompute path; roughly
2.2ms of yap-attributable startup total (from today's ~2.7ms — the shared
plugin floor dominates) and ~3.5ms under lazy.nvim, plus a failure path that
costs yap ~0ms where vim.pack costs hundreds. The honest headline stays:
**feature parity with triggers at vim.pack-level startup cost, then strictly
better when anything goes wrong.**
