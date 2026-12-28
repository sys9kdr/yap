# yap — Yet Another Packadd

**Design Document**

> Native semantics. Lazy loading. Minimal runtime overhead.
>
> **Status: experimental.** The public API and spec format may change without a deprecation cycle.

## 1. Philosophy

yap is a minimal Neovim plugin manager built around Neovim's native package mechanism.

It provides a declarative interface for installing, updating, organizing, and lazily loading plugins while preserving the semantics of Neovim's `start`, `opt`, and `:packadd`.

yap is not an alternative plugin runtime or a replacement for Neovim's package loader.

### Design principles

1. **Native semantics first.** Use Neovim's package mechanism instead of reimplementing it.
2. **Installation-time maximalism, runtime minimalism.** Do expensive work during installation and synchronization, not during startup.
3. **Small surface area.** Prefer a small, comprehensible API over a large compatibility layer.
4. **Explicit behavior.** Do not infer undocumented startup state or silently introduce complex lifecycle management.
5. **No unnecessary abstractions.** Do not introduce caches, serialization, or runtime planners without measured justification.

### Non-goals

- Reimplementing `packadd`.
- Reimplementing Neovim's runtime loader.
- Full compatibility with lazy.nvim's plugin specification.
- Guaranteeing a globally deterministic order between independently lazy-loaded plugins.
- Guaranteeing exactly-once execution of arbitrary plugin scripts.
- Providing a plugin configuration framework.
- Introducing a custom runtimepath management system.

---

## 2. Architecture

The implementation is conceptually divided into three areas.

### Installer

Responsible for acquiring and updating plugin repositories.

Responsibilities:

- Clone repositories.
- Checkout revisions.
- Resolve branches, tags, and commits.
- Perform installation and update operations safely.
- Maintain the lockfile.
- Remove unused managed plugins.

Installation should be transactional where practical: a failed update must not destroy the previously installed version.

### Planner

Responsible for interpreting plugin specifications.

Responsibilities:

- Normalize specifications.
- Resolve plugin names and installation directories.
- Resolve dependencies.
- Determine `start` versus `opt`.
- Construct the desired installation state.
- Register lazy-loading triggers.

The planner should not perform filesystem discovery during normal startup unless strictly necessary.

### Loader

Responsible for activating `opt` plugins.

Its fundamental rule is:

**Use `:packadd` for activation.**

The loader does not implement its own `plugin/` loader, runtimepath manager, or general-purpose script sourcing mechanism.

The only loader-side special cases are the `after/plugin` compatibility handling described in
section 7, pre-sourcing `ftdetect/` for lazy filetype triggers (section 6), and explicit sourcing
for package paths whose literal `$`/glob characters Neovim's native runtime lookup cannot resolve
(section 6).

---

## 3. Public API

The public interface consists of Lua functions.

The Lua API is the primary interface; `setup()` registers no user command.
`require("yap.extras").setup()` opts in to the optional `:YapStatus`, `:YapSync`, `:YapUpdate`,
`:YapClean` and `:YapReload` commands (`use_command` defaults to `true`; `{ use_command = false }`
opts out).

### `setup(specs, opts?)`

Register plugin specifications and configure the runtime.

```lua
require("yap").setup({
  { "nvim-lua/plenary.nvim" },
  {
    "nvim-telescope/telescope.nvim",
    dependencies = {
      "nvim-lua/plenary.nvim",
    },
    cmd = "Telescope",
  },
})
```

Responsibilities:

- Normalize specifications.
- Determine installation names and package types.
- Register lazy-loading triggers.
- Make installed `start` and `opt` packages available through Neovim's package mechanism.
- Avoid unnecessary network and filesystem operations.
- Roll back partial plan state and `packpath`/`runtimepath` edits if compilation or plan application
  fails, leaving any previously committed plan active.

`setup()` should be safe to call during ordinary Neovim startup.

It should not perform remote Git operations.

### `sync(opts?)`

Synchronize the installed plugins with the declared specifications.

Responsibilities:

- Install missing plugins.
- Resolve dependencies.
- Update installation metadata only when HEAD satisfies the declared constraint.
- Update the lockfile.
- Remove stale temporary installation directories.
- Treat the locked revision as authoritative: report a checkout/lock mismatch instead of rewriting
  or relocating it; report failures per plugin while persisting successful installs.

### `update(names?, opts?)`

Update installed plugins according to their declared revision constraints.

The operation should preserve the previous working installation when an update fails.

It also installs missing plugins, supports `offline`, `force`, `force_pin` and
`target = "lockfile"` (revert to the recorded revision; skips self-update), and leaves local
modifications and untracked files alone on a same-revision update unless tracked files are
missing, in which case it repairs the checkout. `names` must be an array of plugin-id strings;
`update(opts)` is accepted for an option-only table, `update({})` is a no-op, and mixed
name/option tables are rejected. An opt-in `confirm_ui = true` (setup or per call) replaces the
legacy `vim.fn.confirm` prompt with a `vim.pack.update`-style confirmation buffer (`:write`
accepts, `:quit` cancels, `]]`/`[[` navigate pending items); default behavior is unchanged.

When yap itself was installed as a git clone (the documented layout), `update()`
can fast-forward yap's own checkout when `self = true` is opted in, but only from a
clean tree on the default branch and only when the move is a true fast-forward;
ahead/diverged and other non-fast-forward states are reported and skipped.
Self-update is skipped by default.

### `clean(opts?)`

Remove installed plugins no longer present in the desired specification.

Only yap-managed installations are eligible for removal. The API is destructive by
default; `dry_run = true` previews the removals without deleting anything.

### `status()`

Return information about the current installation state.

Possible information:

- Installed plugins, local checkouts, and their states (ok, mismatch, missing, unmanaged,
  unlocked, error, local).
- Lockfile source/revision mismatches and stale lock entries.
- Failed installations and invalid checkouts.
- yap's own offline checkout state (`up-to-date`, `behind`, `ahead`, `diverged`, `dirty`,
  `off-branch`, `no-remote-ref` or error), reported by default even though self-update is opt-in.
- Warnings for manifest missing/invalid/stale conditions, temp/backup leftovers and orphan
  directories.
- Summary counts, plus the resolved package root and lockfile path.

The API is offline (no fetch) and should return structured Lua data rather than requiring users to
parse command output. Neovim's built-in `:checkhealth yap` renders the same diagnostics through
`vim.health` without adding any startup require; `yap.health` is loaded only on demand.

---

## 4. Plugin Specifications

The specification is a Lua table.

The first positional value is the repository identifier.

```lua
{
  "author/repository",
  name = "optional-name",
  dir = "optional-install-directory",
}
```

### Supported fields

| Field | Purpose |
|---|---|
| `[1]` / `url` | Repository URL or identifier |
| `name` | Plugin identity, lockfile key and install directory name |
| `dir` | Local checkout loaded in place; never installed or updated |
| `branch`, `tag`, `commit` | Git revision (`commit` > `tag` > `version` > `branch`) |
| `version` | Semver range; greatest matching tag |
| `pin` | Exclude from `update()` unless `force_pin` |
| `lazy` | `false` forces eagerness; a trigger makes the plugin lazy |
| `dependencies` | Plugin ids activated before the dependent |
| `after` | Additional load-ordering dependencies |
| `event`, `cmd`, `ft`, `keys` | Lazy triggers: string, list, or `fun(plugin, values)` |
| `module` | Explicit Lua/C module trigger(s); `false` disables auto-require |
| `init` | Runs synchronously inside `setup()`, before anything loads |
| `opts` | Passed to `require(main).setup(opts)` unless `config` is given |
| `config` | `function`, or `true` for the default `setup(opts)` |
| `main` | Module for `opts`/`config = true` (defaults to plugin id) |
| `build` | Shell command, `:` command, `.lua` file, list or function run in the checkout |
| `dev`, `dev_path` | Use a local development checkout |
| `enabled`, `cond` | Boolean or function; a false verdict skips loading and installation |
| `priority` | Eager load order, higher first (default `50`) |
| `silent` | Suppress non-fatal warnings/diagnostics attributable to this plugin |
| `data` | Arbitrary user data passed through to the plugin table |

`dir`, `dev`, or a `[1]` starting with `/`, `~` or `.` is a local checkout loaded in place and
never installed or updated. A spec without a trigger is eager (`start`); one with a trigger is
lazy (`opt`), unless `lazy = false`.

This is a deliberately limited subset inspired by common plugin manager specifications.

It is not intended to be a drop-in replacement for lazy.nvim.

### Specification policy

- Unknown fields are ignored. Known lazy.nvim fields with no equivalent (`optional`, `import`,
  `specs`, `submodules = false`) are reported once per field per compile unless `silent = true`
  (`optional = false` already matches yap and is accepted silently); `config = { ... }` is
  rejected with a migration hint.
- Names must be stable and unique, with no path separators, whitespace, Vim glob metacharacters,
  or reserved `.yap-tmp-`/`.yap-old-` markers.
- Installation identity must not depend on the current directory layout.
- `silent = true` suppresses non-fatal diagnostics and warnings attributable to the plugin
  (compile diagnostics such as unsupported fields, missing `after` targets, dropped key options,
  local build warnings and failed trigger functions, plus runtime missing-plugin, init/config/
  enabled/cond/load and command-dispatch warnings). Fatal validation errors still raise.
- `opts` merging and implicit configuration conventions are not required.
- Function serialization is not supported.

### Type contract and validation policy

The user-facing contract is described with LuaCATS in annotation-only `lua/yap/types.lua`
(`YapSpec` and trigger/key/event types, `YapSetupOpts`/`YapExtrasOpts`, `YapPluginView`,
`YapCompiled`/`YapEntry`/route tables, and internal `YapLoadRecord`/`YapLoader`). The module is
never required at runtime, so the startup require graph remains `yap`, `yap.spec`, `yap.plan`.
The offline static audit resolves annotation type references and rejects runtime code or
`require()` of annotation-only modules.

Because typed specs are expected to follow that contract, compile may skip exhaustive runtime
type checks for documented scalar fields (for example `init`, `opts`, `main`, `cond`, `enabled`,
`lazy`, `submodules`, `priority`, and top-level scalar triggers). It still validates security and
integrity invariants: NUL/control bytes in names, paths and trigger strings; path layout and
reserved `.yap-tmp-`/`.yap-old-` ids; package-name/glob/metacharacter rules; duplicate ids and
dependency cycles; Git ref/commit/semver constraints; and lazy.nvim compatibility edge shapes
(`keys` string/array, `mode = ""`/`mode = {}`, `rhs = false`/`vim.NIL`, `config = true` + `opts`,
`build = false`/empty lists, sparse/map-shaped fields). Trigger validation and normalization are
fused into one pass, and deterministic early checks run at compile time: key `mode` values are
validated against Vim mode shortnames, and event names are checked against a canonical event
table (the intersection of supported Neovim event lists) with the running Neovim event list as
fallback for newer/older events (allowing `"User <pattern>"` custom patterns and synthetic
`VeryLazy`). Invalid modes or unknown events therefore fail during compile rather than during
plan application. Malformed relaxed scalar
fields are handled safely: non-function `init` is ignored, malformed `opts` does not trigger
implicit config, non-string `main` falls back to manifest/auto-main discovery, malformed
`cond`/`enabled` stay truthy-enabled, malformed `lazy` behaves like the default, non-number
`priority` normalizes to `50`, and malformed top-level scalar triggers register no route.
Malformed function-trigger returns still produce deterministic compile diagnostics.

### Precomputed plan metadata and rollback scope

`setup()`/`annotate()` and `build_plan()` precompute static metadata used repeatedly on the load
path: managed install paths and special-path/native-runtime flags, per-entry plugin-view lazy
verdicts and opts/manifest-main kinds, and key-route groups with canonical group ids, static
no-op/rhs verdicts, and immutable declared/loader map-option bases. Direct `build_plan` callers
with manually built entries retain runtime fallbacks for these fields. Rollback snapshots are
lazy: empty preload/init/ftdetect/pending/replay/rtp maps are not copied, only loader records that
can mutate during a plan run are deep-copied, and existing maps/arrays are restored in place.
This does not weaken rollback: a failed `setup()`/`reload()` still restores every yap-owned
trigger, keymap, command-stub, module-searcher, loader-record and option edit described above.

---

## 5. Package Layout and Native Semantics

yap uses Neovim's native package layout.

```text
pack/
  yap/
    start/
      plugin-a/
      plugin-b/
    opt/
      plugin-c/
      plugin-d/
```

### `start`

Non-lazy plugins are installed under `start`.

Neovim handles their normal startup loading.

For ordinary paths yap does not manually source their `plugin/` or `after/plugin/` files; package
paths containing `$` or glob bracket/brace characters that Neovim's native lookup cannot resolve
are sourced explicitly (section 6).

### `opt`

Lazy plugins are installed under `opt`.

They are activated using Neovim's `:packadd`.

```lua
vim.cmd.packadd("plugin-c")
```

The loader must not replace this with manual runtimepath manipulation or a custom plugin loader.

### Why this distinction matters

Neovim already provides:

- Package discovery.
- Runtimepath registration.
- `plugin/` loading.
- `ftdetect/` handling.
- Startup `after/plugin` processing.
- Optional package activation.

yap should preserve these existing semantics rather than creating another implementation.

### Native `start` scan limitations

Neovim's native startup scan loads every installed package under `start/` in
directory-name order. yap deliberately does not reorder or replace that scan, so
plugin `config` hooks for eager managed plugins still run dependency-first, but
their `plugin/` scripts do not: if managed `start` plugin `aparent` depends on
managed `start` plugin `zdep`, Neovim sources `aparent`'s scripts before
`zdep`'s. Make the dependent lazy (so yap activates it from `opt/` with its
dependencies first) or use a local `dir` spec (whose runtimepath order yap
controls) when `plugin/` source order matters.

For the same reason, a managed plugin already installed under `start/` is still
sourced by Neovim when its spec is disabled with `cond = false` or
`enabled = false`. yap skips its triggers, `init`, `config`, and install/update
work, and does not mutate the package layout during startup; preventing the
native scan would require moving the checkout out of `start/` or taking over
plugin loading. Disabled lazy plugins live under `opt/` and are never activated.

### Startup `config` timing

The normal startup contract is load-relative rather than tied to a fixed startup phase: `init` runs synchronously inside
`setup()`, after trigger routes are registered and before any plugin is loaded or sourced, so
events, commands, filetypes, keys and colorscheme selections made from `init` are routed normally;
`config` runs only after the plugin's own `plugin/` and `after/plugin/` files have been sourced,
and before the first startup buffer is entered. Eager `config` callbacks
run from yap's `after/plugin/yap.lua`, which Neovim sources in the after/plugin round: every
startup `plugin/` and `after/plugin/` script is loaded by then, and a handler `config` registers
(`BufEnter`, `WinEnter`, ...) still sees `nvim <file|dir>`'s startup buffer. Guards for runtime
scripts sourced in the `plugin/` round, such as netrw's, belong in `init`.

This keeps `config` post-load for both eager and lazy specs: a lazy trigger runs `config` after
`:packadd`, and with `loadplugins` disabled before `setup()` yap loads and configures inside
`setup()` in the same `plugin/` -> `after/plugin/` -> `config` order. Running eager `config`
inside `setup()` before `plugin/` (the vim-plug and vim.pack startup path) would make `config`
pre-load for eager specs and post-load for lazy ones, and break configs that use commands or
globals defined by `plugin/`. lazy.nvim's per-plugin `plugin/` -> `config` -> `after/plugin/`
order requires taking over startup sourcing; yap keeps native loading and accepts the later
placement. Config that must precede `plugin/` files belongs in `init`.

A module `require()` during `init` that activates a plugin is the exception to the deferred
`config` placement: to make the require return a configured plugin, yap sources that plugin's
`plugin/` and `ftdetect/` early (local and `opt/` packages; the main 'runtimepath' entry is
hidden until the startup hook so Neovim's plugin phase does not source it again) and runs
dependency `config` hooks before the dependent's `config`. The plugin's `after/plugin/` files are
still left to Neovim's after/plugin pass, so on this early require path `config` can run before
`after/plugin/`. A dependency tree containing a managed `start/` package cannot be early-sourced
without double native sourcing, so its hooks stay deferred to the startup finalizer; this keeps
native sourcing exactly-once and dependency-first `config` order.

`setup()` appends `<yap>/after` to 'runtimepath' during startup. `after` directories are scanned
last by the plugin phase, and `:packadd` inserts a package's directories before the first existing
after entry, so the hook follows the plugins Neovim starts or yap activates during the round. This
is best-effort, not a hard "last after/plugin" guarantee: a later 'runtimepath' edit or `:packadd`
after the pass can source more scripts. The VimEnter finalizer is a safety net for startup
sequences that never source the hook (`loadplugins` disabled after `setup()`, or the directory
missing from 'runtimepath'). If `loadplugins` is turned off after `setup()`, Neovim never sources
native start packages; the finalizer still runs their `config` once.

The experimental `startup_takeover` option has been removed from core. yap never disables
Neovim's native plugin pass itself; the default contract above is the only loading mode.

### Reload and startup trigger replay

`reload()` refreshes trigger routes with the shared load state. Loaded plugins stay loaded; plugins
whose previous load failed or was missing get one fresh attempt (so `sync()` followed by `reload()`
can recover them), and pending startup loads whose spec became disabled or was removed are dropped
without running their old `config`: their 'runtimepath' additions and queued trigger replays are
cleaned up and their load record is cleared, so a later reload that re-enables the spec can load
and configure it again. `init` runs at most once per plugin id per process and `User
VeryLazy` is emitted at most once per process, including across reloads.

`setup()` and `reload()` are transactional with respect to plan state: if compilation or plan
application fails, newly added trigger augroups, keymaps, command stubs, module preloads/searcher
state, loader records and yap-owned `packpath`/`runtimepath` edits are rolled back, and the
previously committed plan (if any) remains active (with `get_compiled()` unchanged). Option
rollback restores only entries yap added or removed, preserving edits made by user hooks.
Arbitrary hook/plugin side effects (sourced files, commands, globals, `package.loaded`, emitted
`VeryLazy`) are not reverted. Deferred command proxies, their VimEnter autocmds and queued calls
created by a failed plan are removed, without disturbing proxies or queued calls from the previously
committed plan. If a failed plan partially runs hooks or early-sources `plugin/` files for a plugin
that was already pending in the old plan, rollback keeps that old pending record's hook and sourcing
progress so the old plan's finalizer does not run its `config` or source its files a second time;
the new plan's own hook side effects still remain.

An event or key trigger that fires during `init.lua` activates the plugin with the startup-safe
`:packadd!` path and defers its replay (event handlers, declared key rhs, or plugin mapping) until
yap's startup hook, after Neovim has sourced the plugin's `plugin/` and `after/plugin/` files. This
keeps plugin scripts exactly-once while ensuring the replayed operation sees the plugin's commands
and handlers. For a `colorscheme` selection during `init.lua`, the plugin's `plugin/` and `ftdetect/`
files are sourced before `colors/<name>`, and the main 'runtimepath' entry is temporarily hidden
until after the colorscheme command so Neovim's plugin phase does not source them a second time;
the entry is restored before `config` runs (later module requires from that pending plugin restore
the entry just for the lookup, then hide it again). `config` still waits for the startup hook, so
it remains load-relative. Active `pack/*/start/` colorschemes are detected through
`nvim_list_runtime_paths()` (which includes start packages before `packloadall`) and win over lazy
duplicates without early-sourcing their `plugin/` files, so they are sourced natively once. A
`FileType` trigger fired during `init.lua` gets one replay (the deferred dispatch replay), not a
second finalizer refire. Startup commands captured before the plugin phase use a temporary proxy
that deletes itself once the invocation is recorded, so plugin `exists(':Cmd') == 0` guards and
`:command` without `!` see the name as undefined and define it; the captured call replays at
VimEnter.

---

## 6. Lazy Loading

Lazy loading is implemented by registering triggers that activate an `opt` package.

Supported trigger types:

- Events.
- Commands.
- Filetypes.
- Keymaps.

`event`, `cmd`, `ft`, and `keys` values may also be functions `fun(plugin, values)` that return a
trigger list or string; they are evaluated once during setup/compile with the plugin table and an
empty base list. The field's presence keeps the plugin lazy even if the function returns an empty
list.

A trigger should activate the plugin and then allow the original operation to proceed.

### Filetype detection

A lazy `ft` trigger may depend on a filetype that the plugin itself defines in `ftdetect/`. Its
files are not on 'runtimepath' before activation, so detection would never fire the trigger. For
enabled, still-pending lazy specs with an `ft` trigger, yap pre-sources the plugin's `ftdetect/`
files during `setup()` inside the `filetypedetect` augroup, matching lazy.nvim. Activation sources
the same files again (`:packadd` for managed packages, the local-dir load for `dir` entries);
exactly-once execution of arbitrary detection scripts is not guaranteed.

`ft` values use Neovim FileType autocmd pattern semantics: comma-separated alternatives
(`"lua,vim"`) and globs (`"lua*"`) are matched in addition to exact filetype names.

### Paths, escaping and module auto-loading

`pack_dir` is expanded (`~`), normalized, and if relative made absolute once when `setup()` runs;
`reload()` keeps that anchored root even if the working directory changes. A `pack_dir` containing
`$`, `#`, `%`, commas, backticks or glob metacharacters is escaped when yap adds its `site`
directory to 'packpath' and when it updates 'runtimepath' (as is yap's own `<root>/after` hook
path).

Package directories are treated literally when yap sources `plugin/`, `ftdetect/` and
`after/plugin/` files and when it updates 'runtimepath': `$`, `#`, `%`, commas, backticks and glob
metacharacters are escaped. This covers both local `dir`/`dev` checkouts and managed installs under
a special-character `pack_dir`. When a package directory contains `$`, backticks or glob
bracket/brace characters (`[`, `]`, `{`, `}`) that Neovim's native lookup cannot resolve, yap
explicitly sources its `plugin/`, `ftdetect/` and `after/plugin/` files for both local and managed
packages instead of relying on the native pass.

Neovim's own runtime-file lookup still expands `$VAR` in 'runtimepath' entries and can fail to
resolve entries containing `$` or glob bracket/brace characters, so runtime files Neovim resolves
itself (such as `:colorscheme`, module `require()`, and `nvim_get_runtime_file`) are not reliably
available from such a directory; yap's explicit sourcing of those three directories is unaffected.
This also applies to eager/init-time plugins whose `init`/`config` or lazy module auto-load relies
on Neovim's native lookup: use a path without `$` or glob bracket/brace characters when native
`require()`/`:colorscheme` resolution from the plugin directory is required.

Requiring a module provided by an unloaded lazy plugin auto-loads the plugin for `.lua`,
`init.lua`, `.so` and `.dll` modules under `lua/`. Candidate plugins are ordered by normalized
plugin-name match priority and then deterministic id, preferring Lua providers over C libraries
and the native platform extension when both exist. A plugin with `module = false` opts out;
requiring a module that only such a plugin provides raises an explicit error naming the plugin
instead of auto-loading it.

### Activation sequence

1. Resolve the requested plugin.
2. Activate its dependencies first.
3. Execute `:packadd` for the target plugin.
4. Apply the `after/plugin` handling described below.
5. Mark the activation request as completed within yap's own runtime state.

The runtime state is only for yap's trigger and dependency management.

It must not attempt to reconstruct Neovim's internal package-loading state.

### Dependencies

Dependencies are activated before their dependents.

An inline dependency of a disabled plugin shares its parent's `enabled`/`cond` verdict:
when every parent of an inline-only dependency is disabled, the dependency is not loaded or
installed either, matching lazy.nvim's removal of dependency fragments. A dependency that is
also declared at top level, or reachable through another active parent, keeps its own verdict.

Circular dependencies should be detected and reported.

The manager should not silently accept dependency cycles.

### Ordering

Dependency ordering is guaranteed.

The relative ordering of independently triggered optional plugins is not globally guaranteed.

yap does not promise a deterministic ordering between unrelated lazy-loading events.

---

## 7. `after/plugin` Handling

This is a deliberate exception to the otherwise native loading model.

### Background

Neovim treats `plugin/` and `after/plugin/` as separate loading phases.

`packadd` activates an optional package and loads its normal plugin scripts, but does not provide a general guarantee that the package's `after/plugin` scripts will be executed immediately.

The normal startup after-pass is a separate mechanism.

Consequently, an optional plugin activated after that pass may have its `plugin/` scripts loaded without its corresponding `after/plugin` scripts being executed.

This is the behavior yap needs to account for.

### Policy

**`start` packages are delegated to Neovim** (except literal special-character paths that
Neovim's runtime lookup cannot resolve; see section 6).

**`opt` packages receive per-plugin `after/plugin` handling when activated.**

The loader should:

1. Execute normal `:packadd`.
2. Handle the activated plugin's own `after/plugin` scripts.
3. Complete the activation request.

The implementation must not replace `packadd` or implement a general-purpose plugin loader.

### Exactly-once execution is not guaranteed

yap does not claim to determine exactly whether Neovim's startup after-pass has already executed a particular script. It keeps a small best-effort startup-phase tracker in `lua/yap/plan.lua`: `SourcePre`/`SourcePost` autocmds watch `plugin/` and `after/plugin/` paths and maintain `after_started`, `plugin_depth` and `after_depth` (cleared at `VimEnter`, and bypassed when `loadplugins` is off or startup has already finished). That tracker only classifies the current startup window (`before`, `plugin_round`, `after_round`, `post`) to decide whether activation may rely on Neovim's native pass or must source/restore files itself; it does not prove which individual scripts Neovim has sourced.

An optional package's `after/plugin` script may therefore still execute more than once in some startup sequences, and exactly-once `after/plugin` execution is not guaranteed.

This is an intentional trade-off.

Reasons:

- Plugin scripts can and often do provide their own `g:loaded_*` guards.
- Arbitrary script side effects cannot be reliably analyzed by a plugin manager.
- Tracking Neovim's internal loading state exactly introduces complexity and fragile assumptions; the phase tracker is deliberately best-effort.
- Exact coordination with the startup after-pass is not worth expanding the manager's responsibilities.

### Ordering guarantees

yap guarantees neither:

- A global ordering among unrelated optional plugins' `after/plugin` scripts.
- A particular interleaving of `plugin/` and `after/plugin/` scripts across independently activated optional plugins.
- Exactly-once execution of `after/plugin` scripts.

Dependencies are activated before dependents, but this does not imply a global after-script ordering guarantee.

### Implementation constraint

The implementation must avoid accidentally re-running every installed plugin's `after/plugin` scripts when activating one optional plugin.

The handling should be scoped to the activated package.

The per-package handling and startup-phase tracker in `lua/yap/plan.lua` stay scoped to the activated package; they do not re-run every installed plugin's `after/plugin` scripts.

---

## 8. Lockfile

yap maintains its own lockfile.

The lockfile records the desired reproducible installation state.

It should be independent of the runtime package state.

### Stored information

At minimum:

- Plugin identity (`plugins[id]`).
- Repository URL (`src`).
- Resolved revision (`rev`).
- Relevant revision constraints (`version`, `branch`, `tag`, `commit`, `pin`).
- Top-level format version (`version = 1`).
- Installation metadata required for reproducible synchronization.

The lockfile should not store:

- Runtime loaded state.
- Whether a plugin's `after/plugin` scripts have executed.
- Serialized Lua functions.
- Runtime trigger state.

### Principles

- Lockfile changes should be deterministic.
- Updates should only modify relevant entries.
- The lockfile should be suitable for version control.
- Runtime state must never be inferred from lockfile contents.
- Writes are atomic and guarded against overwriting a lockfile changed on disk since it was read.
- `sync()` treats the locked revision as authoritative: an installed checkout whose HEAD differs
  from the locked revision, or a newly declared constraint HEAD does not satisfy, is reported as a
  failure and neither moved nor re-locked. Missing/stale metadata is repaired only when HEAD
  satisfies the constraint, and a changed source triggers reinstall. `update()` advances revisions
  (or restores them with `target = "lockfile"`).

---

## 9. Installation and Update Behavior

Installation should be robust without complicating the runtime path.

A typical installation:

1. Clone into a temporary directory.
2. Checkout the requested revision.
3. Run any explicitly supported installation preparation.
4. Verify the resulting repository state.
5. Move the completed directory into its final location.
6. Update the lockfile.

A failed operation should leave the previous installation intact.

Builds run only for managed plugins during `sync()`/`update()`, in the temporary checkout before
replacement. An explicit build string (shell command, `:` Ex command, or `.lua` file resolved
relative to the checkout), list, or function runs with the checkout as `cwd`; `.lua` files and
functions receive the full spec-derived plugin table (with `dir` pointing at the temporary
checkout, plus `offline` for the current operation) and a prepared 'runtimepath'. Shell build
commands use `$SHELL`, then `'shell'`, then `sh` (with `/c` for `cmd.exe`). Omitted `build`
auto-detects `build.lua` then `build/init.lua`; `build = false` or an empty list disables builds.
Optional LuaRocks/rockspec support is not part of core: the opt-in `yap.extras.rockspec` module
can be wired as a build function and runs `luarocks make` via argv list into a checkout-local tree
(default `deps_mode = "none"`, offline forces `none`) before exporting modules under `lua/`.
Preparing a
`:` command sources the checkout's `plugin/`/`ftdetect/` files, then restores 'runtimepath' and
unloads Lua modules loaded from the temporary checkout; other sourced side effects (commands,
mappings, autocommands, globals, jobs) remain for the session. Local `dir`/`dev` checkouts never
run builds; an explicit build warns unless `silent = true`. A failed build aborts the swap,
preserves the previous installation, and does not prevent other plugins in the same operation from
completing.

### Git behavior

- Clone complete repositories and submodules (no shallow, partial or promisor clones): lazy
  fetching makes installs and lockfile restores depend on the remote staying reachable, and a local
  update clone of a partial checkout can lose its promisor config and unpack no files.
- Avoid unnecessary network operations.
- Do not fetch remote state during ordinary startup.
- Resolve the final revision during synchronization.
- Keep Git operations independent of plugin activation.

Parallel Git operations can be added later if measurements justify the complexity.

---

## 10. Performance

Runtime performance is a primary design constraint.

### Startup path

Avoid:

- Network operations.
- Git revision checks.
- Recursive repository scans.
- Runtime-plan serialization.
- Persistent runtime caches.
- Unnecessary filesystem metadata checks.
- Repeated specification normalization.
- General-purpose compatibility layers.

The startup path should primarily consist of:

- Loading yap.
- Reading the declared specifications.
- Registering triggers.
- Allowing Neovim to handle native packages.

The hot require path is limited to `yap`, `yap.spec` and `yap.plan` (enforced by the startup
audit); cold modules such as installer, git, lock, manifest, diag, dispatch and optional
confirm_ui/rockspec integrations load lazily. `make perf-audit` separately guards
cold-start compile/setup/plan timings and scaling with generous offline budgets.

### Caching

No runtime cache is required initially.

In particular, do not introduce:

- Serialized Lua callbacks.
- `string.dump()`-based caches.
- Persistent runtime plans.
- Partial specification caches.

Caching should only be introduced after profiling demonstrates a meaningful benefit.

`vim.loader` is an independent Neovim facility and is not a dependency of yap.

---

## 11. Error Handling

Errors should be explicit and actionable.

Examples:

- Invalid repository specification.
- Duplicate plugin identity.
- Missing dependency.
- Circular dependency.
- Clone failure.
- Checkout failure.
- Invalid lockfile or lock revision/source mismatch.
- Missing installation directory.
- Failed activation or build.

An activation failure should not silently mark a plugin as successfully loaded.

The manager should distinguish:

- Installed.
- Missing.
- Activation requested.
- Activation completed.
- Activation failed.

These are yap's own operational states, not claims about Neovim's internal loader state.

---

## 12. Testing

Testing should focus on observable behavior and native integration.

### Package semantics

- `start` plugins are discovered and loaded by Neovim.
- `opt` plugins are activated through `packadd`.
- `packadd!` behavior is not accidentally replaced.
- Runtimepath behavior remains consistent with Neovim.

### `after/plugin`

Test:

- An optional plugin activated before the normal startup after-pass.
- An optional plugin activated after the normal startup after-pass.
- An optional plugin activated during startup callbacks.
- Multiple optional plugins activated independently.
- Plugins with and without `g:loaded_*` guards.
- Repeated activation requests.
- A plugin whose `after/plugin` scripts depend on another plugin.

Tests should document the intentionally unspecified ordering and duplicate-execution behavior.

### Lazy triggers

- Event activation.
- Command activation.
- Filetype activation.
- Keymap activation.
- Dependency activation.
- Circular dependency detection.
- Repeated trigger invocation.

### Installation

- Fresh installation.
- Update.
- Failed clone.
- Failed checkout.
- Interrupted installation.
- Cleanup.
- Lockfile consistency.

### Performance

Measure:

- `require("yap")` cost.
- `setup()` cost.
- Trigger registration cost.
- First activation cost.
- Repeated activation cost.

Performance regressions should be measured rather than addressed with speculative caching.

---

## 13. Development Priorities

Implementation should proceed in this order.

1. Specification normalization.
2. Installation directory and identity handling.
3. Installer and lockfile.
4. Native `start` / `opt` placement.
5. `packadd`-based activation.
6. `after/plugin` compatibility handling.
7. Dependencies.
8. Lazy triggers.
9. Status reporting.
10. Performance measurement and optimization.

Avoid implementing advanced features before the basic package semantics are reliable.

---

## 14. Summary

yap is a thin declarative wrapper around Neovim's native package system.

Its most important architectural decision is to preserve the distinction between `start` and `opt`:

- `start` belongs to Neovim.
- `opt` is activated through `packadd`.
- Lazy loading is trigger registration around `packadd`.
- `after/plugin` receives limited, per-optional-plugin compatibility handling.
- Exact-once execution and global ordering are deliberately not guaranteed.

The guiding principle remains:

**Use the existing machinery. Add only the minimum coordination needed to make it practical.**

## 15. Future Work: Installation-Time Maximalism

The installation and synchronization path is allowed to be substantially more complex and expensive than the runtime path.

**Runtime simplicity takes priority over installation simplicity.**

The goal is to move as much work as possible out of Neovim startup and plugin activation.

Potential future improvements:

- Precompute plugin metadata and package layout.
- Validate plugin specifications and repository structure during installation.
- Detect incompatible or conflicting plugin layouts.
- Resolve and record dependency information ahead of time.
- Generate manifests for files and directories that would otherwise require runtime discovery.
- Perform expensive filesystem inspection and validation during synchronization.
- Precompute information required for efficient activation.
- Detect broken installations before Neovim starts.
- Optimize package placement and metadata for minimal runtime filesystem operations.

These are future optimization opportunities, not requirements for the initial implementation.

There is no strict limit on installation-time CPU usage, I/O, filesystem operations, or implementation complexity when they produce a meaningful improvement in runtime simplicity, predictability, or performance.

The guiding principle:

**Spend complexity during installation so that runtime execution has as little work and as few decisions as possible.**
