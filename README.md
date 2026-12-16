# rustim

**A hardened Neovim distribution for Rust, that can also edit files on machines
that have no editor at all.**

rustim began as a personal Neovim config and grew into a project of its own. It
has three goals:

1. **Safe by default.** Opening a repository must never run code from it. Rust
   tooling (rust-analyzer, rustfmt, cargo, the debugger) starts only in folders
   you have trusted. See [Security model](#security-model).
2. **Your editor, everywhere.** `rustim ssh myserver` gives you a shell on the
   server inside rustim. Type `redit file.conf` there and the file opens in your
   *local* rustim, with your keys, plugins and theme. The server needs nothing
   but `/bin/sh`: no nvim, no vim, no python. See [docs/REMOTE.md](docs/REMOTE.md).
3. **Readable.** Every module explains *why* it does what it does, so you can
   audit it, learn from it, or take parts of it into your own config.

Requires **Neovim >= 0.12.3** (fix for CVE-2026-11487). Runs the same on Linux
(WSL included) and macOS, in any terminal (see [USERGUIDE §10c](USERGUIDE.md)).
Native Windows is planned, not supported yet: see [docs/ROADMAP.md](docs/ROADMAP.md).
For Rust work: rustup (rust-analyzer, rustfmt, clippy), cargo, gcc/make, and the
tree-sitter CLI. `install.sh` installs whatever of this is missing (see below).

## Install

Clone it into any folder you like, then run the installer from there:

```sh
git clone https://github.com/rezaie01/rustim
cd rustim
./install.sh
rustim
```

The first `rustim` start installs the pinned plugins. To see first what the
installer would do, without changing anything, run `./install.sh --dry-run`.

By default rustim installs **next to** your current Neovim config, not over it.
It links the checkout to `~/.config/rustim` and puts a `rustim` command into
`~/.local/bin`. That command runs Neovim with `NVIM_APPNAME=rustim`, and plain
`nvim` keeps your old setup.

**Dependencies.** The installer adds only what you do not have yet:

- git, curl, tar, gzip, unzip, a C compiler, make and ripgrep from your package
  manager (apt, dnf, yum, pacman, zypper, apk or Homebrew; it may ask for your
  sudo password). On macOS the compiler comes from the Xcode Command Line Tools.
- Neovim (if missing or older than 0.12.3) and the tree-sitter CLI from their
  official GitHub releases, pinned and checked against a SHA-256 hash. They go
  to `~/.local/share/rustim-deps`. A Neovim you already have is never replaced:
  the `rustim` command uses the new one, plain `nvim` stays yours.
- rustup with rust-analyzer, rustfmt and clippy from https://sh.rustup.rs.
  rustup adds `~/.cargo/bin` to your shell profile, as it always does.

Use `--no-deps` to install nothing and only get a list of what is missing.

The installer warns if `~/.local/bin` is not on your `PATH`. On macOS it is
not by default. Add it once, for zsh (the macOS default shell) or bash:

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zprofile   # zsh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.profile    # bash / sh
```

| Option | Effect |
|---|---|
| `--as-default` | Also make it *the* Neovim config: `~/.config/nvim` becomes a link to the checkout. An existing `~/.config/nvim` is moved to `~/.config/nvim.bak.<date>`, never deleted. |
| `--copy` | Copy the files instead of linking. Updates then need a re-install. |
| `--bin-dir DIR` | Put the `rustim` command somewhere other than `~/.local/bin`. |
| `--no-deps` | Do not install dependencies; only report what is missing. |
| `--dry-run` | Print every step, change nothing. |
| `--uninstall` | Remove the links the installer made. Nothing else is touched. |

The installer never overwrites anything it did not create. It downloads only
the dependencies listed above.

**Your own settings** (trusted folders, options, keys, extra plugins) go into
`lua/user/` in your checkout. Git ignores that folder, so `git pull` keeps your
settings and they never end up in a commit. Start from the templates:
`cp -R docs/user-example lua/user`. Details: [USERGUIDE §13](USERGUIDE.md).

**Keeping it in a dotfiles repo:** link the checkout instead of copying it, e.g.
`ln -s /path/to/rustim /path/to/dotfiles/nvim`, and let your dotfiles tool link
`~/.config/nvim` (or `~/.config/rustim`) to that.

## Features

- **Remote editing over plain SSH** (`rustim ssh`, `:RemoteEdit`). Details,
  limits and the security model are in [docs/REMOTE.md](docs/REMOTE.md).
- **Trust-gated Rust IDE**: rust-analyzer, CodeLens run/debug, neotest,
  crates.nvim, codelldb. Nothing runs in an untrusted folder.
- **Multi-buffer editing** (quicker.nvim, grug-far.nvim), **Jujutsu** support,
  three built-in themes, blink.cmp completion built from source.

The full key list and workflows are in **[USERGUIDE.md](USERGUIDE.md)**. What
comes next is in **[docs/ROADMAP.md](docs/ROADMAP.md)**.

## Security model

- `exrc` and `modeline` are off.
- **Trusted roots** (`lua/config/trust.lua`): `~/dev`, `~/projects`, `~/work`
  (replace them with `vim.g.rustim_trusted_roots` in `lua/user/settings.lua`;
  add more with `NVIM_TRUSTED_ROOTS=/a:/b`, on Windows `C:\a;D:\b`).
  Symlinks are resolved. Outside them, `rust-analyzer`, `crates.nvim`,
  `neotest`, `cargo audit/deny`, `rustfmt` on save and `.vscode/launch.json`
  are blocked. (`rustfmt` is a rustup proxy: a repo's `rust-toolchain.toml` can
  point it at a binary inside the repo. It runs from the file's own folder,
  never from Neovim's cwd.)
  You can trust more at runtime. The list is saved in Neovim's state folder
  (`~/.local/state/rustim/trusted.json`, or `.../nvim/` with `--as-default`):
  `:Trust [dir]` (default cwd, with a heuristic preflight scan), `:TrustFile [file]`,
  `:Untrust [path]` (stops an untrusted `rust-analyzer`/DAP), `:TrustList`.
  Keys: `<leader>Td` trust cwd, `<leader>Tf` trust file, `<leader>Tl` list, `<leader>Ts` status.
- **Remote files are never trusted.** Buffers opened over SSH never start an
  LSP, formatter, debugger or jj, wherever the file lives. See [docs/REMOTE.md](docs/REMOTE.md).
- Library sources (`~/.cargo/registry/src`, `~/.cargo/git/checkouts`, std) are
  not trusted. They open read-only and only attach to a rust-analyzer that is
  already running for a trusted project. They never start one
  (`lua/config/rust_library.lua`).
- `.vscode/settings.json` is ignored: rustaceanvim 6 and 7 search for it upwards
  past the trusted root and run its `server.path`. Use `rust-analyzer.toml` for
  project settings.
- Not covered: cargo and rustup read `.cargo/config.toml` and
  `rust-toolchain.toml` from every **parent** folder of a trusted project.
  `:Trust` lists such files but does not block them. Other tools (the debugger
  setup, your terminal) start `rustc` from the cwd, so do not work on a trusted
  file while the cwd is an untrusted repo.
- Every cargo/debugger start (CodeLens, runnables, debuggables, neotest) is
  checked against the folder cargo runs in (`lua/config/run_gate.lua`).
- jj commands and the jj statusline run only in trusted repos. grug-far ignores
  `.ripgreprc` and refuses rg flags that start programs.
- For untrusted repos, prefer `nvim --clean` or a container/VM.
- lazy.nvim: LuaRocks disabled, no update checker. `lazy-lock.json` is committed.
- blink.cmp is built with `cargo build --release`. No prebuilt binaries.
- `install.sh` downloads Neovim and the tree-sitter CLI only at a pinned
  version, and refuses a file whose SHA-256 differs from the hash in the
  script. The rustup installer script is fetched over HTTPS (TLS 1.2+) but
  has no pinned hash, like every rustup install. `--no-deps` downloads nothing.
- Trusted roots never include your home folder or `/`, whether they come from
  `vim.g.rustim_trusted_roots` or `NVIM_TRUSTED_ROOTS`.
- rust-analyzer comes from rustup, not Mason. Mason only installs codelldb,
  taplo, stylua and lua-language-server.
- `crates.nvim` is trust-gated (`autoload = false`, `autoupdate = false`) and
  only contacts crates.io in trusted paths.
- `:RustLsp openDocs` only allows `https?://` and local `file://.*/target/doc/`
  URLs. Local std docs are redirected to `doc.rust-lang.org`.

Found a hole? Please report it privately first; see [CONTRIBUTING.md](CONTRIBUTING.md).

## Updating plugins

```
:Lazy update        " then review:
git diff lazy-lock.json
# check upstream changes for each moved SHA, then commit; or revert with :Lazy restore
```

With your own plugins in `lua/user/plugins/`, lazy.nvim writes
`lua/user/lazy-lock.json` instead (see [USERGUIDE §13](USERGUIDE.md)).

## Tests

```sh
sh tests/install.sh
export XDG_STATE_HOME=/tmp/nvim-test-state NVIM_LOG_FILE=/tmp/nvim-test.log
nvim --headless --clean -u NONE -l tests/run.lua
nvim --headless --clean -u NONE -l tests/themes.lua
nvim --headless -c "luafile tests/integration.lua" -c "qa!"
nvim --headless -c "luafile tests/rust_e2e.lua" -c "qa!"   # real rust-analyzer, cargo, codelldb; 1-2 min
```

## Optional

`cargo install cargo-nextest --locked` (not installed by rustim): rustaceanvim
then uses it for tests on its own. It reports every test separately. With plain
`cargo test`, neotest sometimes shows a passed test as skipped.

## License

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
