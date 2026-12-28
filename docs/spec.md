# Specifications and Reference

This document is the detailed reference for yap's public API, options, plugin specification
fields, validation policy, builds, identity/layout, lockfile, manifest and development audits.
For runtime loading behavior see [Loading model](loading.md), and for intentional differences
from lazy.nvim see [Known differences](known-differences.md).

## Public API

The Lua API is the real interface; `setup()` registers no user commands. Opt in to the optional
`:YapStatus`, `:YapSync`, `:YapUpdate`, `:YapClean` and `:YapReload` commands with
`require("yap.extras").setup()`.

### `setup(specs, opts?)`

Normalizes the specs, resolves `enabled`/`cond`, registers lazy triggers, and puts installed
packages in place. Safe during startup.

During startup, declared `init` functions run synchronously inside `setup()` — early enough to
set globals that startup-sourced runtime plugins read, such as `vim.g.loaded_netrw`. Eager
plugins' `plugin/` files are then sourced by Neovim's normal plugin phase, and yap runs the
declared `config` functions from its own `after/plugin` hook: never before the plugin's own
`plugin/` files are sourced, and at startup after the whole `plugin/` and `after/plugin/` pass,
before Neovim enters the first startup buffer. `init` is the slot for settings that must precede
`plugin/` files. Calling `setup()` after startup loads and configures whatever matches
immediately. See [Loading model](loading.md) for the full sequence.

`setup()` and `reload()` are transactional with respect to plan state: if compilation or plan
application fails, newly added trigger augroups, keymaps, command stubs, module preloads/searcher
state, loader records and `packpath`/`runtimepath` edits are rolled back, and the previously
committed plan (if any) remains active.

`setup()` only plans and registers triggers. It never clones, fetches or writes the lockfile.

### `sync(opts?)`

Installs missing plugins, repairs lock metadata, moves packages between `start/` and `opt/` when
their lazy placement changed, and removes abandoned temporary directories. A plugin that is
already installed is not advanced to a newer revision; that is `update()`'s job. When the
lockfile has a revision for a missing plugin, that revision is restored. A changed `src`
reinstalls from the new source, and a legacy partial/promisor checkout is replaced with a
complete clone at its locked revision.

`sync()` treats the locked revision as authoritative: if an installed checkout's HEAD differs
from its lock entry, or a newly declared constraint is not satisfied by HEAD, it reports a
failure and leaves the checkout and lock entry unchanged (it also does not relocate a mismatched
checkout). Missing or stale metadata is repaired only when HEAD satisfies the declared
constraint. Directories not recorded in yap's lockfile are only adopted when their origin matches
the declared source; foreign directories are reported and left untouched. Failures are reported
per plugin, while successful installs still update the lockfile and manifest. With
`confirm = true`, cancelling returns `{ cancelled = true, ... }`. The `:YapSync!` command skips
confirmation.

yap never clones during startup: after `git clone`-ing yap and declaring specs, run
`require("yap").sync()` (or `:YapSync` after registering the optional commands) once to populate
the package root. Startup then only warns about missing plugins
(`plugin <id> is not installed; run require('yap').sync()`) instead of installing them, which
keeps `setup()` free of network work and process spawning.

Returns:

```lua
{ installed = { "plugin-a" }, repaired = { "plugin-b" }, failed = { { id = "plugin-c", err = "..." } } }
```

### `update(names?, opts?)`

Fetches and advances installed plugins according to their constraints (`branch`, `tag`,
`commit`, `version`; otherwise the remote default branch). Preparation happens in a temporary
sibling directory and the old checkout is replaced only after a successful checkout and build,
so a failed update preserves the previous installation.

`names` restricts the update to the given plugin ids and must be an array of id strings;
`update(opts)` is accepted when the first table has only option keys, `update({})` updates
nothing, and mixed name/option tables are rejected. Returns:

```lua
{
  updated = { { id = "plugin-a", rev = "…", label = "v1.2.0" } },
  unchanged = { "plugin-b" },
  failed = { { id = "plugin-c", err = "..." } },
  installed = { "plugin-d" }, -- was missing; installed by this update
}
```

Useful options:

- `force = true` — do not ask for confirmation.
- `confirm_ui = true` — opt in to the buffer-based confirmation UI instead of `vim.fn.confirm`
  (see [Optional confirmation UI](#optional-confirmation-ui)); `confirm = false` or `force = true`
  still disables confirmation.
- `offline = true` — never fetch.
- `target = "lockfile"` — check out the revision already recorded in the lockfile. Restore an old
  lockfile (from version control) first, then run this to revert an update. This also skips the
  yap self-update check.
- `force_pin = true` — update plugins declared with `pin = true` too.
- `self = true` — include yap's own checkout in the self-update check described under
  [Installation](../README.md#installation). Self-update is opt-in; it is skipped unless
  `self = true` is passed (in `setup()` options or per call). `:YapUpdate!` still skips
  confirmation.

The report gains a `self` field when a self-update was attempted, describing what happened to
yap itself (`up-to-date`, `updated`, `failed`, `cancelled`, a `skipped-*` state such as
`skipped-dirty`, `skipped-off-branch`, `skipped-ahead`, `skipped-diverged`, `skipped-offline` or
`skipped-no-remote-ref`, or absent when yap was not cloned from a remote or self-update was not
requested).

### `clean(opts?)`

Removes installations recorded in yap's own lockfile that are no longer declared. Directories
that yap did not install are never touched, even under the same package root.

The default API call is destructive. With `dry_run = true`, `clean()` previews what would be
removed without deleting anything. Returns a report with `removed = { "plugin-a" }` (or the
corresponding preview when `dry_run = true`). The `:YapClean` command previews; `:YapClean!`
deletes.

### `status()`

Returns structured data without network access or `git fetch`:

```lua
{
  pack_dir = "…/site/pack/yap",
  lock_path = "…/site/pack/yap/yap-lock.json",
  plugins = {
    {
      id = "telescope.nvim",
      src = "https://github.com/nvim-telescope/telescope.nvim",
      dir = "…/site/pack/yap/opt/telescope.nvim",
      lazy = true,
      kind = "opt",
      installed = true,
      rev = "…",
      locked_rev = "…",
      state = "ok", -- "ok" | "mismatch" | "missing" | "unmanaged" | "unlocked" | "error" | "local"
    },
  },
  missing = {},
  mismatch = {},
  unmanaged = {},
  errors = {},
  stale = {}, -- lockfile entries no longer declared
  warnings = {}, -- manifest missing/invalid/stale, temp/backup leftovers, orphan directories
  -- yap's own checkout state: up-to-date | behind | ahead | diverged | dirty | off-branch | no-remote-ref | error
  self = { state = "up-to-date", branch = "main", rev = "…" },
  summary = { total = 1, installed = 1, missing = 0, mismatch = 0, errors = 0, stale = 0 },
}
```

`pack_dir` and `lock_path` report the resolved package root and its lockfile path. `warnings`
reports manifest problems (missing, invalid or stale), abandoned temporary/backup leftovers
(`.yap-tmp-*` / `.yap-old-*`), and orphan package directories under the package root. yap's own
offline self state is still reported by default even though self-update is opt-in.

### Health check

`:checkhealth yap` runs `require("yap.health").check()` without requiring `yap.extras`. It is
read-only and offline and renders the same diagnostics as `status()`: setup state, resolved
package root and lockfile path/presence, unhealthy plugin states, stale lock entries,
manifest/leftover/orphan warnings and yap's own checkout state. A missing `setup()` call or a
`status()` failure (for example an invalid lockfile) is reported as a health warning or error
rather than raised. The health module is loaded only on demand by `:checkhealth` and stays off
the startup path.

### `reload(specs?)`

Re-runs the last `setup()` (or the given specs) to refresh triggers and plans. Loaded plugins stay
loaded; a spec removed here is not unloaded. A failed `reload()` rolls back partial plan state
(yap-owned trigger groups, keymaps, command stubs, module preloads/loader state and option edits)
and keeps the previous plan active; arbitrary side effects from hooks/plugins that already ran
(sourced files, commands, globals, `package.loaded` entries) are not reverted. See
[Loading model](loading.md#reload-and-startup-trigger-replay).

## Options

```lua
require("yap").setup(specs, {
  pack_dir = vim.fs.joinpath(vim.fn.stdpath("data"), "site", "pack", "yap"),
  confirm = false,     -- ask before replacing installations (requires a UI)
  confirm_ui = false,  -- opt-in buffer confirmation UI for update/sync (requires a UI)
  offline = false,     -- never touch the network
  force = false,       -- skip update confirmation
  self = false,        -- set true to include yap itself in update()
  dev = { path = "~/projects", patterns = { "my-org/" }, fallback = false },
})
```

`pack_dir` is the package root. Its parent layout must be `.../pack/<name>` so that yap can put
the corresponding `site` directory on `packpath` for `:packadd`. `~` is expanded and the path is
normalized; a relative `pack_dir` is made absolute when `setup()` runs, and `reload()` keeps that
anchored root even if the working directory changes later. Literal `$`, commas, `#`, `%`,
backticks and glob metacharacters in `pack_dir` are escaped when yap updates
`packpath`/`runtimepath` and sources files; see [Loading model](loading.md#special-character-paths)
for the remaining Neovim lookup limitations. The lockfile lives inside the package root
(`<pack_dir>/yap-lock.json`): installations and lock always sit together.

### Optional confirmation UI

Set `confirm_ui = true` in `setup()` (or per call in `update(..., { confirm_ui = true })` /
`sync({ confirm = true, confirm_ui = true })`) to opt in to a `vim.pack.update`-style confirmation
buffer instead of the legacy `vim.fn.confirm` prompt. The buffer opens in a separate tabpage and
shows pending updates/installs/relocations, revision before/after and labels, source, self-update
details and failures. `:write` accepts, `:quit`/closing the window cancels, and `]]`/`[[` jump
between item sections. `:YapSync!` and `:YapUpdate!` skip confirmation. With no UI attached it
falls back to the existing auto-accept behavior; the default (without `confirm_ui`) is unchanged.

The former experimental `startup_takeover` option has been removed from core; yap always keeps
Neovim's native plugin pass. See [Known differences](known-differences.md#startup-config-timing).

## Specifications

The first positional value is the repository identifier. A bare `author/repo` becomes
`https://github.com/author/repo`. Local sources are paths (`dir`, `dev`, or a `[1]` starting with
`/`, `~`, or `.` such as `./`, `../`, or `.hidden/repo`).

| Field | Purpose |
|---|---|
| `[1]` / `url` | Repository URL or identifier |
| `name` | Plugin identity, lockfile key and install directory name |
| `dir` | Local checkout loaded in place; never installed or updated |
| `branch`, `tag`, `commit` | Git revision, in lazy.nvim precedence (`commit` > `tag` > `version` > `branch`) |
| `version` | Semver range; the greatest matching tag is chosen |
| `pin` | Exclude from `update()` unless `force_pin` |
| `lazy` | `false` forces eagerness; a trigger also makes the plugin lazy |
| `dependencies` | Plugin ids, activated before the dependent |
| `after` | Additional load ordering dependencies |
| `event`, `cmd`, `ft`, `keys` | Lazy triggers: string, list, or `fun(plugin, values)` returning one |
| `module` | Explicit Lua module trigger(s); `false` disables automatic `require()` loading |
| `init` | Runs synchronously inside `setup()`, before anything loads |
| `opts` | Passed to `require(main).setup(opts)` unless `config` is given |
| `config` | `function`, or `true` for the default `setup(opts)` |
| `main` | Module for `opts`/`config = true` (defaults to the plugin id) |
| `build` | String (shell command, `:command`, or `.lua` file resolved in the checkout), list, or function run in the checkout; `false` or an empty list disables builds and auto-detection; omitted auto-detects `build.lua` then `build/init.lua` |
| `dev`, `dev_path` | Use a local development checkout |
| `enabled`, `cond` | Boolean or function; a false verdict skips loading and installation |
| `priority` | Eager load order, higher first (default `50`) |
| `silent` | Suppress non-fatal yap warnings and compile diagnostics for this plugin (missing install, init/config/trigger/load, command dispatch, unsupported fields, etc.); validation errors still raise |

A spec without a trigger is eager (`start`); one with a trigger is lazy (`opt`).

### Type annotations and validation

LuaCATS definitions for the spec, setup/extras options, plugin view, compiled/entry/route and
internal loader contracts live in `lua/yap/types.lua` (`YapSpec`, `YapSetupOpts`,
`YapExtrasOpts`, `YapPluginView`, `YapCompiled`, `YapEntry`, `YapLoadRecord`/`YapLoader`, ...).
The file is annotation-only and is never required at runtime; it exists for editor/static
checking. `make static-audit` verifies that referenced LuaCATS types resolve and that annotation
modules stay runtime-free and unrequired.

The fast path trusts types documented by that contract instead of exhaustively re-checking
every scalar field at runtime. Security and integrity validation still runs at compile time:
NUL/control bytes, path layout/traversal and reserved `.yap-tmp-`/`.yap-old-` names, package
name/glob/metacharacter rules, duplicate ids and dependency cycles, Git ref/commit/semver
constraints, and lazy.nvim compatibility shapes (`keys` string/array, `mode = ""`/`mode = {}`,
`rhs = false`/`vim.NIL`, `config = true` + `opts`, `build = false`/empty lists, sparse/map-shaped
field handling). Key `mode` shortnames and Neovim event names are also validated during compile:
known events are accepted from a shared supported-release event table, with the running Neovim
event list as a fallback for newer/older names (including `"User <pattern>"` and synthetic
`VeryLazy`), and unknown events or invalid modes fail before plan application.

Malformed values of relaxed scalar fields fail safely rather than producing raw runtime errors:
a non-function `init` is ignored, malformed non-table/non-function `opts` does not trigger
implicit `config = true`, non-string `main` falls back to manifest/auto-main discovery, malformed
`cond`/`enabled` values stay truthy-enabled, malformed `lazy` behaves like the default,
non-number `priority` normalizes to `50`, and malformed top-level scalar triggers register no
route. Function-trigger return values still produce deterministic compile diagnostics.

`init`, `cond`, function-valued `opts`, `config`, and function-valued triggers receive a plugin
table populated from the spec: `name`, `dir`, `url`, `lazy`, `opts`, `main`, `pkg`, `priority`,
`dev`, `dev_path`, the `branch`/`tag`/`commit`/`version`/`pin` fields, trigger/dependency fields
(`event`, `cmd`, `ft`, `keys`, `dependencies`), and the hook/config metadata (`enabled`, `cond`,
`silent`, `after`, `build`, `module`, `data`, `init`, raw `config`). During `config`, `dir` is the
actual loaded path.

Function triggers are evaluated when specs are compiled (and again on `reload()`), with the same
lazy.nvim calling convention `fun(plugin, values)`: `values` starts as an empty list, and the
function may return a trigger table/string or mutate `values` and return nil. A trigger field
present as a function keeps the plugin lazy even when the returned list is empty. Validation of
the returned shapes matches string/list triggers.

### Builds and development checkouts

Builds run only for managed plugins during `sync()`/`update()`, in the temporary checkout before
it is swapped in. An explicit `build = "*.lua"` path (resolved relative to the checkout) or an
auto-detected `build.lua` / `build/init.lua` (`build.lua` wins when both exist) runs with the
checkout as `cwd` and `plugin.dir`, receives the same spec-derived plugin table as `init`/`config`
(with `dir` pointing at the temporary checkout, plus `offline` for the current operation), and has
the checkout prepared on `runtimepath` like a function build. Shell build commands use `$SHELL`
(falling back to `'shell'`, then `sh`, with `/c` for `cmd.exe`). `build = false` or an empty list
disables auto-detection; list items (shell commands, `:` Ex commands, `.lua` files, functions) run
in order. Local `dir`/`dev` checkouts never run builds (an explicit `build` warns unless
`silent = true`). Preparing a `:` build command sources the checkout's `plugin/`/`ftdetect/`
files and then restores `runtimepath` and unloads Lua modules loaded from the temporary checkout;
other side effects of sourced plugin code (commands, mappings, autocommands, globals, jobs) cannot
be undone safely and remain for the current session. A failed build is reported in `failed`,
leaves any previous installation intact, and does not stop other plugins in the same operation.

Optional LuaRocks/rockspec support is deliberately decoupled from core and lives in
`lua/yap/extras/rockspec.lua`; wire it explicitly on a managed plugin:

```lua
build = function(plugin)
  require("yap.extras.rockspec").build(plugin)
end
```

It discovers top-level `*.rockspec` files in `plugin.dir`, runs
`luarocks make <rockspec> --tree .yap-rocks --deps-mode=<mode>` via `vim.system` with an argv list
(`deps_mode` defaults to `none`; offline builds force `none`), and exports `share/lua/<ver>` /
`lib/lua/<ver>` artifacts into `plugin.dir/lua` without overwriting existing files. Multiple
rockspecs require `{ rockspec = "<basename>" }`; failures clean the temporary tree and preserve the
previous install. The module is never required by core or normal startup.

`dev`, `dev_path` and local `dir` specs point at a local development checkout loaded in place;
they are never installed, updated, cleaned or built, and their own files take precedence over
managed packages sharing an id.

### Identity and layout

The default identity is the repository basename with any trailing `.git` removed, but **without**
stripping `.nvim` or `.lua`:

```text
https://github.com/nvim-telescope/telescope.nvim  ->  telescope.nvim
```

That name is simultaneously the plugin id, the lockfile key and the directory under
`pack/yap/{start,opt}/`, so `:packadd` and the lockfile cannot disagree. Set `name` to choose a
different, stable id. Names must be unique and must not contain path separators, whitespace or
Vim glob metacharacters (`[]{}*?`), because `:packadd` resolves package names as globs. Names also
must not contain `.yap-tmp-` or `.yap-old-`, which yap reserves for temporary checkouts and crash
backups under the package root.

### Unsupported lazy.nvim fields

`optional`, `import` and `specs` have no equivalent and are reported (`optional = false` already
matches yap and is accepted silently). `submodules = false` cannot be honored (yap always
fetches submodules). Other unknown fields are ignored. `config` as a table (the removed
lazy.nvim `opts` alias) is rejected with a migration hint. See
[Known differences](known-differences.md) for the full list of intentional differences.

## Lockfile

The lockfile is `<pack_dir>/yap-lock.json`:

```json
{
  "plugins": {
    "telescope.nvim": {
      "rev": "e5f3…",
      "src": "https://github.com/nvim-telescope/telescope.nvim"
    }
  },
  "version": 1
}
```

It records only reproducible install state: identity, source, resolved revision, and the revision
constraint that produced it (`version`, `branch`, `tag`, `commit`, `pin`). It never records runtime
state, loaded plugins or serialized functions. Writes are deterministic (sorted keys, atomic
rename), suitable for version control, and a write refuses to overwrite a lockfile that changed on
disk since it was read.

`sync()` never rewrites a mismatched lock entry or advances a checkout whose HEAD differs from its
locked revision; it reports a failure and leaves both untouched. `update()` is the operation that
advances revisions (or restores them with `target = "lockfile"`).

## Manifest

Installation metadata is also summarized in `<pack_dir>/.yap-manifest.json`, rebuilt during
`sync()`/`update()`/`clean()` and read lazily at runtime. The manifest precomputes module and
colorscheme provider indexes so runtime `require()` and `:colorscheme` lazy lookup does not need
to scan every installed package; local checkouts and old manifests without these indexes still
work through the runtime fallback. `status()` reports missing, invalid or stale manifests under
`warnings`, along with abandoned temp/backup directories and orphan package directories.

## Commands

The commands are not registered by default; the Lua API is the interface. To get them, opt in
after `setup()`:

```lua
require("yap.extras").setup() -- registers the Yap* commands; idempotent (use_command defaults to true)
-- To skip registering commands: require("yap.extras").setup({ use_command = false })
```

```vim
:YapStatus              " print a summary table
:YapSync                " install missing plugins (asks for confirmation)
:YapSync!               " install missing plugins without confirmation
:YapUpdate [name ...]   " update all or named plugins; ! skips confirmation
:YapClean               " preview removal of undeclared managed plugins
:YapClean!              " remove undeclared managed plugins
:YapReload              " rebuild the plan from the last setup()
```

Neovim's built-in `:checkhealth yap` requires no command registration; see
[Health check](#health-check).

yap deliberately ships separate commands instead of a `:Yap` subcommand dispatcher. Users who
prefer subcommands can wrap the API themselves, for example:

```lua
vim.api.nvim_create_user_command("Yap", function(cmd)
  local sub = cmd.fargs[1]
  if sub == "status" then
    require("yap.commands").run("YapStatus")
  elseif sub == "sync" then
    require("yap.commands").run("YapSync", nil, cmd)
  elseif sub == "update" then
    require("yap.commands").run("YapUpdate", nil, { fargs = vim.list_slice(cmd.fargs, 2), bang = cmd.bang })
  elseif sub == "clean" then
    require("yap.commands").run("YapClean", nil, cmd)
  elseif sub == "reload" then
    require("yap.commands").run("YapReload")
  end
end, { nargs = "+", bang = true, complete = function(arglead, line)
  return require("yap.commands").complete_update(arglead)
end })
```

`:YapStatus` prints each declared plugin (including error details), stale lock entries, yap's own
checkout state, warnings and a summary with installed, missing, mismatch, stale, errors and
unmanaged counts. `:YapUpdate` reports installed, updated, unchanged and failed plugins plus yap's
self-update result when enabled (`updated`, `up-to-date`, or a `skipped-*` state such as
`skipped-dirty`, `skipped-off-branch`, `skipped-diverged`, `skipped-offline` or
`skipped-no-remote-ref`). Completion completes declared plugin names after `:YapUpdate`.

## Development and audits

The architecture and design rationale are documented in [design.md](design.md), performance
measurements and budgets in [perf.md](perf.md), loading semantics in [loading.md](loading.md),
and lazy.nvim differences in [known-differences.md](known-differences.md).

`make check` runs the CI gates in order: `static-audit`, `test`, `test-sequential`,
`startup-audit`, `perf-audit`, `lint`.

`make static-audit` runs a fast, deterministic, offline source audit with no temporary files. It
checks that hot startup modules only require `yap.spec`/`yap.plan` at top level, that `lua/` uses
`vim.uv` rather than `vim.loop` or shell execution APIs, that every Lua file parses under
Lua 5.1/LuaJIT without Lua 5.2+ APIs or removed `yap.internal.loader` references, that literal
`require("yap...")` targets resolve under `lua/`, that referenced LuaCATS types resolve to defined
classes/aliases or known builtins, that annotation-only type modules such as `lua/yap/types.lua`
contain no runtime code and are never required, and that `NOTICE`/`LICENSE` exist while
`after/plugin/yap.lua` reads `package.loaded` without requiring anything.

The test suite is self-contained: it creates local Git fixtures in a temporary directory and runs
startup/lazy behaviour in child Neovim processes. It never touches the network. Test cases live in
`tests/suite/*.lua` area fragments; `tests/run.lua` concatenates them in lexical order into one
chunk so helpers and section-local declarations share scope. Add new tests to the matching area
fragment (or a new lexically ordered fragment).

```sh
make check                            # run all CI gates in order
make test                             # parallel workers (cost-balanced from cached timings)
make test-sequential                  # one process; same as `make test TEST_FLAGS=--sequential`
make test TEST_FLAGS="--jobs 4"       # forward runner flags through make
make lint                             # stylua --check + selene
make static-audit                     # fast offline source checks (run before tests in CI)
make perf-audit                       # cold-start compile/setup/plan performance audit

nvim -l tests/run.lua                  # parallel workers by default
nvim -l tests/run.lua --jobs 4         # limit worker count (or YAP_TEST_JOBS=4)
nvim -l tests/run.lua --sequential     # one process
nvim -l tests/run.lua --shard 1/4      # run one round-robin shard (useful in a background shell)
nvim -l tests/run.lua --indices 1,5,9  # run only selected test indices (parallel unless --sequential)
nvim -l tests/run.lua --fail-fast      # stop after the first failure; unrun tests are reported as SKIP
nvim -l tests/run.lua --timings        # print per-test durations
nvim -l tests/run.lua --no-cache       # ignore/update no duration cache
```

Runner arguments and shard bounds are validated; invalid selections exit non-zero instead of running
an empty or partial suite. Worker crashes and timeouts are reported as failures. Parallel workers run
in their own process group (`setsid`), and timeout, fail-fast cancellation and crash cleanup signal the
whole group (SIGTERM, then SIGKILL) so descendant Neovim, Git and sleep processes are reaped before
worker temporary directories are removed. The duration cache
(`$XDG_CACHE_HOME/nvim/yap-test-durations.json` by default) is read in full, ignores invalid or
oversized (>16MB) values, and is atomically replaced/truncated when it grows too large. Saves serialize
under a best-effort lock; stale locks are reclaimed via an atomic rename with inode verification and
release only unlinks the lock it created, so concurrent runs do not corrupt or delete each other's lock.
`YAP_TEST_WORKER_TIMEOUT_MS` overrides the per-worker timeout (default 300000 ms).

Startup and cold-start performance regressions are audited separately (CI runs both after the
test suite):

```sh
make startup-audit                    # require graph + smoke checks + warm --startuptime budgets
YAP_STARTUP_AUDIT_RUNS=7 make startup-audit
make perf-audit                       # fresh-process compile/setup/plan + warm jit.off budgets
```

The audit builds a throwaway fixture under `/tmp/cache` with local eager and lazy plugin specs,
starts headless child Neovim processes with isolated `XDG_*` directories and a warm
`vim.loader` cache, and checks:

- **Require graph:** only the hot-path allowlist (`yap`, `yap.spec`, `yap.plan`) may be in
  `package.loaded` after startup. Loading cold-path modules such as `yap.internal.atomic`,
  `manifest`, `installer`, `git`, `lock`, `semver`, `commands`, `health`, `path`, `plan_cold`, `mainmod`,
  `diag` or `dispatch` fails the audit.
- **Startup time:** the median wrapper (`init.lua`) self time, total startup and aggregate
  `require('yap...')` self time from `--startuptime` across warm fresh child processes must stay
  under conservative budgets.
- **Offline smoke checks:** non-timed child processes verify failed setup/reload rollback and
  special-character `pack_dir`/runtimepath escaping.

Budgets default to 3.0 ms wrapper self (`YAP_STARTUP_AUDIT_MAX_SELF_MS`), 100 ms total startup
(`YAP_STARTUP_AUDIT_MAX_TOTAL_MS`) and 3.0 ms yap require self (`YAP_STARTUP_AUDIT_MAX_REQUIRE_MS`);
set a threshold to `0` to disable that check. `YAP_STARTUP_AUDIT_RUNS` (default 5) and
`YAP_STARTUP_AUDIT_WARMUPS` (default 2) control sampling, and `YAP_STARTUP_AUDIT_KEEP=1` preserves
the temporary fixture for inspection.

`make perf-audit` is a self-contained offline cold-start benchmark (~0.55s) that generates a
realistic fixture and a 300-local-dir scaling fixture, runs fresh headless children with isolated
XDG and warm `vim.loader`, checks the hot require allowlist, and enforces generous absolute
budgets, scaling ratios and `jit.off` microbench budgets (overridable via `YAP_PERF_AUDIT_*`).
