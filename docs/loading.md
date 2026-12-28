# Loading Model

yap keeps Neovim's native `start`/`opt` package layout and `:packadd` activation. This document
describes how eager and lazy plugins load, startup timing, triggers, auto-require, colorscheme
handling and reload behavior. See [design.md](design.md) for the rationale and
[known-differences.md](known-differences.md) for intentional differences from lazy.nvim.

```text
pack/yap/start/<name>   eager plugins; Neovim's startup phases source them
pack/yap/opt/<name>     lazy plugins; activated with :packadd
```

`start` packages belong to Neovim; yap never sources their files by hand (except documented
special-character paths). `opt` packages are activated with `:packadd`; `after/plugin` is handled
explicitly, with documented exceptions for lazy `ftdetect/` pre-sourcing and special-character
paths.

## Startup timing

- `init` runs synchronously inside `setup()`, after triggers/handlers are registered and before
  Neovim sources anything from the startup plugin round (so events, commands, filetypes, keys and
  colorscheme selections made from `init` are routed); eager `config` runs from yap's
  `after/plugin` hook. In normal startup the contract is load-relative: `config` runs only after
  its own `plugin/` and `after/plugin/` files are sourced, and before the first startup buffer is
  entered. At startup that lands after the whole native `plugin/` and `after/plugin/` pass, so it
  is later than lazy.nvim's per-plugin order and after other plugins' `after/plugin/` scripts; it
  is best-effort, not a guarantee against `:packadd` or `'runtimepath'` edits after that pass.
  `init` is the early slot for state that `plugin/` scripts read. A `require()` during `init`
  that activates a plugin sources its `plugin/` early and runs dependency `config` hooks first
  (with the main `'runtimepath'` entry hidden until the startup hook to avoid double sourcing);
  its `after/plugin/` files still run in Neovim's after/plugin pass.
- When `setup()` is called after startup, both run immediately. With `loadplugins` disabled
  before `setup()`, yap loads and configures during `setup()` in the same `plugin/` ->
  `after/plugin/` -> `config` order. Disabling `loadplugins` after `setup()` disables Neovim's
  native sourcing entirely; the VimEnter finalizer still runs `config` once, without those
  files ever being sourced.
- `setup()` appends `<yap>/after` to `'runtimepath'` during startup. `after` directories are
  scanned last by the plugin phase, and `:packadd` inserts a package's directories before the
  first existing after entry, so the hook follows the plugins Neovim starts or yap activates
  during the round. This is best-effort, not a hard "last after/plugin" guarantee: a later
  `'runtimepath'` edit or `:packadd` after the pass can source more scripts. The VimEnter
  finalizer is a safety net for startup sequences that never source the hook (`loadplugins`
  disabled after `setup()`, or the directory missing from `'runtimepath'`). If `loadplugins` is
  turned off after `setup()`, Neovim never sources native start packages; the finalizer still
  runs their `config` once.
- Native `start` scan limitations: Neovim's startup scan loads every installed package under
  `start/` in directory-name order. yap deliberately does not reorder or replace that scan, so
  plugin `config` hooks for eager managed plugins still run dependency-first, but their `plugin/`
  scripts do not: if managed `start` plugin `aparent` depends on managed `start` plugin `zdep`,
  Neovim sources `aparent`'s scripts before `zdep`'s. Make the dependent lazy (so yap activates
  it from `opt/` with its dependencies first) or use a local `dir` spec (whose runtimepath order
  yap controls) when `plugin/` source order matters. A managed plugin already installed under
  `start/` is still sourced by Neovim when its spec is disabled with `cond = false` or
  `enabled = false`; yap skips its triggers, `init`, `config`, and install/update work, and does
  not mutate the package layout during startup. Disabled lazy plugins live under `opt/` and are
  never activated.

## Lazy triggers

- Lazy triggers activate dependencies first, then `:packadd` the plugin, then handle that
  plugin's `after/plugin` scripts. Once a plugin loads (by any path), its key triggers and
  command stubs are removed before its files are sourced, so they cannot shadow mappings or
  `exists(':Cmd')` checks the plugin itself uses; a declared key `rhs` becomes a regular mapping
  with the entry's map options (`desc`, `silent`, `nowait`, `noremap`, `remap`, `expr`,
  `script`, `replace_keycodes`, `unique`). Duplicate bindings for the same effective key/mode/ft
  within one plugin are last-win. Trigger maps honor `desc`, `silent`, and `nowait`. Pressing a
  trigger replays the key after loading, so the declared mapping (including `expr` results) or a
  mapping the plugin installed handles it; deferred replays preserve the pending count, register,
  and operator.
- For a lazy `ft` trigger, yap pre-sources the plugin's `ftdetect/` files during `setup()` so
  filetypes the plugin itself defines can fire the trigger (lazy.nvim does the same). Activation
  sources those files again (`:packadd` for managed packages, yap's local load for `dir`
  entries), so detection scripts may run twice; exactly-once execution of arbitrary plugin
  scripts is not promised.
- `after/plugin` handling is intentionally scoped and best-effort: exact-once execution across
  every possible startup sequence is not promised (see `docs/design.md`).
- Function triggers are evaluated when specs are compiled (and again on `reload()`), with the
  lazy.nvim calling convention `fun(plugin, values)`: `values` starts as an empty list, and the
  function may return a trigger table/string or mutate `values` and return nil. A trigger field
  present as a function keeps the plugin lazy even when the returned list is empty.

## Auto-require and colorscheme loading

- Requiring a Lua or C module provided by an unloaded plugin (`lua/<module>.lua`,
  `lua/<module>/init.lua`, or `lua/<module>.so`/`.dll`) loads that plugin automatically, like
  lazy.nvim. Candidate plugins are tried in normalized-name priority order, then deterministic id
  order, preferring Lua providers over native libraries (and the native platform extension when
  both `.so`/`.dll` exist). Set `module = false` to opt out (requiring such a module raises an
  explicit error naming the plugin instead of loading it), or declare `module` explicitly for a
  module name that does not match the checkout layout.
- Selecting `:colorscheme <name>` likewise loads the first unloaded plugin that provides
  `colors/<name>.{lua,vim}`. Active `pack/*/start/` colorschemes win over lazy duplicates without
  early-sourcing their `plugin/` files.
- The install-time manifest precomputes module and colorscheme provider indexes for runtime lazy
  lookup, avoiding a package scan on the load path. Local checkouts and old manifests without
  these indexes use the runtime fallback.
- A module `require()` during `init` that activates a plugin sources that plugin's `plugin/` and
  `ftdetect/` early (local and `opt/` packages; the main `'runtimepath'` entry is hidden until
  the startup hook so Neovim's plugin phase does not source it again) and runs dependency
  `config` hooks before the dependent's `config`. The plugin's `after/plugin/` files are still
  left to Neovim's after/plugin pass, so on this early require path `config` can run before
  `after/plugin/`. A dependency tree containing a managed `start/` package cannot be early-sourced
  without double native sourcing, so its hooks stay deferred to the startup finalizer.

## Special-character paths

Package directories may contain `$`, `#`, `%`, commas, backticks and glob metacharacters; this
covers both local `dir`/`dev` checkouts and managed installs under a special-character
`pack_dir`. yap escapes them when sourcing `plugin/`, `ftdetect/` and `after/plugin/` files and
when updating `packpath`/`runtimepath`. When a package directory contains `$`, backticks or glob
bracket/brace characters (`[`, `]`, `{`, `}`) that Neovim's native runtime lookup cannot
resolve, yap explicitly sources its `plugin/`, `ftdetect/` and `after/plugin/` files instead of
relying on the native pass (for both local and managed packages). Neovim itself still expands
`$VAR` and can fail to resolve entries containing `$` or glob bracket/brace characters when
resolving runtime files from `runtimepath` (for example `:colorscheme`, module `require()` or
`nvim_get_runtime_file`), so runtime files Neovim resolves itself are subject to that limitation
for such paths (including eager/init-time plugins that rely on native lookup); yap's explicit
sourcing of those three directories is unaffected. Use a path without those characters when
native `require()`/`:colorscheme` resolution from the plugin directory is required.

## Reload and startup trigger replay

`reload()` refreshes trigger routes with the shared load state. Loaded plugins stay loaded; plugins
whose previous load failed or was missing get one fresh attempt (so `sync()` followed by `reload()`
can recover them), and pending startup loads whose spec became disabled or was removed are dropped
without running their old `config`: their `'runtimepath'` additions and queued trigger replays are
cleaned up and their load record is cleared, so a later reload that re-enables the spec can load
and configure it again. `init` runs at most once per plugin id per process and `User VeryLazy` is
emitted at most once per process, including across reloads.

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
files are sourced before `colors/<name>`, and the main `'runtimepath'` entry is temporarily hidden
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

## Differences from lazy.nvim startup

lazy.nvim sets `loadplugins = off` and sources every plugin itself, which silently changes what
Neovim's startup does: runtime plugins under `runtime/plugin/` — most visibly netrw — are never
sourced unless lazy loads them. yap keeps Neovim's native plugin load untouched, so those runtime
plugins load normally and only yap-managed packages are deferred. Two consequences when porting a
lazy.nvim config:

- Guards like `vim.g.loaded_netrw = true` that used to sit in a plugin's `config` function must
  move to `init` (or `init.lua` before the plugin round): `config` runs from the `after/plugin`
  round, after Neovim has already sourced `runtime/plugin/netrwPlugin.vim`, so there they are
  inert.
- Anything a lazy `config` used to install into the global state before other plugins' `plugin/`
  files loaded now needs `init` as well, for the same reason.

yap keeps `config` post-load without taking over Neovim's plugin loading. lazy.nvim runs each
plugin's `config` after its `plugin/` files and before the after/plugin pass (`plugin/` ->
`config` -> `after/plugin/`); yap runs `config` after the whole native after/plugin pass
(`plugin/` -> `after/plugin/` -> `config`). Both are before the first startup buffer, so handlers
registered in `config` see the startup buffer (`nvim .`, `nvim file`), unlike a `VimEnter`
callback. Traditional managers such as vim-plug run eager `config` even earlier, before `plugin/`
files are sourced; yap avoids that so configs can use commands and globals defined by `plugin/`.

The experimental `startup_takeover` option that would have disabled the native plugin pass has
been removed from core; there is no takeover mode. See
[known-differences.md](known-differences.md) for the complete list of intentional differences.
