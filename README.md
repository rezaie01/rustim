# rustim

**A hardened Neovim distribution for Rust, that can also edit files on machines
that have no editor at all.**

rustim began as a personal Neovim config and grew into a project of its own.
It is built on Neovim the way Neovim is built on Vim, and has its own name:
`rustim --version` says `rustim v0.3.12, Based on NVIM v0.13.0` (see
[USERGUIDE §1](USERGUIDE.md#rustim-and-neovim)). It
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
(WSL included) and macOS (Intel and Apple Silicon), in any terminal (see
[USERGUIDE §10c](USERGUIDE.md)). Native Windows is planned, not supported yet:
see [docs/ROADMAP.md](docs/ROADMAP.md).

You do **not** need Homebrew to install rustim: prebuilt release archives (and
`./install.sh --prebuilt`) ship SHA-256-verified Neovim, `tree-sitter` CLI, and
`blink.cmp` binaries for `macos-x86_64`, `macos-arm64`, `linux-x86_64`, and
`linux-arm64`.
- **macOS:** needs only Apple's prebuilt Xcode Command Line Tools
  (`xcode-select --install`, which provides `git`, `cc`, and `make` — no
  Homebrew and no compiling dependencies from source).
- **Linux:** needs `git` (and `cc`/`gcc` + `make` for tree-sitter parsers and
  `telescope-fzf-native`).
- **Rust work:** `rustup` (`rust-analyzer`, `rustfmt`, `clippy`) and `cargo`.

## Install

### Option 1: Prebuilt release archive (recommended, especially on macOS)

Download the archive for your OS and CPU (`macos-x86_64`, `macos-arm64`,
`linux-x86_64`, or `linux-arm64`) and `SHA256SUMS` from
[GitHub Releases](https://github.com/rezaie01/rustim/releases), verify the
checksum, extract, and run `./install.sh`:

```sh
# Verify checksum (Linux: sha256sum -c; macOS: shasum -a 256 -c)
grep rustim-<version>-macos-x86_64.tar.gz SHA256SUMS | shasum -a 256 -c -
tar -xzf rustim-<version>-macos-x86_64.tar.gz
cd rustim-<version>-macos-x86_64
./install.sh            # offline: re-checks every bundled binary against deps.lock
rustim                  # first start installs the pinned plugins
```

### Option 2: From a git checkout

```sh
git clone https://github.com/rezaie01/rustim ~/myprojects/rustim
cd ~/myprojects/rustim
./install.sh --prebuilt # fetches SHA-256-pinned Neovim, tree-sitter, blink.cmp (no Homebrew)
# or, if you already have Neovim >= 0.12.3 on PATH and want zero downloads:
# ./install.sh
rustim                  # first start installs the pinned plugins
```

By default rustim installs **next to** your current Neovim config, not over it.
It links the checkout to `~/.config/rustim` and puts a `rustim` command into
`~/.local/bin`. That command runs Neovim with `NVIM_APPNAME=rustim` (and puts
the vendored binaries first on `PATH` when installed with `--prebuilt` or from
a release archive), so plain `nvim` keeps your old setup.

The installer warns if `~/.local/bin` is not on your `PATH`. On macOS it is
not by default. Add it once, for zsh (the macOS default shell) or bash:

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zprofile   # zsh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.profile    # bash / sh
```

| Option | Effect |
|---|---|
| `--prebuilt` | Download and SHA-256-verify the pinned Neovim, `tree-sitter` CLI, and `blink.cmp` binaries from `deps.lock` into `~/.local/share/rustim/vendor` (automatic inside a release archive, offline). |
| `--as-default` | Also make it *the* Neovim config: `~/.config/nvim` becomes a link to the checkout. An existing `~/.config/nvim` is moved to `~/.config/nvim.bak.<date>`, never deleted. |
| `--copy` | Copy the files instead of linking. Updates then need a re-install. |
| `--bin-dir DIR` | Put the `rustim` command somewhere other than `~/.local/bin`. |
| `--dry-run` | Print every step, change nothing. |
| `--uninstall` | Remove the links (and rustim-managed `vendor/` dir) the installer made. Nothing else is touched. |

The installer never overwrites anything it did not create, and downloads
nothing unless you pass `--prebuilt`.

**Keeping it in a dotfiles repo:** link the checkout instead of copying it, e.g.
`ln -s ~/myprojects/rustim ~/MyConfigs/nvim`, and let your dotfiles tool link
`~/.config/nvim` (or `~/.config/rustim`) to that.

### Upgrading

- **From a release archive:** unpack the new archive next to the old one (for
  example under `~/.local/opt/`) and run its `./install.sh`. When
  `~/.config/rustim` and `~/.local/bin/rustim` are symlinks to an earlier
  rustim release tree, `./install.sh` replaces them in place (`upgrading
  v0.2.0 -> v0.3.0`), updates vendored binaries, and keeps your plugins and
  state (`~/.local/share/rustim`, `~/.local/state/rustim`). The first start
  after the upgrade puts every plugin back on the new `lazy-lock.json` pins
  (installing new ones), without touching the lockfile. Real directories
  and unrelated symlinks are never overwritten.
- **From a git checkout:** `git pull` (and re-run `./install.sh --prebuilt` if
  `deps.lock` changed).
- **On macOS with `codelldb`:** optional, only if you want to debug over SSH or
  in headless sessions — enable macOS Developer Mode once (requires admin:
  `sudo DevToolsSecurity -enable`).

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
  (+ `RUSTIM_TRUSTED_ROOTS=/a:/b`, on Windows `C:\a;D:\b`; the older
  `NVIM_TRUSTED_ROOTS` is used when `RUSTIM_TRUSTED_ROOTS` is not set).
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
- `blink.cmp` never downloads binaries from inside Neovim (`prebuilt_binaries.download = false`).
  With a release archive or `--prebuilt`, the installer verifies the pinned `deps.lock`
  SHA-256 digest and places the library in `~/.local/share/rustim/vendor/lib/`;
  without `--prebuilt`, `blink.cmp` is compiled locally with `cargo build --release`.
- Every prebuilt dependency in `deps.lock` (Neovim, `tree-sitter` CLI, `blink.cmp`) is
  pinned by exact version and SHA-256 digest and refused on mismatch. Release archives
  ship a matching `SHA256SUMS` file and are still re-verified against `deps.lock` at
  install time.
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

## Tests

```sh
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
