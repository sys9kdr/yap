# Known Differences from lazy.nvim

yap deliberately implements a small subset of lazy.nvim's specification and loading model. It is
not a drop-in replacement or compatibility layer. This page lists the intentional differences and
non-goals so they are not mistaken for missing features or bugs. See
[design.md](design.md#non-goals) for the broader non-goals and [loading.md](loading.md) for the
loading contract.

## Specification subset and unsupported fields

- `optional`, `import` and `specs` have no equivalent and are reported once per field per compile
  unless `silent = true` (`optional = false` already matches yap and is accepted silently).
- `submodules = false` cannot be honored: yap always clones complete repositories including
  submodules (no partial/promisor clones), so installation, update and lockfile restore do not
  depend on lazy-fetching missing blobs.
- `config` as a table (the removed lazy.nvim `opts` alias) is rejected with a migration hint.
- Other unknown fields are ignored rather than emulated.
- Optional LuaRocks/rockspec support is not built into core; it is an explicit opt-in build
  function in `lua/yap/extras/rockspec.lua`.

## No fragment merging or opts merging

- yap does not merge spec fragments: each plugin id has exactly one spec, and duplicate ids are
  rejected at compile time.
- yap does not merge `opts` across fragments or layers. `opts` is passed whole to
  `require(main).setup(opts)` when `config` is not given, and implicit configuration conventions
  are not required.
- There is no `import` mechanism for splitting specs across files; assemble the spec list in Lua
  before calling `setup()`.

## No full lazy.nvim compatibility

- Function serialization is not supported; specs and hooks are live Lua values, not persisted
  configuration.
- Guaranteeing a globally deterministic order between independently lazy-loaded plugins is a
  non-goal.
- Guaranteeing exactly-once execution of arbitrary plugin scripts is a non-goal. `after/plugin`
  handling is intentionally scoped and best-effort, and lazy `ft` pre-sourcing can run `ftdetect/`
  scripts twice.
- yap is not a plugin configuration framework and does not manage custom runtimepath trees beyond
  Neovim's native packages.
- Native `start/` scanning keeps Neovim's directory-name order; yap does not reorder or replace
  that scan. Use lazy specs or local `dir` specs when `plugin/` source order matters.

## Startup config timing

yap keeps Neovim's native plugin pass (`loadplugins` stays on) instead of sourcing everything
itself. The order is `plugin/` -> `after/plugin/` -> `config` for startup, whereas lazy.nvim uses
`plugin/` -> `config` -> `after/plugin/`. Both run before the first startup buffer, but config
hooks run later in yap and after other plugins' `after/plugin/` scripts. Runtime plugins such as
netrw load normally, so guards like `vim.g.loaded_netrw = true` and state that must precede
`plugin/` files belong in `init`, not `config`.

The experimental `startup_takeover` option has been removed from core. yap never disables
`loadplugins` itself and has no per-plugin takeover mode.

## No persistent plan or fingerprint cache

- yap has no persistent compiled-plan cache and no startup install fingerprint. Specs are
  normalized and compiled fresh each startup from the declared tables.
- The install-time manifest exists for package metadata and precomputed module/colorscheme
  provider indexes, not as a runtime plan cache; old or local manifests fall back to runtime
  lookup.
- No LuaJIT bytecode or serialized callback caches are written by yap. `vim.loader` remains an
  independent Neovim facility, not a dependency of yap.

## Operational differences

- Self-update of yap's own checkout is opt-in with `self = true`; `update()` skips it by default.
  `status()` still reports yap's offline checkout state by default.
- `clean()` defaults to destructive when called through the Lua API, with `dry_run = true` for a
  preview. The command is safer by default: `:Yap clean` previews and `:Yap clean!` deletes.
- `:Yap sync` asks for confirmation and `:Yap sync!` skips it; `:Yap update!` also skips
  confirmation.
- `status()` includes `warnings` for manifest missing/invalid/stale conditions, temporary/backup
  leftovers and orphan package directories.
- yap does no network or Git work during startup; installation, updates and lockfile writes are
  explicit operations.
