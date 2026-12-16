# rustim User Guide

Leader key = **Space**. Press Space and wait: **which-key** pops up and lists every available mapping.

---

## Leader cheat sheet

Leader = `Space`. Local leader = `\` (no mappings use it).

| Group | Key | Action |
|---|---|---|
| General | `Space w` | Write file |
| | `Space y` / `Space Y` | Yank selection/motion or rest of line to system clipboard |
| | `Space p` / `Space P` | Paste from system clipboard (after / before cursor) |
| | `Space e` | Line diagnostics (float) |
| | `Space q` | Diagnostics to location list |
| | `Space u t` | Switch colorscheme (`abyssal-ember`, `veridian-noir`, `solaris-velvet`, `tokyonight-night`) |
| Trust | `Space T s` | Show trust status of buffer / cwd |
| | `Space T d` | Trust cwd |
| | `Space T f` | Trust current file |
| | `Space T l` | List trusted |
| LSP | `gd` / `gy` | Go to definition / type definition |
| | `K` | Hover docs (Rust: hover + actions; Debug: eval under cursor) |
| | `Space c r` | Rename (on the name in `mod foo;`: also moves the file and its submodule folder) |
| | `Space c a` | Code action (Rust buffers: Rust code action). On a selection: extract function / variable |
| | `Space c i` / `Space c o` | Incoming / outgoing calls |
| | `Space c l` / `Space c L` | Run code lens (Run, Debug, implementations, reference counts; running needs a trusted buffer) / Toggle code lenses |
| | `Space c h` | Toggle inlay hints (on by default) |
| | `Space c H` | Toggle auto-hover on cursor pause (off by default) |
| Telescope | `Space f f` | Find files |
| | `Space f g` | Live grep |
| | `Space f b` | Buffers |
| | `Space f h` | Help tags |
| | `Space f d` | Diagnostics |
| | `Space f s` / `Space f S` | Document / workspace symbols |
| | `Space f r` / `Space f i` | References / Implementations |
| | `Space f t` | Treesitter symbols (works in untrusted repos) |
| Rust (trusted buffers) | `Space r r` / `Space r t` | Runnables / Testables |
| | `Space r d` | Debuggables |
| | `Space r n` / `Space r N` | Run / debug what is under the cursor |
| | `Space r l` / `Space r L` | Run / debug the last target again |
| | `Space r u` | Tests that use the item under the cursor |
| | `Space r T` | Analyze for another installed target (e.g. `wasm32-unknown-unknown`) |
| | `Space r v` / `Space r P` | View HIR or MIR / Rebuild proc macros |
| | `Alt-j` / `Alt-k` or `Space r m` / `Space r M` | Move item (function, field, match arm) down / up (the Space keys also work where Alt is not Meta, e.g. macOS Terminal) |
| | `K` on a selection | Type of the selected expression |
| | `Space r e` | Expand macro (auto-formatted with `rustfmt`) |
| | `Space r c` | Open `Cargo.toml` |
| | `Space r D` / `Space r x` | Render diagnostic / Explain error |
| | `Space r R` / `Space r f` | Related diagnostics / Flycheck (clippy) |
| | `Space r p` / `Space r o` | Parent module / Open docs.rs (scheme-allowlisted) |
| | `Space r j` | Rust-aware join lines |
| | `Space r S` / `Space r F` | Structural search & replace / Switch Cargo features |
| | `Space r a` / `Space r A` | `cargo audit` / `cargo deny` (trust-gated) |
| Test (trusted) | `Space t n` / `Space t f` | Run nearest test / test file (`neotest`) |
| | `Space t d` | Debug nearest test (`codelldb`) |
| | `Space t s` / `Space t o` | Toggle test summary / test output |
| | `Space t l` / `Space t S` | Run last test again / Stop tests |
| | `]t` / `[t` | Next / previous failed test |
| Motion | `]f` / `[f` | Next / previous function |
| Git | `]h` / `[h` | Next / previous git hunk |
| | `Space g p` / `Space g b` | Preview hunk / Blame line |
| | `Space g s` / `Space g r` | Stage hunk / Reset hunk |
| Debug | `Space d b` | Toggle breakpoint |
| | `Space d s` / `Space d n` / `Space d i` / `Space d o` | Start-continue / step over / into / out (same as `F5` / `F10` / `F11` / `F12`) |
| | `Space d B` / `Space d L` | Conditional breakpoint / Logpoint (`x = {x}`) |
| | `Space d c` | Run to cursor |
| | `Space d r` / `Space d t` | Restart / Terminate session |
| | `Space d a` | Attach to a running process |
| | `Space d e` | Evaluate expression or selection |
| | `Space d u` | Toggle debug UI |
| Multi-buffer | `Space s r` | Search & replace in the workspace (grug-far; on a selection: within it) |
| | `Space s w` / `Space s f` | Search & replace word under cursor / in current file |
| | `Space x q` / `Space x l` | Toggle quickfix / location list (quicker.nvim, editable) |
| jj (trusted repos) | `Space j s` / `Space j l` / `Space j d` | `jj status` / `jj log` / `jj diff` |
| | `Space j j` | lazyjj or jjui in a float (if installed) |

LSP and Rust keys are buffer-local: they exist only once a language server is attached.

---

## 1. First start

Run `./install.sh` once, from the checkout (see README "Install"). It also
installs missing dependencies. Then start the editor with:

```sh
rustim
```

If you installed with `--as-default`, plain `nvim` starts rustim too.
- `rustim` is Neovim started with `NVIM_APPNAME=rustim`. Its config, plugins and
  state live in `~/.config/rustim`, `~/.local/share/rustim` and
  `~/.local/state/rustim`, apart from any other Neovim setup you have.
- Editing files on another machine over SSH: `rustim ssh <host>`, then `redit <file>`
  on the remote shell. See [docs/REMOTE.md](docs/REMOTE.md).
- The first start installs the plugins at the commits pinned in `lazy-lock.json`.
- On first interactive start, Mason installs `codelldb`, `taplo`, `stylua` and `lua-language-server` in the background. Check progress with `:Mason`.
- Health check: `:checkhealth` (or `:checkhealth lazy`, `:checkhealth rustaceanvim`).

---

## 2. Trust: when does Rust tooling run?

rust-analyzer runs a crate's `build.rs` and proc-macros, which means it executes code from the repo. It therefore only starts on files you have marked as **trusted**.

| Situation | What happens |
|---|---|
| Rust file inside a trusted location | Full IDE: rust-analyzer, clippy, inlay hints, debugging |
| Dependency or std source, reached with `gd` from a trusted project | Read-only, with hover, `gd` and references from the project's running rust-analyzer |
| Rust file anywhere else | Syntax highlighting, search and completion from open buffers only, no `rustfmt` on save. A one-time warning says rust-analyzer was **not** started |

### Trusted locations
1. **Static roots:** `~/dev`, `~/projects`, `~/work` (only once these folders exist).
   Use your own instead with `vim.g.rustim_trusted_roots = { "~/code" }` in
   `lua/user/settings.lua` (see §13).
2. **Session-only, via env var:** `NVIM_TRUSTED_ROOTS=/path/a:/path/b nvim`
3. **Saved list,** managed from inside Neovim:

| Command | Key | Effect |
|---|---|---|
| `:Trust` | `Space T d` | Trust the current working dir (`:pwd`) **and everything below it** |
| `:Trust ~/code/foo` | | Trust a specific dir (Tab completes the path) |
| `:TrustFile` | `Space T f` | Trust only the current file (in practice this trusts its crate, see below) |
| `:Untrust` | | Remove the current file's entry, otherwise the cwd's entry |
| `:Untrust <path>` | | Remove a specific entry |
| `:TrustList` | `Space T l` | Show all trusted locations |
| | `Space T s` | Is this buffer / cwd trusted? |

- Each trust asks for confirmation and runs a heuristic preflight scan reporting top-level/workspace `build.rs`, `[build-dependencies]`, `proc-macro = true`, `.cargo/config(.toml)`, `rust-toolchain(.toml)`, and `.vscode/launch.json` (transitive deps in `Cargo.lock` are not scanned). `~` and `/` cannot be trusted as a whole.
- After you trust something, rust-analyzer starts in already-open Rust files. No restart needed.
- `:Untrust` removes the entry and immediately detaches/stops `rust-analyzer` on buffers that are no longer trusted (and terminates active DAP sessions if cwd is untrusted).
- The statusline (`lualine`) shows a live `TRUSTED` / `UNTRUSTED` badge and active LSP progress.
- Symlinks are resolved. A link inside `~/dev` that points to `/tmp/evil` is **not** trusted.
- The list is saved in `~/.local/state/rustim/trusted.json` (`.../nvim/` with `--as-default`) (mode 0600).

> **Trusting a file trusts its crate.** rust-analyzer analyzes the whole crate, so trusting one `.rs` file runs that crate's build scripts.

### Typical workflow
```sh
git clone https://github.com/someone/thing ~/tmp/thing
cd ~/tmp/thing && nvim .
# skim build.rs, Cargo.toml (proc-macro deps), .vscode/launch.json
# happy with it? ->  :Trust
```
For anything you really don't trust, use `nvim --clean` or a container/VM.

---

## 3. Navigation & search (Telescope)

| Key | Action |
|---|---|
| `Space f f` | Find files |
| `Space f g` | Live grep (ripgrep) |
| `Space f b` | Open buffers |
| `Space f h` | Help tags |
| `Space f d` | Diagnostics |

Inside Telescope: `Ctrl-n`/`Ctrl-p` move, `Enter` open, `Ctrl-x`/`Ctrl-v` open in a split / vsplit, `Esc` close.

Windows: `Ctrl-h/j/k/l` move between splits. `Esc` clears search highlighting. `Space w` saves.

---

## 4. Completion (blink.cmp)

| Key | Action |
|---|---|
| `Ctrl-Space` | Open the menu / show docs |
| `Ctrl-n` / `Ctrl-p` (or arrows) | Next / previous item |
| `Ctrl-y` | Accept |
| `Ctrl-e` | Close |
| `Ctrl-k` | Signature help |
| `Tab` / `Shift-Tab` | Jump between snippet placeholders |

Sources: LSP, file paths, buffer words.

---

## 5. LSP (all languages)

| Key | Action |
|---|---|
| `gd` | Go to definition |
| `K` | Hover docs (Rust: hover + actions) |
| `grr` | References *(built in)* |
| `gri` | Implementation *(built in)* |
| `Space c r` | Rename |
| `Space c a` | Code action |
| `Space c h` | Toggle inlay hints |
| `Space e` | Diagnostics for the current line |
| `Space q` | All diagnostics in a location list |
| `]d` / `[d` | Next / previous diagnostic *(built in)* |

Language servers: **Rust** = rust-analyzer (from rustup, trust-gated). **TOML** = taplo. **Lua** = lua_ls.

---

## 6. Rust-specific (trusted buffers only)

| Key | Action |
|---|---|
| `Space r r` | Runnables (run a bin/test/example) |
| `Space r d` | Debuggables (start under the debugger) |
| `Space r e` | Expand the macro under the cursor |
| `Space r c` | Open the crate's `Cargo.toml` |

**CodeLens** above items: `▶ Run | Debug`, `N implementations` and `N references` (structs, enums, traits, methods). `Space c l` runs the lens on the cursor line, `Space c L` hides them (reference counts cost time on big workspaces).
**Call hierarchy & traits:** `Space c i` / `Space c o` incoming / outgoing calls; `Space f i` implementations of a trait or type; `gd` on a trait method in an `impl` goes to the trait.
**Tests:** with `cargo-nextest` installed (`cargo install cargo-nextest --locked`), runnables, CodeLens and neotest use it automatically.
**Every run is checked** (`lua/config/run_gate.lua`): cargo starts only if the folder it runs in is trusted. A `▶ Run` lens inside a dependency opened with `gd` (`~/.cargo/registry`) is refused with a warning.

Diagnostics on save come from **clippy**. Useful commands: `:RustLsp testables`, `:RustLsp explainError`, `:RustLsp renderDiagnostic`, `:RustAnalyzer restart`.

rust-analyzer checks into its own `target/rust-analyzer`, so `cargo run` in a terminal does not wait for clippy. This costs extra disk space; `cargo clean` removes it.
Output of *passing* tests is captured, because printing it live garbles the results `cargo test` reports to neotest.
To see it: `cargo test -- --nocapture` in a terminal.
Typing `=` between `let x` and an existing expression adds the `;` (on-type formatting). To switch it off, delete the `on_type_formatting` line in `lua/plugins/rust.lua`.

### Cargo.toml (crates.nvim)
Opening `Cargo.toml` **inside a trusted location** shows the latest versions inline. `K` shows crate info and `Space c a` offers upgrades and features.
Outside trusted locations, `crates.nvim` is **not** loaded and makes zero requests to crates.io.

### Auto-pairs & Structural Editing
- `nvim-autopairs` auto-closes `()`, `[]`, `{}`, `""`, and `` `` ``.
- In Rust: `'` pairing is disabled (so lifetimes `'a` and loop labels `'outer:` are never mangled), and `<` only auto-closes after PascalCase types (`Vec<`) or turbofish (`::<`), never after comparisons or `ALL_CAPS` constants.
- Treesitter textobjects (`af`/`if` function, `ac`/`ic` class/struct/impl, `aa`/`ia` parameter) and native Treesitter folding (`za`, `zc`, `zo`) are enabled.

---

## 7. Debugging (nvim-dap + codelldb)

| Key | Action |
|---|---|
| `Space d b` | Toggle breakpoint |
| `F5` | Start / continue |
| `F10` / `F11` / `F12` | Step over / into / out |
| `Space d s` / `d n` / `d i` / `d o` | The same without function keys (F11 is fullscreen in Konsole, GNOME Terminal and Windows Terminal; macOS sends media keys) |
| `Space d u` | Toggle the debug UI (it opens and closes automatically) |

For Rust, `F5` without a session lists the debuggable targets (as `Space r d`); `Space r N` debugs what is under the cursor. `.vscode/launch.json` is only read when the **cwd is trusted**. Elsewhere it is ignored and you see a warning.
Both `"type": "lldb"` and `"codelldb"` work; the VS Code-only `"cargo": {...}` block does not, use `"program"`.

---

## 8. Formatting

Files are formatted automatically **on save** (conform.nvim):
Rust → `rustfmt` (trusted locations only) · Lua → `stylua` · TOML → `taplo`. Any other filetype falls back to its LSP formatter.
To save once without formatting: `:noautocmd w`.

---

## 9. Git (gitsigns)

Signs in the gutter show added, changed and removed lines. Commands: `:Gitsigns preview_hunk`, `:Gitsigns blame_line`, `:Gitsigns reset_hunk`, `:Gitsigns next_hunk`.

---

## 10. Updating plugins safely

Never update blindly. Use this procedure:
```vim
:Lazy update
```
In your rustim checkout:

```sh
git diff lazy-lock.json
```

That shows which plugins moved. For each one, skim the upstream commits
(`:Lazy log` shows them). Then accept the update with
`git commit -am "update plugins"`, or reject it with
`git checkout lazy-lock.json` followed by `:Lazy restore`.

With your own plugins in `lua/user/plugins/`, `:Lazy update` writes
`lua/user/lazy-lock.json` instead, and rustim's own pins come back from the
repo file on the next start (see §13).

- blink.cmp is rebuilt from source (`cargo build --release`) on update. No prebuilt binaries are downloaded.
- LuaRocks is disabled and there is no automatic update checker.
- Update rust-analyzer and rustfmt with `rustup update`, **not** Mason.
- Update Mason tools with `:Mason` → `U`.

---

## 10a. Multi-buffer editing (quicker.nvim + grug-far.nvim)

Zed-style editing of many files at once:
- **Quickfix as a buffer:** any quickfix/location list (`Space q`, Telescope `Ctrl-q`, `:grep`) opens with quicker.nvim. Edit the lines like normal text and `:w`: every changed line is written back to its file. `>` / `<` show / hide context lines.
- **Search & replace buffer:** `Space s r` opens grug-far (ripgrep). Type search, replacement, file filter and paths; results update live, edit them in place and sync, or replace all. ripgrep's own config file is ignored (`--no-config`), and flags that make ripgrep start other programs (`--pre`, `--hostname-bin`, ...) are refused. With `ast-grep` installed, a structural search engine is added.

## 10b. Jujutsu (jj)

Works in a **trusted** repository that has a `.jj` folder (jj's repo config can name programs that jj runs, so untrusted repos are refused):
`:JjStatus`, `:JjLog [revset]`, `:JjDiff [rev]`, `:Jj <any subcommand>`, `:JjTui` (lazyjj or jjui in a floating terminal). The statusline shows the current change id, bookmarks, and `!` on conflicts. gitsigns keeps working in colocated (`jj git init --colocate`) repos.

## 10c. Other systems & terminals

The same config runs on Linux (WSL included) and macOS, in any terminal, over SSH and in tmux. All differences live in `lua/config/platform.lua`. Native Windows is on the [roadmap](docs/ROADMAP.md): the Windows rows below describe code that exists but is not tested or supported yet.

| Topic | Behaviour | Override |
|---|---|---|
| Colours | Nvim detects truecolor itself (also through tmux/SSH). Without it, every theme colour falls back to the nearest of the 256 xterm colours | `NVIM_TRUECOLOR=1` / `0` |
| Icons | Auto-detected: Nerd Font glyphs only when a Nerd Font is installed locally (fontconfig on Linux/BSD, font dirs on macOS/Windows) or in terminals with built-in Nerd Font symbols (kitty, Ghostty, WezTerm). Off on the Linux console, Windows console host and macOS Terminal; kept on over SSH/WSL (client fonts are unknowable). When off, `which-key`, `mini.icons`, `lualine`, `blink.cmp` and `grug-far`/`quicker` use plain ASCII/text | `NVIM_NERD_FONT=1` / `0` |
| Borders | Rounded; single lines on the Linux console or a non-UTF-8 locale | — |
| Clipboard | Local: wl-copy / xclip / pbcopy / win32yank / clip.exe. Over SSH: copy goes to *your* machine via OSC 52; `Space p` pastes the last yank | `NVIM_CLIPBOARD=osc52` / `system` |
| Function keys | Every `F` key has a `Space` alternative (see Debugging) | — |
| Alt keys | `Alt-j/k` also as `Space r m` / `Space r M` | — |
| Windows (planned, untested) | PowerShell 7 as `:!` shell; `NVIM_TRUSTED_ROOTS` separated with `;`; trust paths compared case-insensitively; telescope-fzf-native built with cmake | — |
| rust-analyzer | Always `$CARGO_HOME/bin` (or `~/.cargo/bin`), `.exe` on Windows; never from PATH or Mason | `CARGO_HOME` |
| codelldb | Mason's build for the OS (`liblldb.so` / `.dylib` / `.dll`) | — |

tmux: add `set -g set-clipboard on` and `set -as terminal-features ',*:RGB'` to `~/.tmux.conf` for OSC 52 and truecolor.

## 11. Security defaults (for reference)

| Setting | Value | Why |
|---|---|---|
| `exrc` | off | Repos cannot run `.nvim.lua` / `.exrc` |
| `modeline` | off | Files cannot set options |
| rust-analyzer | trust-gated | Prevents `build.rs` / proc-macro execution in untrusted repos |
| launch.json | trust-gated | Prevents malicious debug configs |
| rustfmt on save | trust-gated | `rust-toolchain.toml` can name a toolchain inside the repo |
| CodeLens / runnables / debuggables / neotest | trust-gated on cargo's folder | Dependency sources show `Run` lenses too |
| grug-far | `--no-config`, program-starting rg flags refused | ripgrep can run programs (`--pre`, `--hostname-bin`) |
| jj | trusted repos only | Repo config can name programs (signing, diff tools) |
| LuaRocks | disabled | Smaller supply-chain surface |
| blink.cmp | built locally | No downloaded binaries |
| install.sh | Neovim and tree-sitter pinned and SHA-256-checked; `--no-deps` downloads nothing | A changed download is refused |
| Trusted roots | `~` and `/` refused, also in `vim.g.rustim_trusted_roots` and `NVIM_TRUSTED_ROOTS` | One setting must not trust every repo you clone |

---

## 12. File layout

```
~/.config/rustim -> <your checkout>    (or ~/.config/nvim with --as-default)
├── install.sh             installer (dependencies, links, backups, uninstall; never overwrites)
├── bin/rustim             launcher: NVIM_APPNAME=rustim, `rustim <sub>` -> bin/rustim-<sub>
├── docs/                  REMOTE.md (SSH editing), ROADMAP.md, user-example/ (templates)
├── init.lua               lazy.nvim bootstrap & setup
├── lazy-lock.json         pinned plugin commits (commit this!)
└── lua/
    ├── user/              YOUR settings, ignored by git (see §13)
    ├── config/
    │   ├── platform.lua   OS + terminal differences (paths, clipboard, colours, icons)
    │   ├── run_gate.lua   trust check for every cargo / debugger start
    │   ├── jj.lua         Jujutsu commands + statusline
    │   ├── options.lua    editor + security options
    │   ├── keymaps.lua    global keys
    │   ├── autocmds.lua   yank highlight, LSP keys
    │   ├── trust.lua      trust logic + :Trust commands
    │   ├── lockfile.lua   which lazy-lock.json lazy.nvim uses (repo or lua/user)
    │   ├── rust_library.lua  rust-analyzer in dependency / std sources
    │   └── ui_select.lua  vim.ui.select via Telescope
    └── plugins/           one file per area (ui, treesitter, telescope,
                           completion, lsp, mason, rust, dap, format,
                           test, multibuffer, autopairs)
```
To add a plugin, create a file in `lua/plugins/` that returns a lazy.nvim spec, restart Neovim, then commit the lockfile.

---

## 13. Your own settings (`lua/user/`)

Do not edit rustim's own files for personal changes: `git pull` would fight
with them, and they could end up in a commit. Put them into `lua/user/` in your
checkout instead. Git ignores that folder. Start from the templates:

```sh
cp -R docs/user-example lua/user
```

| File | When it runs | Use it for |
|---|---|---|
| `lua/user/settings.lua` | first, before rustim sets anything up | `vim.g.rustim_trusted_roots`, `vim.g.mapleader` |
| `lua/user/init.lua` | last, after all plugins | your options, keys, autocommands |
| `lua/user/plugins/*.lua` | with rustim's plugins | extra lazy.nvim plugin specs |

Every file is optional. An error in one of them is shown as a message, and
rustim still starts.

- `vim.g.rustim_trusted_roots = { "~/code", "~/work" }` **replaces** the default
  trusted folders `~/dev`, `~/projects`, `~/work`. `NVIM_TRUSTED_ROOTS` still adds
  to whatever list is in use. Your home folder and `/` are refused, as with
  `:Trust`.
- `settings.lua` runs before rustim's own options, so set options in
  `init.lua`: in `settings.lua` rustim would overwrite them.
- Once `lua/user/plugins/` exists, lazy.nvim records commits in
  `lua/user/lazy-lock.json` (ignored by git), not in the repo's `lazy-lock.json`.
  On every start rustim copies its own pins from the repo file into it, so
  rustim's plugins stay pinned and a `git pull` that moves a pin moves it for
  you too. To change rustim's own pins (as a maintainer), move
  `lua/user/plugins/` aside first, so `:Lazy update` writes the repo file.
- With `install.sh --copy`, edit `lua/user/` in the copy (`~/.config/rustim`).
