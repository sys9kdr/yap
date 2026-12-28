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

-- Optional: register :YapStatus/:YapSync/:YapUpdate/:YapClean/:YapReload (use_command defaults to true)
require("yap.extras").setup()
-- To skip registering the commands: require("yap.extras").setup({ use_command = false })
```

`setup()` only plans and registers triggers. It never clones, fetches or writes the lockfile.
Install missing plugins explicitly:

```lua
require("yap").sync()
```

The optional `:YapSync` command does the same once you have registered it (see
[Commands](#commands)).

yap clones complete repositories and submodules (no partial/promisor clones), so installation,
update and lockfile restore do not depend on lazy-fetching missing blobs.

yap itself is an ordinary git checkout. Self-update is opt-in: pass `self = true` to `setup()` or
`update()` to fast-forward yap along with your plugins whenever its tree is clean and on the
default branch. Other states — dirty, off-branch, ahead, diverged, no-remote-ref — are reported
and skipped. `status()` still reports yap's offline self state by default.

## Public API

The Lua API is the real interface; `setup()` registers no user commands. Opt in to the optional
`:YapStatus`, `:YapSync`, `:YapUpdate`, `:YapClean` and `:YapReload` commands with
`require("yap.extras").setup()`.

- `setup(specs, opts?)` — normalizes specs, registers lazy triggers and puts installed packages
  in place. Safe during startup; transactional on failure.
- `sync(opts?)` — installs missing plugins, repairs metadata, relocates changed `start`/`opt`
  placement and removes abandoned temp directories. Does not advance existing installs.
- `update(names?, opts?)` — fetches and advances plugins according to their constraints;
  installs missing plugins too. Self-update is opt-in with `self = true`.
- `clean(opts?)` — removes lockfile-recorded installations that are no longer declared. The API
  is destructive by default; `dry_run = true` previews.
- `status()` — returns structured offline state for plugins, lock mismatches, yap's own checkout
  and `warnings` (manifest missing/invalid/stale, temp/backup leftovers, orphan directories).
  `:checkhealth yap` renders the same diagnostics in Neovim's health UI.
- `reload(specs?)` — refreshes triggers and plans from the last `setup()` (or given specs);
  loaded plugins stay loaded.

See [docs/spec.md](docs/spec.md#public-api) for full signatures, return values, options and
semantics, and [docs/loading.md](docs/loading.md) for loading behavior.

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

`pack_dir` is the package root; its parent layout must be `.../pack/<name>`, and the lockfile
lives inside it as `<pack_dir>/yap-lock.json`. See
[docs/spec.md](docs/spec.md#options) for path normalization/escaping details and the
[optional confirmation UI](docs/spec.md#optional-confirmation-ui).

## Specifications

The first positional value is the repository identifier. A bare `author/repo` becomes
`https://github.com/author/repo`. Local sources are paths (`dir`, `dev`, or a `[1]` starting with
`/`, `~`, or `.`).

| Field | Purpose |
|---|---|
| `[1]` / `url` | Repository URL or identifier |
| `name` | Plugin identity, lockfile key and install directory name |
| `dir` | Local checkout loaded in place; never installed or updated |
| `branch`, `tag`, `commit`, `version` | Git revision constraint (`commit` > `tag` > `version` > `branch`) |
| `pin` | Exclude from `update()` unless `force_pin` |
| `lazy` | `false` forces eagerness; a trigger makes the plugin lazy |
| `dependencies`, `after` | Load ordering dependencies |
| `event`, `cmd`, `ft`, `keys`, `module` | Lazy triggers (string, list, or function) |
| `init`, `opts`, `config`, `main` | Early hook, setup options and config hook |
| `build`, `dev`, `dev_path` | Build hook and local development checkout |
| `enabled`, `cond`, `priority`, `silent` | Conditional enablement, eager order and quiet mode |

A spec without a trigger is eager (`start`); one with a trigger is lazy (`opt`). See
[docs/spec.md](docs/spec.md#specifications) for the full field reference, validation policy,
builds, identity/layout, lockfile and manifest details, and
[docs/known-differences.md](docs/known-differences.md) for unsupported lazy.nvim fields.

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

`:checkhealth yap` is built in and needs no extras opt-in. It renders `status()` diagnostics
(package root and lockfile, plugin problems, stale lock entries, warnings and yap's own checkout
state) in Neovim's health UI; call `setup()` first.

yap deliberately ships separate commands instead of a `:Yap` subcommand dispatcher. Users who
prefer subcommands can wrap the API themselves, for example:

```lua
vim.api.nvim_create_user_command("Yap", function(cmd)
  local commands = require("yap.commands")
  local sub = cmd.fargs[1]
  if sub == "status" then
    commands.run("YapStatus")
  elseif sub == "sync" then
    commands.run("YapSync", nil, cmd)
  elseif sub == "update" then
    commands.run("YapUpdate", nil, { fargs = vim.list_slice(cmd.fargs, 2), bang = cmd.bang })
  elseif sub == "clean" then
    commands.run("YapClean", nil, cmd)
  elseif sub == "reload" then
    commands.run("YapReload")
  end
end, { nargs = "+", bang = true })
```

See [docs/spec.md](docs/spec.md#commands) for command output, completion and confirmation UI
details.

## Development

Documentation:

- [docs/spec.md](docs/spec.md) — API, spec reference, validation, builds, layout, lockfile, manifest, audits
- [docs/loading.md](docs/loading.md) — loading model, startup timing, triggers, auto-require, reload
- [docs/known-differences.md](docs/known-differences.md) — intentional lazy.nvim differences and non-goals
- [docs/design.md](docs/design.md) — architecture and design rationale
- [docs/perf.md](docs/perf.md) — performance measurements and budgets

Run all CI gates in order with:

```sh
make check   # static-audit, test, test-sequential, startup-audit, perf-audit, lint
```

The test suite is self-contained, offline and creates local Git fixtures in a temporary
directory. See [docs/spec.md](docs/spec.md#development-and-audits) for individual `make` targets,
runner flags and audit budgets.

## License

Apache License 2.0. yap is derived in part from [Laze.nvim](https://github.com/sys9kdr/laze) and
follows Neovim's `vim.pack` semantics; see `NOTICE` for attribution.
