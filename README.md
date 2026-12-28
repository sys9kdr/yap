# yap — Yet Another Packadd

A small Neovim package manager built directly on the native package mechanism.

yap keeps Neovim's `start`/`opt` split, activates lazy plugins with `:packadd`, and keeps its
own lockfile. It does no network or Git work during startup. It is designed as a deliberately
small subset of lazy.nvim's specification format: enough to be familiar, not enough to be a
compatibility layer.

Requires **Neovim 0.13+** (developed and tested on the latest stable release).

> **Experimental.** The public API and the spec format are not stable yet: they may change
> between commits without a deprecation cycle. Pin a revision if you depend on one.

- `start` packages belong to Neovim; yap never sources their files by hand (except documented
  special-character paths).
- `opt` packages are activated with `:packadd`; `after/plugin` is handled explicitly, with
  documented exceptions for lazy `ftdetect/` pre-sourcing and special-character paths.
- Installation, updates and the lockfile are explicit operations.

## Installation

There is no bootstrap step; put yap on `runtimepath` the same way you install any plugin.
For example, clone it into a package directory:

```sh
git clone https://github.com/<you>/yap \
  "${XDG_DATA_HOME:-$HOME/.local/share}/nvim/site/pack/yap/start/yap"
```

That layout makes yap itself an ordinary git checkout, so `require("yap").update()` fast-forwards
yap along with your plugins whenever its tree is clean and on the default branch (opt out with
`self = false`). Other states — dirty, off-branch, ahead, diverged, no-remote-ref — are reported
and skipped.

Then call `setup()` from `init.lua`:

```lua
require("yap").setup({
  { "nvim-lua/plenary.nvim" },
  {
    "nvim-telescope/telescope.nvim",
    dependencies = { "nvim-lua/plenary.nvim" },
    cmd = "Telescope",
    config = function()
      require("telescope").setup({})
    end,
  },
})

-- Optional: register the :Yap user command (use_command defaults to true)
require("yap.extras").setup()
-- To skip registering the command: require("yap.extras").setup({ use_command = false })
```

`setup()` only plans and registers triggers. It never clones, fetches or writes the lockfile.
Install missing plugins explicitly:

```lua
require("yap").sync()
```

The optional `:Yap sync` command does the same once you have registered it (see
[Commands](#commands)).

yap clones complete repositories and submodules (no partial/promisor clones), so installation,
update and lockfile restore do not depend on lazy-fetching missing blobs.

## Public API

The Lua API is the real interface; `setup()` registers no user commands. Opt in to the optional
`:Yap` command with `require("yap.extras").setup()`.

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
immediately.

`setup()` and `reload()` are transactional with respect to plan state: if compilation or plan
application fails, newly added trigger augroups, keymaps, command stubs, module preloads/searcher
state, loader records and `packpath`/`runtimepath` edits are rolled back, and the previously
committed plan (if any) remains active.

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
`confirm = true`, cancelling returns `{ cancelled = true, ... }`.

yap never clones during startup: after `git clone`-ing yap and declaring specs, run
`require("yap").sync()` (or `:Yap sync` after registering the optional command) once to populate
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
- `self = false` — skip the self-update check described under [Installation](#installation).

The report gains a `self` field describing what happened to yap itself (`up-to-date`, `updated`,
`failed`, `cancelled`, a `skipped-*` state such as `skipped-dirty`, `skipped-off-branch`,
`skipped-ahead`, `skipped-diverged`, `skipped-offline` or `skipped-no-remote-ref`, or absent when
yap was not cloned from a remote).

### `clean()`

Removes installations recorded in yap's own lockfile that are no longer declared. Directories
that yap did not install are never touched, even under the same package root.

Returns `{ removed = { "plugin-a" } }`.

### `status()`

Returns structured data without network access or `git fetch`:

```lua
{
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
  -- yap's own checkout state: up-to-date | behind | ahead | diverged | dirty | off-branch | no-remote-ref | error
  self = { state = "up-to-date", branch = "main", rev = "…" },
  summary = { total = 1, installed = 1, missing = 0, mismatch = 0, errors = 0, stale = 0 },
}
```

### `reload(specs?)`

Re-runs the last `setup()` (or the given specs) to refresh triggers and plans. Loaded plugins stay
loaded; a spec removed here is not unloaded. A failed `reload()` rolls back partial plan state
(yap-owned trigger groups, keymaps, command stubs, module preloads/loader state and option edits)
and keeps the previous plan active; arbitrary side effects from hooks/plugins that already ran
(sourced files, commands, globals, `package.loaded` entries) are not reverted.

## Options

```lua
require("yap").setup(specs, {
  pack_dir = vim.fs.joinpath(vim.fn.stdpath("data"), "site", "pack", "yap"),
  confirm = false,     -- ask before replacing installations (requires a UI)
  confirm_ui = false,  -- opt-in buffer confirmation UI for update/sync (requires a UI)
  offline = false,     -- never touch the network
  force = false,       -- skip update confirmation
  -- startup_takeover = false, -- EXPERIMENTAL opt-in takeover (see Loading model)
  dev = { path = "~/projects", patterns = { "my-org/" }, fallback = false },
})
```

`pack_dir` is the package root. Its parent layout must be `.../pack/<name>` so that yap can put
the corresponding `site` directory on `packpath` for `:packadd`. `~` is expanded and the path is
normalized; a relative `pack_dir` is made absolute when `setup()` runs, and `reload()` keeps that
anchored root even if the working directory changes later. Literal `$`, commas, `#`, `%`,
backticks and glob metacharacters in `pack_dir` are escaped when yap updates
`packpath`/`runtimepath` and sources files; see [Loading model](#loading-model) for the remaining
Neovim lookup limitations. The lockfile lives inside the package root (`<pack_dir>/yap-lock.json`):
installations and lock always sit together.

### Optional confirmation UI

Set `confirm_ui = true` in `setup()` (or per call in `update(..., { confirm_ui = true })` /
`sync({ confirm = true, confirm_ui = true })`) to opt in to a `vim.pack.update`-style confirmation
buffer instead of the legacy `vim.fn.confirm` prompt. The buffer opens in a separate tabpage and
shows pending updates/installs/relocations, revision before/after and labels, source, self-update
details and failures. `:write` accepts, `:quit`/closing the window cancels, and `]]`/`[[` jump
between item sections. `:Yap update!` still skips confirmation. With no UI attached it falls back
to the existing auto-accept behavior; the default (without `confirm_ui`) is unchanged.

`startup_takeover = true` is an **experimental** opt-in: during `init.lua` it disables Neovim's
native plugin pass and lets yap source declared plugins in per-plugin order
(`plugin/` -> `ftdetect/` -> `config` -> `after/plugin/`). It currently does not scan unmanaged
`pack/*/start` packages or non-pack runtime plugin directories, so keep it off unless testing the
prototype; default behavior and the startup require graph are unchanged.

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

Builds run only for managed plugins during `sync()`/`update()`, in the temporary checkout before
it is swapped in. An explicit `build = "*.lua"` path (resolved relative to the checkout) or an
auto-detected `build.lua` / `build/init.lua` (`build.lua` wins when both exist) runs with the
checkout as `cwd` and `plugin.dir`, receives the same spec-derived plugin table as `init`/`config`
(with `dir` pointing at the temporary checkout, plus `offline` for the current operation), and has
the checkout prepared on `runtimepath` like a function build. Shell build commands use `$SHELL`
(falling back to `'shell'`, then `sh`, with `/c` for `cmd.exe`). `build = false` or an empty list
disables auto-detection; list items
(shell commands, `:` Ex commands, `.lua` files, functions) run in order. Local `dir`/`dev` checkouts never run builds (an explicit `build` warns unless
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

### Loading model

```text
pack/yap/start/<name>   eager plugins; Neovim's startup phases source them
pack/yap/opt/<name>     lazy plugins; activated with :packadd
```

- `init` runs synchronously inside `setup()`, after triggers/handlers are registered and before
  Neovim sources anything from the startup plugin round (so events, commands, filetypes, keys and
  colorscheme selections made from `init` are routed); eager `config` runs from yap's
  `after/plugin` hook. In normal startup the contract is load-relative: `config` runs only after
  its own `plugin/` and `after/plugin/` files are sourced, and before the first startup buffer is
  entered. At startup that lands after the whole native `plugin/` and `after/plugin/` pass, so it
  is later than lazy.nvim's per-plugin order and after other plugins' `after/plugin/` scripts; it
  is best-effort, not a guarantee against `:packadd` or 'runtimepath' edits after that pass.
  `init` is the early slot for state that `plugin/` scripts read. A `require()` during `init`
  that activates a plugin sources its `plugin/` early and runs dependency `config` hooks first
  (with the main 'runtimepath' entry hidden until the startup hook to avoid double sourcing);
  its `after/plugin/` files still run in Neovim's after/plugin pass.
- When `setup()` is called after startup, both run immediately. With `loadplugins` disabled
  before `setup()`, yap loads and configures during `setup()` in the same `plugin/` ->
  `after/plugin/` -> `config` order. Disabling `loadplugins` after `setup()` disables Neovim's
  native sourcing entirely; the VimEnter finalizer still runs `config` once, without those
  files ever being sourced.
- Requiring a Lua or C module provided by an unloaded plugin (`lua/<module>.lua`,
  `lua/<module>/init.lua`, or `lua/<module>.so`/`.dll`) loads that plugin automatically, like
  lazy.nvim. Candidate plugins are tried in normalized-name priority order, then deterministic id
  order, preferring Lua providers over native libraries (and the native platform extension when
  both `.so`/`.dll` exist). Set `module = false` to opt out (requiring such a module raises an
  explicit error naming the plugin instead of loading it), or declare `module` explicitly for a
  module name that does not match the checkout layout. Selecting `:colorscheme <name>` likewise
  loads the first unloaded plugin that provides `colors/<name>.{lua,vim}`.
- Package directories may contain `$`, `#`, `%`, commas, backticks and glob metacharacters; this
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
- Lazy triggers activate dependencies first, then `:packadd` the plugin, then handle that
  plugin's `after/plugin` scripts. Once a plugin loads (by any path), its key triggers and
  command stubs are removed before its files are sourced, so they cannot shadow mappings or
  `exists(':Cmd')` checks the plugin itself uses; a declared key `rhs` becomes a regular mapping
  with the entry's map options (`desc`, `silent`, `nowait`, `noremap`, `remap`, `expr`,
  `script`, `replace_keycodes`, `unique`). Duplicate bindings for the same effective key/mode/ft
  within one plugin are last-win. Trigger
  maps honor `desc`, `silent`, and `nowait`. Pressing a trigger replays the key after loading, so
  the declared mapping (including `expr` results) or a mapping the plugin installed handles it;
  deferred replays preserve the pending count, register, and operator.
- For a lazy `ft` trigger, yap pre-sources the plugin's `ftdetect/` files during `setup()`
  so filetypes the plugin itself defines can fire the trigger (lazy.nvim does the same).
  Activation sources those files again (`:packadd` for managed packages, yap's local load for
  `dir` entries), so detection scripts may run twice; exactly-once execution of arbitrary plugin
  scripts is not promised.
- `after/plugin` handling is intentionally scoped and best-effort: exact-once execution across
  every possible startup sequence is not promised (see `docs/design.md`).
- `reload()` cleans up pending startup loads whose specs were disabled or removed (record,
  'runtimepath' additions and queued trigger replays), so re-enabling them on a later reload loads
  and configures them again; active `pack/*/start/` colorschemes win over lazy duplicates without
  early-sourcing their `plugin/` files.

### Differences from lazy.nvim's startup behavior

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

### Unsupported lazy.nvim fields

`optional`, `import` and `specs` have no equivalent and are reported (`optional = false` already
matches yap and is accepted silently). `submodules = false` cannot be honored (yap always
fetches submodules). Other unknown fields are ignored. `config` as a table (the removed
lazy.nvim `opts` alias) is rejected with a migration hint.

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

## Commands

`:Yap` is not registered by default; the Lua API is the interface. To get the command, opt in
after `setup()`:

```lua
require("yap.extras").setup() -- registers :Yap; idempotent (use_command defaults to true)
-- To skip registering :Yap: require("yap.extras").setup({ use_command = false })
```

```vim
:Yap status             " print a summary table
:Yap sync               " install missing plugins
:Yap update [name ...]  " update all or named plugins; ! skips confirmation
:Yap clean              " remove undeclared managed plugins
:Yap reload             " rebuild the plan from the last setup()
```

`:Yap status` prints each declared plugin (including error details), stale lock entries, yap's own
checkout state, and a summary with installed, missing, mismatch, stale, errors and unmanaged counts.
`:Yap update` reports installed, updated, unchanged and failed plugins plus yap's self-update result
(`updated`, `up-to-date`, or a `skipped-*` state such as `skipped-dirty`, `skipped-off-branch`,
`skipped-diverged`, `skipped-offline` or `skipped-no-remote-ref`). Completion understands command
modifiers and `!`, and completes declared plugin names after `:Yap update`.

## Development

The architecture and design rationale are documented in `docs/design.md`.

`make static-audit` runs a fast, deterministic, offline source audit with no temporary files. It
checks that hot startup modules only require `yap.spec`/`yap.plan` at top level, that `lua/` uses
`vim.uv` rather than `vim.loop` or shell execution APIs, that every Lua file parses under
Lua 5.1/LuaJIT without Lua 5.2+ APIs or removed `yap.internal.loader` references, that literal
`require("yap...")` targets resolve under `lua/`, that referenced LuaCATS types resolve to defined
classes/aliases or known builtins, that annotation-only type modules such as `lua/yap/types.lua`
contain no runtime code and are never required, and that `NOTICE`/`LICENSE` exist while
`after/plugin/yap.lua` reads `package.loaded` without requiring anything.

The test suite is self-contained: it creates local Git fixtures in a temporary directory and runs
startup/lazy behaviour in child Neovim processes. It never touches the network.

```sh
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
  `manifest`, `installer`, `git`, `lock`, `semver`, `commands`, `path`, `plan_cold`, `mainmod`,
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

## License

Apache License 2.0. yap is derived in part from [Laze.nvim](https://github.com/sys9kdr/laze) and
follows Neovim's `vim.pack` semantics; see `NOTICE` for attribution.
