# Performance: plan and strategy vs `vim.pack`

`yap` competes head-on with the stock `vim.pack`: same native `start`/`opt`
mechanism, so the per-plugin `plugin/` sourcing and Neovim's own pack scanning
are identical and shared. The whole game is the manager's own startup cost and
its behavior when the shared path *fails*. This document records the benchmark
plan (single comparison target: `vim.pack`) and the optimization strategy for
making yap measurably faster than `vim.pack`, not just feature-equivalent.

Status: S1 measured (see "Result: S1 steady-state warm" below). Numbers below are
dated measurements from the indicated runs; behavior notes were updated where later changes
superseded the original strategy. The exploratory run of the real 21-spec config below predates
that (medians of 13 interleaved `--startuptime` rounds, headless, `NVIM STARTED`) and is kept for
the columns the S1 run does not include:

| column                     | median | note                              |
|----------------------------|--------|-----------------------------------|
| empty nvim                 | 6.44ms | baseline                          |
| yap                        | 9.14ms | 21 installs + 3 dev dirs          |
| laze (vim.pack + wrapper)  | 9.40ms | implies vim.pack steady ≈ 9.0–9.2 |
| lazy.nvim                  | 10.63ms| full plugin state, not the target |
| vim.pack                   | 17.57ms| eager activation; see S1 result   |

yap's measured share: `require` 0.61ms + spec compile/plan 0.59ms + trigger
register 0.02ms ≈ 1.2ms; the remainder is the shared plugin cost. The target
for this doc is that 1.2ms, plus the failure-path story.

## Benchmark plan (vim.pack only)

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
  *Done; see the S1 result section.*
- **S2 config-changed** — *moot as a comparison, kept as a regression note.*
  Touching the spec file used to separate "cache invalidation" from "always
  recompute"; with the plan snapshot reverted (below) yap has no persistent
  plan cache, so both managers recompute from the spec tables every startup and
  the scenario measures nothing. It does pin that compile stays ~0.5ms cold.
- **S3 removed install** — delete one `opt/<name>` directory in each tree;
  yap must warn once and start at warm cost; stock vim.pack will try to
  re-install synchronously at startup. Same for a *corrupt* install
  (e.g. nuked `.git`). *Done, including the offline variant (network blocked
  by `https_proxy`): see the S3 result section — the synchronous-install
  timeout is the headline, and it reproduces on every startup.*
- **S3b offline** — no network route (`GIT_PROXY_COMMAND=/bin/false` or
  `GIT_ALLOW_PROTOCOL=file`): vim.pack still probes/installs depending on
  lock state; yap does no network or install work and does not read the
  lockfile at startup (its manifest is read lazily only when main-module
  resolution or after/plugin sourcing needs it). Startup delta expected ~0 for
  yap.

### Reporting

Table per scenario: median, min, delta vs empty. Plus a fixed cost
breakdown line per manager (its own sourcing time from `--startuptime`).
Noise protocol: interleaved rounds, discard first round, re-run S1 after
any env edit; medians only if min–median spread < 0.5ms.

## Optimization strategy (historical: beat vim.pack's hot path to the ground)

This was the original optimization plan. Several items were later implemented and rejected by
measurement (the plan snapshot and install fingerprint); the shipped startup path is recorded in
the step log below. At the time, `vim.pack.add()` per startup: reads+validates lock, per spec
checks src match and status, registers, collects per-plugin errors, may write lock, may run git.
The target for yap's startup path was: read one small precomputed file, stat/fingerprint the pack
dir once, prepend rtp, register autocmds. Current yap instead compiles specs and builds the plan
directly with only `yap`, `yap.spec` and `yap.plan` on the hot require path (no persistent plan
cache and no startup install fingerprint).

Ordered by expected saving (current yap overhead budget ≈ 1.2ms self cost):

1. **Hot-path cache for the compiled plan (target: compile 0.59 → ≤0.10ms).**
   *(Implemented in full, then reverted — negative result; see "Negative
   result: plan snapshot" below for the design and the numbers. The sketch's
   premise — replay ≈ `load()` + execute ≈ 0.1ms — holds only warm in-process;
   at startup everything is first-run and the cache cannot dodge the input
   digest, which costs what compile's own walk costs.)*
   After a successful compile, persist a snapshot (Lua chunk string, so the
   hot load is `load()` + execute) containing the final `start`/`opt`
   placement, rtp path list, and trigger descriptors, keyed by a spec-table
   hash plus yap's own revision.

2. **Single-syscall install fingerprint (kill the per-plugin stat loop).**
   *(Attempted and reverted — negative result. Instrumented `setup()` on the
   real specs does 11 `fs_stat` total and 3 `fs_scandir`: the per-plugin stat
   loop this item assumed does not run at startup. `find_plugin_dir` is only
   reached for eager `start` packages with hooks and for `opt` activation at
   trigger time, so swapping stats for one scandir per kind measured as a
   wash: 21-round interleaved A/B gave median 8.39 → 8.12ms but min 7.67 →
   7.69ms, i.e. noise. The change also introduced stale-set edge cases for
   mid-session installs. With the plan snapshot also rejected (negative
   result below), this is not worth doing at all.)*
   This is not current behavior: startup does not fingerprint installs or scan
   `start/`/`opt/` eagerly; missing installs surface on activation or `status()`
   (see S3). The rejected sketch was: one `vim.uv.fs_scandir` per `start/`/`opt/`
   (2 syscalls + names) compared against a cached name set, instead of N
   `fs_stat`/`isdirectory` calls, with per-plugin stat only in the fallback path.

3. **Hot module diet (target: require 0.61 → ≤0.30ms).**
   One small `yap/init.lua` hot path that requires only the compile/register
   core. `installer`, `git`, `sync`, `status`, `extras` and all `vim.*`
   helpers not needed at startup stay behind lazy `require` inside their
   entry points (status/sync already re-require — keep). Prefer plain local
   helpers over `vim.tbl_*`/`vim.deepcopy`/`vim.iter` in the hot loop; those
   pull the big `vim._.*` modules. Measure the require graph with
   `--startuptime` + `package.loaded` diff before cutting, don't guess.
   **Current result:** the startup audit enforces the hot-path allowlist
   `yap`, `yap.spec`, `yap.plan`; `yap.internal.loader` was inlined into
   `yap.plan` and removed; `installer`, `git`, `lock`, `manifest`, `semver`,
   `commands`, `path`, `plan_cold`, `mainmod`, `diag` and `dispatch` stay off
   the startup path (manifest is required lazily only when needed).

4. **Lock off the hot path.** Done: startup never reads `yap-lock.json`; it is
   only needed by sync/update/status. The install-time manifest is read lazily
   only when main-module resolution or after/plugin sourcing needs it. No
   persistent plan cache exists (the snapshot was reverted below), so nothing
   else is read at startup.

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

## Result: S1 steady-state warm (measured; 21 interleaved rounds)

Environment per the plan above (isolated XDG roots, installs seeded offline by
copy, no network in timed rounds, `vim.loader` warm, `NVIM STARTED` from
`--startuptime`, rounds interleaved with alternating order):

| column   | median  | min    | max    | wrapper line (total/self) |
|----------|---------|--------|--------|---------------------------|
| yap      | 11.49ms | 10.77  | 13.15  | 2.31ms / 1.26ms           |
| vim.pack | 17.57ms | 15.99  | 19.38  | 3.95ms / 2.88ms           |

yap is **35% faster end to end** (Δ 6.08ms) and its own startup line is 1.6ms
smaller. The gap is not either manager's byte-level work: `vim.pack.add()`
activates every package, so that startup run also sources 28 third-party
`plugin/*.lua`/`*.vim` files (4.7ms of `--startuptime` self time — diffview
2.0ms, nvim-cmp 1.1ms, nvim-treesitter 1.1ms), while yap's 19 lazy specs
source nothing until touched. That is the design difference the scenario
measures, not an implementation accident: a lazy spec list is not expressible
in stock vim.pack. Honest reading — lazy activation is worth ~4.5ms on this
config, and ~1.6ms of yap's advantage is manager code.

## Measured win: fused name derivation + validation scan

`compile` used to derive each spec's identity with three walks over the source
string (a trailing `"/"`/`".git"` strip allocating two temporaries, a
last-segment backward scan, then a forward byte-validation scan of the
result). They are now one backward pass in `derive_name`: it trims suffixes by
index (no temporaries), records the segment start, and classifies only the
resulting name's bytes, returning `(name, reason)`. `spec_identity` chooses
between an explicit `name` (validated whole, as before) and the derived pair,
so compile never re-walks a name. The byte rules were also duplicated between
the old `last_segment`/`invalid_pkg_name` pair; both now read one
`BYTE_CLASS` table, so the two definitions cannot drift apart.

A/B — interleaved fresh-process cold compiles of the real config against a
pristine HEAD checkout, µs of `compile`:

| batch | baseline               | fused                   | delta      |
|-------|------------------------|-------------------------|------------|
| n=31  | 568.1 med / 461.6 min  | 438.2 med / 353.1 min   | **-22.9%** |
| n=31  | 579.7 med / 433.6 min  | 422.5 med / 340.9 min   | **-27.1%** |

Median *and* min win in both batches — outside the ±15% per-process noise that
made the earlier micro-batch a tie, because this change removes per-spec
*allocations* rather than a handful of bytecodes. At full startup the same
change is -0.8% (10.35 → 10.26ms, n=21): inside noise, so it is kept as a
compile-time win and not advertised as a startup win. Semantics pinned by a
differential fuzz of 111,111 adversarial inputs (every string ≤ 5 chars over
`/ : \ space . * a` plus `.git` fragments) against the old
strip→segment→validate pipeline: zero mismatches in name or reason string.

## Measured win: trigger-free specs skip `validate_triggers` entirely

`validate_triggers` unconditionally ran two generic-`for`/`ipairs` walks (four
field checks over the trigger fields, two over the array-trigger fields) and
allocated the
`bad` closure before looking at the spec. Every check it contains is guarded
by a non-nil field, so
for a spec where `event`, `ft`, `cmd` and `keys` are all nil the walks cannot
find anything: the function now returns after four direct field tests. In the
bench config 11 of the 21 validated entries (all seven inline deps plus three
trigger-free top-level specs) take that exit, at ≈4µs each while the config is
still cold-interpreted — LuaJIT has not warmed this single-shot path, so
iterator machinery and closure allocation are at full interpreter cost.

A/B — same interleaved cold-compile protocol, µs of `compile`:

| batch                        | baseline              | guard                   | delta      |
|------------------------------|-----------------------|-------------------------|------------|
| n=31 (guard + pcall removal) | 418.1 med / 356.0 min | 372.5 med / 310.5 min   | **-10.9%** |
| n=31 (guard + pcall removal) | 437.6 med / 317.8 min | 376.0 med / 308.3 min   | **-14.1%** |
| n=31 (guard only, shipped)   | 425.7 med / 337.4 min | 383.4 med / 286.8 min   | **-9.9%**  |

Median *and* min win in all three batches. Attribution batches split the two
changes of the first variant: the guard carries the entire effect; dropping
the two protective `pcall`s around `resolve_src` (provably redundant — the
call sites already hold the non-nil source that `resolve_src` requires, and
`vim.fn.expand` returns unknown `~user` strings unchanged rather than
throwing) measured +4.1% median against the same baseline, i.e. no win, so it
was not shipped. At full startup the shipped guard is +0.7% (9.70 → 9.77ms,
n=21, min 9.14 → 8.88): noise in both directions, kept as a compile-time win
only. Validation semantics are unchanged (the guard fires exactly when every
inner check would skip), covered by the existing validator tests.

## Measured win: every surviving per-spec validation loop inlined

Culling rule adopted for the next round of trims: cut code that runs on the
path every startup takes, because only that deletion is paid back every start.
Auditing the always-run compile loop this way inlined the last generic
iterator walks that execute for specs that do not use the feature:

- `warn_unsupported` iterated the four unsupported lazy.nvim fields with
  `pairs` per spec — replaced by four direct probes (its warning dedupe is
  unchanged; the iteration order of `pairs` was never deterministic anyway).
- The `SOURCE_FIELDS` (`dir`/`url`/`name`), `FUNCTION_OR_BOOLEAN_FIELDS`
  (`cond`/`enabled`), `BOOLEAN_FIELDS` (`lazy`/`submodules`) and
  `VERSION_REF_FIELDS` (`branch`/`tag`/`commit`) `ipairs` checks in
  `validate_spec` — each runs once per spec and matches on no field in the
  common case; all four are inlined to direct typed tests with byte-identical
  messages.
- The `TRIGGER_FIELDS`/`ARRAY_TRIGGER_FIELDS` walks inside `validate_triggers`
  (paid by the specs that *do* have triggers, which the earlier guard cannot
  skip) — inlined to per-field probes.
- `dev` URL-pattern matching: `matches_dev_pattern` was *called* per spec even
  when no patterns are configured (the default). A compile-time flag now skips
  the call when `dev_patterns` is empty.

Features whose code is lazily required (`semver` only for `version`,
`mainmod` only for `config = true`) were deliberately *not* deleted for
performance: their deletion would save zero startup time, so whether to keep
them is an API question, not a speed one.

A/B — same interleaved cold-compile protocol, µs of `compile`, n=31: baseline
343.8 med / 275.2 min → inlined 267.6 med / 209.9 min: **-22.2% median,
-23.7% min**. At full startup, n=21: 8.01 med / 7.34 min ms → 7.74 med / 7.08
min ms (-3.4%); the compile difference explains only about a quarter of the
startup delta, so the honest claim remains the compile number — startup is
consistent with it and clearly not worse.

Semantics equivalence is machine-checked beyond the test suite: 26 adversarial
specs (empty strings, wrong types, unsupported fields, nested event tables,
array triggers, bad refs, local dirs, `dev = true`) compiled under baseline
and variant in separate processes; diagnostics and every scalar entry field
compared sorted-dump **identical**.

## Measured win: direct option strings on the startup path (2026-12-17)

`setup()` still paid the cold `vim.opt` proxy on every startup: `packpath:get()`/`prepend()`,
`rtp:get()`/`append()`, and `rtp:prepend()` for a local `dir` package each materialize the
option's comma-separated list into a Lua table, rebuild it, and round-trip through
`nvim_get_option_value`/`nvim_set_option_value`. Measured cold in a fresh process after the
wrapper had already touched `vim.opt.rtp`, those proxy reads/writes cost tens of microseconds
each (`packpath:prepend` 33µs, `rtp:append` 59-66µs, `rtp:get` 12-13µs), while reading/writing
the option string directly costs 2-6µs. The always-run path now reads `vim.o.runtimepath` /
`vim.o.packpath` and checks for an existing entry with a plain comma scan (no `vim.opt` call);
`vim.opt.rtp:prepend` is kept only as the fallback when a local `dir` is already on
'runtimepath', so its move-to-front behavior is unchanged. `annotate()` likewise uses direct
string joining for ordinary `pack_dir` values and keeps `vim.fs.joinpath` as the normalization
fallback for trailing/duplicate separators.

A/B — interleaved paired fresh-process runs, real config, `vim.loader` warm, `--startuptime`
(n=31; the host was under external load, so absolute values are higher than the S1 run — the
paired delta is the signal):

| metric                    | baseline 97e4a18 (med / min) | direct strings (med / min) | paired median Δ |
|---------------------------|------------------------------|----------------------------|-----------------|
| `NVIM STARTED`            | 11.96ms / 11.20ms            | 11.81ms / 10.78ms          | **-0.25ms**     |
| wrapper sourcing total    | 2.60ms / 2.19ms              | 2.26ms / 1.98ms            | **-0.29ms**     |
| wrapper sourcing self     | 1.41ms / 1.16ms              | 1.07ms / 0.85ms            | **-0.29ms**     |

Instrumented phase attribution (same interleaved protocol, n=21, medians, µs): the segments
that changed are `ensure_packpath` 32 → 14, `ensure_after_plugin_hook` 113 → 18, `annotate`
22 → 9, and the plan run (local-dir `prepend_rtp`) 375 → 270; `compile`, verdicts and
`build_plan` are unchanged within noise (instrumented `setup()` total 940 → 782µs). The
resulting 'runtimepath' and 'packpath' strings are byte-identical to the old path, and the full
test suite/lint pass.

## Result: S3 missing install (measured; blocking failure mode)

One lazy package (`cmp-buffer`) deleted from each tree and left deleted for
the scenario's rounds (a missing install is the scenario, so per-round
restoration was not needed; the trees were restored from backup copies
afterwards), `https_proxy` pointed at a dead port for the unreachable-source
variant. Controls (install present) measured in the same session, because
this box drifts ~1.5ms between sessions:

| condition                     | yap                    | vim.pack 0.12.6                                    |
|-------------------------------|------------------------|----------------------------------------------------|
| control (installed), n=11/3   | 10.16ms med / 9.63 min | 16.45ms med / 14.28 min (n=3)                       |
| missing, source reachable, n=3| 10.32ms med / 10.05 min| **1421ms, 1944ms** (synchronous install at startup) |
| missing, source unreachable   | 10.27ms med (n=11), boots fine | **120,214ms then `E5113: _async.lua:53: timeout`** |

yap does not notice at startup: `setup()` performs no filesystem install and
no network work, so the deleted directory costs +0.1ms (inside noise) and the
missing plugin reports itself at activation (`plugin cmp-buffer is not
installed; run require('yap').sync()`) or through `yap.status()` (`:Yap status` after opting into
the optional command).

`vim.pack.add()` goes the other way. Its call chain is
`add → lock_read → lock_sync → install_list → run_list → async_join_run_wait`:
the install runs *synchronously inside the config file*, which is fine when the
source answers (1.4–1.9s of blocked startup, once) and is a hard failure when
it does not — the wait asserts after 120s and the exception propagates out of
`vim.pack.add`, aborting the rest of the user's config, on **every** subsequent
startup because the lock entry stays unfulfilled. That is the difference this
scenario exists to measure: 20 rounds produced it deterministically, no
network outage or special timing required. (The 532ms number in the older
notes was a partial-clone case; the clean unreachable-source case is worse.)
Current yap clones complete repositories and submodules without partial/promisor
filters; that historical partial-clone configuration is no longer created.

## Negative result: plan snapshot (implemented, measured, reverted)

The strategy-1 cache was built in full (`internal/snapshot.lua`: a payload
chunk + key header; live functions re-attached by definition site; dev
sources, userdata, metatables and cycles refusing the snapshot; every failure
path falling back to plain compile; atomic tmp+rename writes; hot/cold module
split so a replay never parses the serializer) and measured honestly in the
startup regime, where everything is first-run:

| measurement (real 32-spec config, interleaved, fresh processes) | snapshot ON | plain compile |
|---|---|---|
| compile-or-replay step incl. cold module requires, µs (n=21) | **837 med / 717 min** | **645 med / 559 min** |
| `NVIM STARTED`, ms (n=21, vim.loader warm) | **7.75 med / 7.13 min** | **7.55 med / 7.02 min** |

Replay *loses* by ~0.2ms of startup. The cold cost breakdown of a replay —
walk+digest ~435µs, snapshot-module parse ~190µs, payload read+load+execute
~140µs, structural revalidation ~170µs — exceeds the ~645µs compile it saves,
because compile's 645µs already includes the spec-walk interpreter tax that
the digest unavoidably pays again: hashing every input byte is roughly as
much first-run work as normalizing every input field. A cache only wins when
revalidating the key is *sublinear* in the work cached; for a table built by
arbitrary user Lua, it cannot be. The prototype's 220µs-replay vs 550µs-
compile was a warm same-process number — warm replay is cheap, but startup
has no warm.

Kept research: the digest fold rewrite — replacing per-byte FNV-1a/Knuth
double lanes (21.5 ns/byte cold) with 8-byte-word multiply-add lanes at
1.3 ns/byte (16x): multiplier < 2^20 so every product stays under 2^53 and
exactly representable, mod-2^32 wrap folded into `bit.bor(x, 0)` (LuaJIT's
int32 conversion is modular) instead of `% 2^32` (a C `fmod` call), one
`s:byte(i, i + 7)` multi-return per 8 bytes. Useful for any future content
hash; it just cannot rescue the asymmetry above. Would be reconsidered only
if compile grows an order of magnitude (e.g. manifests checked at startup).

## Negative result: cold-compile micro-optimizations

A follow-up batch (skip `expand_dependencies` and its `"spec [idx]"` label
when no spec declares `dependencies`; flag-guard the dev-pattern probe; drop
the per-spec `pcall` around `resolve_src` in the pre-index loop) was
implemented and A/B'd against the pre-change tree: 62 interleaved fresh-
process cold-compile rounds on the real config, medians 530.6µs → 539.0µs
with the sign flipping between median and min — a tie inside the ±15%
per-process noise. The research-phase estimates (25–60µs per item) were
shares of an *instrumented* batch and double-counted probe cost: what remains
in a cold compile after cheap wins is first-run interpretation of early-
return paths a handful of bytecodes each. Not recoverable at single-µs
granularity; items folding validation into normalize or deferring
warning-only paths additionally change the diagnostics contract. Reverted.

### Explicit non-goals

- No custom replacement for Neovim's native pack loading (shared cost; also
  the plugin's reason to exist is native `start`/`opt`).
- No deferred/async trigger registration behind `UserBusy` — a trigger that
  misses its window is a correctness bug, not a perf win.
- No skipping install-time manifest generation to save work: the manifest is
  built during sync/update/clean, and startup does not verify it or fingerprint
  installs. S3 exists to keep the missing-install failure path honest.
- No LuaJIT bytecode files committed to disk for the cache *by default*
  (version-fragile); `string.dump` output only inside the session, and only
  if the plain Lua-chunk cache proves >0.05ms on its own.
- No merging of the conditional `VimEnter` autocmds (four at last count, plus
  one per route family). Measured ceiling: a full config registers 12 autocmds
  total; `nvim_create_autocmd` costs 3.3µs and per-handler dispatch 0.3µs
  (isolated probe), so *all* registrations together are ~40µs and the four
  `VimEnter` ones ~14µs — 35× below the ±0.5ms startup noise floor, and they
  live in separate augroups (so `:autocmd!`-style clearing per subsystem
  stays expressible). A shared dispatcher would add Lua indirection to buy
  back nothing.

### Expected end state (historical target)

This section recorded the pre-implementation target: steady-state yap self cost ≈ 0.5ms from a
cache hit (load chunk + scandir fingerprint + rtp + autocmds) vs vim.pack's always-recompute path,
plus a failure path that costs yap ~0ms where vim.pack costs hundreds. The plan snapshot and
install fingerprint that this assumed were rejected by measurement (see the negative results
above); current yap has no persistent plan cache or startup install fingerprint, and its actual
measured numbers are in the dated result sections below. The honest headline stays:
**feature parity with triggers at vim.pack-level startup cost, then strictly better when anything
goes wrong.**

## Compatibility additions: startup-cost check (2026-12-26)

A batch of lazy.nvim compatibility fixes landed after `8dff158` (disabled inline
dependency pruning, key-trigger replay through the active mapping, automatic
`require()` loading for lazy plugins, lazy colorscheme selection, local eager
dependency source ordering, and the remaining key map options). The auto-module
searcher runs only after a normal loader miss, the colorscheme hook is one
autocmd, and the compile/verdict bookkeeping stays off dependency-free specs.
An interleaved fresh-process A/B against `8dff158` with the real bench config
(`vim.loader` warm, `NVIM STARTED`, n=31) measured 8.11ms median / 7.54ms min
before and 8.17ms median / 7.25ms min after: +0.06ms median, inside this host's
run-to-run noise (minimum improved). No startup win is claimed for this batch.

## Measured win: avoid the native start scan for eager plugins with hooks (2026-12-26)

`needs_runtime_load()` probed `pack_dir/start` with `uv.fs_scandir` before checking
whether an eager plugin already forces a runtime load because it has `config`,
`module`, or an `on_load` callback. The common `config = true` / `opts = {...}`
eager start plugin therefore paid a directory scan whose result could not change
the answer. Moving the hook check ahead of `native_start_set()` skips the scan
whenever any eager entry needs hooks; eager packages without hooks still use the
native fast path and scan as before.

A/B — interleaved fresh-process runs of the real bench config (`vim.loader` warm,
`NVIM STARTED`, n=31; baseline `2e53551`):

| metric | baseline (med / min) | hook check first (med / min) | paired median Δ |
|--------|----------------------|------------------------------|-----------------|
| `NVIM STARTED` | 10.27ms / 9.80ms | 10.13ms / 9.57ms | **-0.14ms (-1.4%)** |

Phase attribution (`prof-setup-phases.lua`, interleaved n=21, medians): `run_plan`
370.1µs → 343.9µs (**-26.2µs, -7.1%**); compile was unchanged within noise. The
hook/eager ordering semantics and existing startup tests are unchanged.

## Measured wins: batched local rtp, active colorscheme check, memoized runtime-load chains (2026-12-26)

Three confirmed hot paths in `lua/yap/plan.lua`:

- Deferred eager local dirs are now prepended to 'runtimepath' in one batched read/write
  instead of one `prepend_plugin_rtp` per directory (each re-reading, scanning and copying
  the whole option string). The batch keeps the exact reverse activation order,
  main-before-`after/` order and existing-entry deduplication/trailing-comma behavior. A
  differential check over nine rtp shapes (normal, `after/`, trailing comma, duplicate
  entries, existing entries in the middle, reversed pair, empty rtp, duplicate dirs, empty
  comma entries) produced byte-identical final 'runtimepath' against baseline `d4c5014`.
- `ColorSchemePre` no longer calls `getcompletion("", "color")` on every invocation; it
  checks active 'runtimepath' entries for `colors/<name>.{vim,lua}` directly (~20µs vs
  ~400µs), preserving direct-name semantics and falling through to the lazy plugin scan
  (whose directory probe now checks the color file before the install-directory stat).
  Nested names still take the old lazy-scan path.
- `needs_runtime_load` memoizes its per-id answer for a plan run (compile rejects
  dependency cycles), removing repeated dependency-chain walks for eager entries.

A/B — fresh-process probe runs against baseline `d4c5014` and the optimized tree (isolated
XDG, `vim.loader` warm, after warmup; 25/200 in-process samples per run):

| probe | baseline (med / min) | optimized (med / min) | delta |
|---|---|---|---|
| 300 local dirs, no `after/`, whole plan run (n=25) | 32.58ms / 31.68ms | 1.23ms / 1.07ms | **-96.2%** |
| 300 local dirs, all with `after/`, whole plan run (n=25) | 114.46ms / 113.12ms | 1.34ms / 1.22ms | **-98.8%** |
| `ColorSchemePre` callback for active `habamax` (n=200) | 468.2µs / 435.9µs | 29.0µs / 26.9µs | **-93.8%** |
| `needs_runtime_load` chain, 300 eager start packages (n=25) | 1.93ms / 1.59ms | 0.24ms / 0.16ms | **-87.7%** |

The batched rtp delta is dominated by the old O(N²) option copies; the remaining ~1.2ms of
the 300-local plan run is per-plugin pending-record/load bookkeeping, not rtp work. Full
real-config startup A/B (`ab-startup2.zsh`, 31 interleaved fresh-process rounds,
`vim.loader` warm, `NVIM STARTED`) measured 9.49ms → 9.43ms median (-0.06ms) and
9.38ms → 9.34ms median (-0.03ms) in two batches: inside this host's noise floor, so no
full-startup win is claimed for the common 21-spec config. The wins are on the targeted
paths (many local specs, colorscheme selection, deep dependency chains).

## Compatibility hardening cost check (2026-12-26, after second audit)

The second adversarial audit added extensive validation (path/trigger/semver/lock/manifest
checks), startup lifecycle fixes, and path-safe runtime handling. On the real bench config
(interleaved fresh processes, `vim.loader` warm, n=31, host under load) `NVIM STARTED` moved
9.13ms → 9.60ms (+0.47ms, +5.1%); paired phase attribution showed compile validation ~+0.14ms
and larger module load ~+0.1ms, partially offset by `run_plan` improvements. Synthetic 300
local-dir plan runs remain ~2.6–3.0ms (vs 27.7ms/107ms before batched rtp work). The validation
cost is retained deliberately for the confirmed safety/correctness fixes; no startup win is
claimed for this batch.

## Recovered startup lead after the second audit (2026-12-26)

Two hot-path cuts recovered the validation/lifecycle overhead and moved yap ahead of lazy.nvim
in the same interleaved setup:

- The startup `manifest`/`atomic` modules were loaded only to resolve `manifest_main` for explicit
  `config` functions that never use it. `auto_main` now marks only desugared `config = true` /
  `opts` plugins, and `manifest.read` no longer requires the atomic writer module.
- Trigger maps use `nvim_set_keymap`/`nvim_buf_set_keymap` directly instead of `vim.keymap.set`'s
  per-map Lua option normalization (measured ~10× faster for the 11 startup maps), while keeping
  the same noremap/expr/desc/silent/nowait/script/replace_keycodes/unique semantics.
- Local rtp tracking returns added-entry flags from the batched prepend instead of calling
  `nvim_list_runtime_paths()` per directory, `rtp_escape` has a plain-path fast path, and
  `dependency_items` results are reused from dependency expansion in validation.

Interleaved fresh-process benchmark (same `common.lua` specs, isolated XDG, `vim.loader` warm,
n=21, host under load):

| manager | median | min | max |
|---|---:|---:|---:|
| yap | **9.04ms** | 8.26ms | 9.96ms |
| lazy.nvim | 9.64ms | 9.06ms | 11.00ms |
| vim.pack | 13.02ms | 12.10ms | 13.75ms |

yap is ~6% faster than lazy.nvim and ~31% faster than vim.pack in this run; the gap is small
enough that absolute numbers move with host load, so paired/interleaved medians are the claim.

## Step-by-step startup optimization log (2026-12-26)

After the second audit, a CI startup require/startuptime audit (`tests/startup-audit.lua`,
`make startup-audit`) was added and the hot path was optimized in small measured steps. Each
step ran the suite and was kept only when it reduced startup work or fixed a confirmed bug:

| step | change | measurement |
|---|---|---|
| `c8b0d6e` | inline the tiny loader-state module into `yap.plan` | full A/B n=31: **-0.35ms (-3.8%)** |
| `9c9f55a` | remove per-spec validation closures | full A/B n=31: **-0.37ms (-4.1%)** |
| `dafcd44` | fast name extraction, cached string dependencies, plain-key canonical fast path | phase A/B n=61: compile **-40.9µs (-8.1%)** |
| `904745f` | classify spec tables in one flattening pass | phase A/B n=61: compile **-21.6µs (-5.0%)** |
| `656cc27` | plain C comma splitting for rtp without escapes | phase A/B n=61: run_plan **-36.1µs (-19.2%)** |
| `6475a63` | reuse active key ids, one keymap option table, hoist key installer | phase A/B n=61: run_plan **-16.3µs (-10.6%)** |
| `133ccae` | cache trigger field types in validation | phase A/B n=61: compile ~-10µs |
| `145f3a9` | index canonical key routes, fast-path single-mode keys | phase A/B n=151: compile **-23.0µs (-5.5%)** |
| `cc07fe6` | trim trigger normalization allocations | phase A/B n=151: compile ~-6µs; jit.off microbench ~-1µs |
| `3059cc3` | defer moved eager-package rtp additions to the eager batch | phase A/B n=101: run_plan **-13.9µs (-8.2%)** |
| `65a2a1d` | avoid assigning unused nil fields in registry entries | jit.off compile microbench ~-6µs |
| `bd0ade1` | move cold planner path helpers to `yap.internal.plan_cold` (reusing `internal/path`) | phase A/B n=151: require_all ~-3.4µs |
| `c1ba2d0` | skip pre-pass source resolution for non-renamed top-level specs | phase A/B n=101: compile ~-3µs |

After that table, `a794ede` removed the leftover `yap.internal.loader` module once load state lived
in `yap.plan`; no startup delta is claimed for the cleanup. The startup audit's hot-path allowlist
is exactly `yap`, `yap.spec`, `yap.plan`.

A correctness issue surfaced while profiling the real bench config: an eager package that was
still physically under `opt/` (kind changed but not yet synced) was treated as a native
`start/` package and its config failed because Neovim's start scan could not see it. `50e3d12`
now detects the directory mismatch and adds the package to `'runtimepath'` directly before the
native startup passes (avoiding `:packadd!`'s packpath scan). The benchmark below therefore
includes that plugin's normal startup cost on both yap and lazy.nvim.

Final interleaved fresh-process benchmark (same `common.lua` specs, isolated XDG, `vim.loader`
warm, n=41, `NVIM STARTED`):

| manager | median | min | max |
|---|---:|---:|---:|
| yap | **9.29ms** | 8.61ms | 10.60ms |
| lazy.nvim | 9.73ms | 9.05ms | 10.91ms |
| vim.pack | 13.06ms | 12.37ms | 13.88ms |

yap is ~4.5% faster than lazy.nvim and ~29% faster than vim.pack in this paired run. The CI
startup audit on the small fixture reports ~0.40–0.47ms median wrapper self time,
~7.5–8.3ms median total startup and ~0.58–0.68ms aggregate yap require self time across
recent 5-run samples, with only `yap`, `yap.spec` and `yap.plan` loaded.

## Post-rollback and special-path hardening check (2026-12-27)

After the optimization steps, the correctness work added transactional rollback for failed
`setup()`/`reload()`, escaped/anchored `pack_dir` handling, explicit special-character path
sourcing, build/auto-require compatibility fixes, and startup-audit smoke checks. On the normal
startup path the extra cost is the plan transaction bookkeeping: an interleaved phase A/B probe
(`n=101`) against the pre-rollback tree measured `run_plan` ~+19µs (+11.8%); keymap snapshots use
`maparg` instead of scanning every map, keeping the transaction out of the hundreds-of-µs range.
The special-path sourcing paths only activate for literal `$`/glob package paths; ordinary
startup does not load `yap.internal.plan_cold`, `yap.internal.path` or `yap.internal.cmdproxy`.

`make startup-audit` now also runs non-timed smoke checks for failed setup/reload rollback and
special-character `pack_dir`/runtimepath escaping. The timed require graph remains exactly
`yap`, `yap.spec`, `yap.plan`; recent warm 5-run samples measured ~0.52–0.66ms wrapper self,
~9.0–11.6ms total startup and ~0.65–0.79ms aggregate yap require self on the loaded host.

Final interleaved fresh-process benchmark at this revision (same `common.lua` specs, isolated XDG,
`vim.loader` warm, n=41, `NVIM STARTED`; host absolute numbers drifted upward from the earlier
session, so compare paired medians):

| manager | median | min | max |
|---|---:|---:|---:|
| yap | **11.05ms** | 10.21ms | 12.88ms |
| lazy.nvim | 11.64ms | 10.77ms | 13.66ms |
| vim.pack | 15.31ms | 14.38ms | 17.12ms |

A separate paired yap-vs-lazy run measured 11.03ms vs 11.66ms (**-5.4%**), consistent with the
~4.5–5.5% lead from the earlier session. No startup win is claimed for the rollback/special-path
correctness work itself; the paired lead is retained while those safety paths are covered by the
CI audit.

## Shift-left verification and precomputed metadata (2026-12-27)

CI now runs `make static-audit` before the test suite. It lexes the Lua sources to enforce the
top-level require allowlist for `yap`, `yap.spec`, `yap.plan`, rejects `vim.loop`, shell-string
execution APIs and Lua 5.2+ APIs in `lua/`, checks that literal `yap.*` require targets resolve,
and verifies `NOTICE`/`LICENSE` plus the no-require `after/plugin/yap.lua` contract. It is
deterministic, offline, takes ~0.16s and needs no temporary files.

On the runtime side, compile/annotate now precompute normalized module lists and
special-path/native-runtime flags on entries, and the load path uses them with runtime fallbacks
only for direct/manual compiled tables. Duplicate `entry`/`enabled`/`cond` guards were removed
from `load_plugin` where `load_with_deps` already gates every call path, and rollback keymap
snapshots check raw `maparg` existence before fetching the dictionary. Measured effects:

- fresh-process 20-key trigger plan benchmark (interleaved n=31): **311.28µs → 306.92µs
  (-4.36µs, -1.4%)**
- keymap snapshot microbenchmark: ~**0.91µs/key → 0.80µs/key**
- artificial 20-spec all-local-with-module compile fixture: ~**68–78µs → 82–95µs** (+13–17µs)
  from allocating normalized metadata; ordinary configs without `module` fields avoid most of
  that cost, and the tradeoff is accepted for simpler/faster load-time paths.

`make test` passes with 238 tests, `make startup-audit` still reports only `yap`, `yap.plan` and
`yap.spec` in the normal startup graph, and the audit's rollback/special-path smoke checks pass.

## LuaCATS validation and plan precompute (2026-12-27)

This follow-up added the LuaCATS contract and fast-path validation policy (`lua/yap/types.lua`,
annotation-only), compile-time key-mode and event-name validation, fused trigger
validation/normalization, and plan-build/annotate precomputation for key-route groups and entry
metadata. `tests/static-audit.lua` now also checks LuaCATS type-reference resolution and that
annotation-only modules (including `types.lua`) stay runtime-free and unrequired. Five fresh
`nvim -l tests/static-audit.lua` runs on the merged tree took **0.096–0.110s** wall time
including process startup, with 24 Lua files.

Compile benchmark (WS-A, 24-spec mixed config with eager opts/config, event tables/`User`
patterns, cmd/ft arrays, keys/modes/rhs=false, deps, modules/build/after, version/branch and a
function trigger; interleaved fresh processes against a `git archive 775d57c` snapshot):

| probe | base `775d57c` | after | delta |
|---|---:|---:|---:|
| fresh-process cold `compile`, 31 rounds (median / min) | 1.277ms / 1.057ms | 1.309ms / 1.111ms | +2.5% median |
| `jit.off` microbench, 9 processes (median / min) | 201.5µs / 199.3µs | 198.3µs / 193.7µs | -1.6% / -2.8% |
| warm JIT-on repeated compile (median) | ~93.5µs | ~100.8µs | +7.8% |

The fresh-process delta is largely the one-time event-name cache load; this Neovim build lacks
`vim.api.nvim_get_events`, so the fallback `vim.fn.getcompletion("", "event")` costs ~36µs in a
fresh process. The `jit.off` startup-regime probe is slightly better; no startup win is claimed
for validation changes themselves.

Plan/runtime benchmark (WS-B, 4 eager + 16 lazy local plugins exercising static/declared/mode/ft
keys, events, commands, filetypes and modules; isolated XDG, warm `vim.loader`, interleaved
baseline `775d57c` vs candidate):

| probe | paired median delta |
|---|---:|
| `compile` (n=101) | -2.80µs (-0.8%) |
| `build_plan` (n=101) | +26.96µs (key grouping moved here from `run_plan`) |
| `run_plan` / plan closure incl. rollback txn (n=101) | -25.98µs (-11.2%; raw -36.35µs / -15.6%) |
| `setup` (n=101) | -14.58µs (-1.8%; raw -9.91µs / -1.2%) |
| full startup wrapper self (n=31) | +0.021ms paired / -0.004ms raw — within noise |
| full `NVIM STARTED` (n=31) | +0.036ms paired (+0.4%) / +0.192ms raw — within host noise |

The confirmed gains are on the `run_plan` and `setup` phases; full-startup medians are inside
host noise, so no end-to-end startup win is claimed. Lazy rollback snapshots and precomputed
key-group/entry metadata account for the plan-phase reduction without weakening the rollback
smoke checks. Recent `make startup-audit` medians on the merged tree are ~0.54ms wrapper self,
~7.5ms total startup and ~0.63ms aggregate yap require self, with the require graph still
`yap`, `yap.plan`, `yap.spec`.

## Fast-path hardening, validation fast path and paired startup check (2026-12-27)

A follow-up workstream pinned malformed relaxed-field behavior with adversarial tests and fixed
three unsafe paths: non-function `init` is ignored, malformed non-table/non-function `opts` no
longer desugars to implicit `config = true`, and non-string `main` no longer reaches `require()`
(falling back to manifest/auto-main discovery). Malformed `cond`/`enabled`, `lazy`, `priority`,
top-level scalar triggers and function-trigger returns were already safe or deterministically
diagnosed and are now covered by tests.

A second workstream removed the fresh-process `vim.fn.getcompletion("", "event")` cache build
(replaced by a constant canonical event-name table with a running-Neovim fallback), added a C
pattern fast path for explicit-name validation, and skipped the cold `plan_cold`/`path` requires
for plain-path `ftdetect` sourcing. Measurements on a realistic 25-spec fixture (fresh headless
Neovim, isolated XDG, warm `vim.loader`, interleaved baseline `975bc8d` vs candidate):

| probe | baseline | candidate | delta |
|---|---:|---:|---:|
| compile-only fresh process, n=41 (median / min) | 1027.7µs / 755.9µs | 857.6µs / 668.7µs | **-170.1µs (-16.6%)** |
| setup phase, n=31 (median) | 1832.3µs | 1630.4µs | **-201.9µs (-11.0%)** |
| compile phase, n=31 (median) | 1028.4µs | 877.3µs | **-151.1µs (-14.7%)** |
| `run_plan` phase, n=31 (median) | 605.3µs | 499.0µs | **-106.3µs (-17.6%)** |
| plain-`ftdetect` attribution, n=21 (median) | 569.1µs | 502.7µs | **-66.4µs (-11.7%)** |
| full startup `NVIM STARTED`, n=41 (median) | 12.550ms | 12.264ms | **-0.286ms (-2.3%)** |
| wrapper total / self, n=41 (median) | 3.080ms / 1.620ms | 2.833ms / 1.478ms | **-8.0% / -8.8%** |

A second compile batch under heavier host load measured -148.1µs (-6.3%) median; the sign and
rough magnitude were consistent across batches. Rejected ideas (measured, not kept): per-event
`vim.fn.exists("##Event")` (case-insensitive, diverging from prior validation), a Lua event table
literal (cold construction cost), key-entry boolean inlining, and deferring semver validation
(required compile-time semantics).

Paired real-config startup check on the merged tree (isolated XDG, warm `vim.loader`, n=21,
interleaved, `NVIM STARTED`; host absolute numbers drift between sessions, so compare paired
medians):

| manager | median | min | max |
|---|---:|---:|---:|
| yap | **9.18ms** | 8.74ms | 9.70ms |
| lazy.nvim | 9.54ms | 8.96ms | 10.63ms |
| yap | **10.05ms** | 8.58ms | 31.51ms |
| vim.pack | 13.80ms | 12.33ms | 50.60ms |

In this paired run yap is ~3.8% faster than lazy.nvim and ~27% faster than vim.pack. CI also
passes on the merged tree after configuring Git identity in the two self-update test clones
(`46c3849`), which fixed the pre-existing GitHub Actions failure caused by runners having no
global Git user identity.

## Compile/plan hot-path second pass and event compatibility (2026-12-28)

A follow-up round trimmed more interpreted Lua work on the compile/plan path: C substring checks
replaced hot Lua character-class scans in path/option/package-name checks, already-clean local
paths and trailing-slash normalization take fast paths, duplicate pre-pass control-byte scans and
redundant whitespace parsing were removed, normalized trigger tables allocate lazily per present
field, dependency-free specs skip `expand_dependencies` work, `build_plan` avoids copying route id
lists when all ids stay active, and pure rollback helpers moved out of the per-plan closure.

`KNOWN_EVENTS` was also reduced to the exact 144-event intersection of the Neovim 0.12.6 and
0.13.0 event lists. Events outside the intersection still validate through the running Neovim
event list fallback with case-sensitive checks, so older/newer event names work without
reintroducing the per-process `getcompletion` cost.

Measurements (25-spec/26-entry fixture with local dirs, eager/lazy mix, events/`User` patterns,
ft/cmd/keys/modes/`rhs=false`, modules/build/after/version/branch/tag/commit and a function
trigger; fresh headless Neovim 0.13.0 children, isolated XDG, warm `vim.loader`, interleaved A/B
against clean `ed10a9e`):

| probe | baseline | candidate | delta |
|---|---:|---:|---:|
| compile-only fresh process incl. `require("yap.spec")`, n=60 | 1136.3µs | 1117.4µs | -22.6µs paired (-2.0%) |
| compile call after module load, n=60 | 811.2µs | 727.8µs | -104.9µs paired (-12.9%) |
| warm repeated compile, 5000 iters, JIT on | 136.5µs | 110.4µs | **-19.1%** |
| warm repeated compile, 5000 iters, JIT off | 202.4µs | 170.6µs | **-15.7%** |
| setup total, fresh process, n=60 | 3492.7µs | 3404.7µs | -83.8µs paired (-2.4%) |
| setup after require, n=60 | 2806.5µs | 2706.0µs | -83.2µs paired (-3.0%) |
| `build_plan` phase, fresh process, n=60 | 48.5µs | 46.5µs | -3.39µs paired (-7.0%) |
| full startup wrapper self, n=40 | 1906.0µs | 1870.5µs | -25.5µs paired (-1.3%) |

`run_plan`, `resolve_verdicts` and full startup total were host-noise dominated in this round and
no win is claimed for them. Rejected ideas: plain-find replacements for ft glob detection and
`<`/`>` canonical key checks (ties/slower interpreted), skipping `spec.name` control-byte
validation (changes diagnostic precedence), sharing empty `after` tables (public-state mutation
risk), and module-level event-name caches (boundary search already avoids allocation).

The same integration also verified the issue #1 startup-buffer case against the existing
`after/plugin` hook timing (`plugin/` -> `after/plugin/` -> `config`, before `BufEnter`/argv
buffers) and ported the still-relevant hardening fixes from old PRs #2/#4; a setup-time config
experiment was reverted to preserve `plugin/` -> `after/plugin/` -> `config` ordering. The full
238-test suite covers both startup argv directory and file cases, the startup audit's
rollback/special-path smoke checks pass, and the startup require graph remains `yap`, `yap.plan`,
`yap.spec`.

A short-lived CI check on Neovim `v0.12.7` caught three compatibility issues that were fixed
without changing startup cost: backticks in package/runtime paths are now escaped for
runtimepath/glob/source handling; semver prerelease `.x` identifiers and `^`/`~` upper-bound
prerelease clearing are normalized across Neovim 0.12/0.13; and the test runner/startup audit
write worker markers to stdout via `io.write` because 0.12 routes `print()` in `-l` scripts to
stderr. CI now targets the latest stable Neovim release only (with `make test-sequential`).

A final cold-start path audit added a clean-absolute-path fast path to `normalize_pack_dir`
(skipping `vim.fs.normalize`'s separator/segment walk; `jit.off` microbench 2.03µs → 0.28µs),
avoided a trailing-slash `gsub` in `join_path` for clean roots, and reused `dirname` in
`ensure_packpath`. The remaining hot path checks already use plain C substring scans (measured
0.20µs vs 0.71µs for the equivalent Lua character-class pattern), so no further path work was
kept; remaining cold-start cost is in require/validation/allocation work rather than path
handling.

## Cold-start execution path pass (2026-12-28)

A follow-up pass profiled the cold-start execution path (module load, compile/validation,
setup/annotate, `build_plan`/`run_plan`) on the real bench config (`/root/mbench/common.lua`,
14 top-level specs → 21 entries) with fresh headless Neovim 0.13 children, isolated XDG, warm
`vim.loader`, interleaved A/B against clean `8c83e77`:

| probe | base | candidate | delta |
|---|---:|---:|---:|
| cold compile fresh process, n=71 (JIT on, median / min) | 270.1µs / 223.3µs | 243.3µs / 184.2µs | paired **-30.8µs (-11.4%)** |
| cold compile fresh process, n=71 (`jit.off`, median / min) | 177.6µs / 170.8µs | 163.8µs / 154.4µs | paired **-12.9µs (-7.3%)** |
| warm repeated compile, 300 iters (JIT on / off) | 84.0µs / 117.3µs | 77.4µs / 105.8µs | **-7.8% / -9.8%** |
| `resolve_verdicts` fresh process, n=71 | 6.2µs | 3.9µs | paired **-2.1µs (-33.9%)** |
| `build_plan` fresh process, n=71 | 41.6µs | 35.2µs | paired **-10.4µs (-25.0%)** |
| `annotate` instrumented init children, n=101 | 12.2µs | 11.8µs | paired **-0.9µs (-7.4%)** |
| instrumented `setup()` total, n=51 | 652.7µs | 586.2µs | paired **-49.3µs** |
| full startup wrapper self, n=31 (median) | 0.824ms | 0.767ms | paired mean **-0.074ms** |

Require self time and `run_plan` were unchanged within noise; full `NVIM STARTED` totals were
host-load dominated (paired median moved -0.572ms in the lighter session, no claim across
sessions). The changes cover a faster `derive_name`/`invalid_pkg_name` fast path, byte-prefix
URL checks, a whitespace-free `parse_event_string` fast path, removing duplicate remote-source
resolution, inlined key boolean validation and first-declaration fast paths, cheaper
`build_plan` key-route grouping, skipping the inline-dependency verdict cascade when no entry is
disabled, and probing shared `pack_dir` special characters once in `annotate`. Rejected after
measurement: manual byte-loop `unsafe_text_reason` (cold regression from JIT trace overhead),
single-string `canon_index` storage (regressed compile), `allowed_ids` single-id fast path (no
win), and two-level key-group tables (warm regression). The hot require graph remains exactly
`yap`, `yap.plan`, `yap.spec`.

## Cold-start performance audit gate and optional integrations (2026-12-28)

`make perf-audit` (`tests/perf-audit.lua`) now guards cold-start compile/setup/plan performance
offline and deterministically (~0.55s per run): it generates a 23-entry realistic fixture plus a
300-local-dir scaling fixture, runs fresh headless Neovim children with isolated XDG and warm
`vim.loader`, checks the hot require allowlist, and enforces generous absolute budgets plus
large/small scaling ratios and `jit.off` microbench budgets (all overridable with
`YAP_PERF_AUDIT_*`). Five repeated local runs measured: require `yap` 0.72–0.77ms, small compile
0.34–0.42ms, small setup 0.68–0.84ms, large setup 4.93–5.23ms, large `run_plan` 3.67–3.97ms,
warm `jit.off` compile 109–126µs; CI runs it after `make startup-audit`.

Optional integrations were also added without changing default startup cost or require graph:

- opt-in `confirm_ui = true` buffer confirmation for update/sync (lazy `internal.confirm_ui`; default
  legacy `vim.fn.confirm` unchanged);
- opt-in `yap.extras.rockspec` build function (lazy module; `luarocks make` via argv list, default
  `deps_mode = "none"`, offline forces `none`);
- experimental opt-in `startup_takeover = true` prototype (lazy `internal.startup_takeover`;
  per-plugin `plugin/ -> ftdetect/ -> config -> after/plugin/` order; currently covers declared
  specs only, so it remains opt-in and is not enabled by default).

Default startup remains native `loadplugins`, with require graph `yap`, `yap.plan`, `yap.spec`
and 238 tests passing.
