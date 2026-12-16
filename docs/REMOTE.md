# Remote SSH Editing in `rustim`

Edit files on any remote machine you can SSH into — **even if the remote machine has no Neovim, no Vim, no Python, and no Rust**.

The remote host only needs POSIX `/bin/sh` and standard coreutils (`cat`, `dd`, `cksum`, `rm`, `uname`).

---

## Two Workflows

### 1. Local-Initiated Editing (`rustim edit` / `:RemoteEdit` / `:RemoteBrowse`)

From your local terminal:

```sh
rustim edit user@host:/etc/nginx/nginx.conf
rustim edit rustim-ssh://user@host:2222//etc/hosts
```

Or from inside a running `rustim` session:

- `:RemoteEdit user@host:/path/to/file` (key: `<leader>re`)
- `:RemoteBrowse user@host:/etc` (key: `<leader>rb`)
- `:edit rustim-ssh://user@host//abs/path` (two slashes `//` for an absolute remote path; one slash `/` for a path relative to the remote `$HOME`)

### 2. Inside-SSH Workflow (`rustim ssh` + `redit`)

When you want to work interactively on a remote machine and open files from that shell directly in your **local** `rustim`:

```sh
rustim ssh user@host
```

This opens an interactive SSH session inside a local `rustim` `:terminal` buffer over a shared SSH `ControlMaster` socket (so you only authenticate once) and sets a random per-session `RUSTIM_NONCE` in the remote shell.

Inside that remote shell, `redit` is injected automatically (purely in memory on `bash`/`fish`/`sh`, or via a short-lived private `0700` temp `ZDOTDIR` removed before `.zshrc` runs on `zsh` — works even on a fresh Arch Linux install or a read-only `$HOME`):

- `redit <file>` — opens `<file>` (relative to your live remote working directory) in a local `rustim` split.
- `redit` (no arguments) — opens `:RemoteBrowse` on your current remote directory.
- **Supported shells for automatic `redit` injection:** `bash` (in-memory via `--rcfile /dev/fd/3`, preserving login profile/`~/.bashrc` and tracking live `cwd` via `PROMPT_COMMAND`), `zsh` (macOS default: private `0700` temp `ZDOTDIR` that sources your `.zshenv`/`.zprofile`/`.zshrc`/`.zlogin`, tracks live `cwd` via `precmd_functions`, restores `ZDOTDIR`, and deletes itself before the first prompt), `fish` (`-C`), and `sh`/`dash`/`ash` (`ENV=/dev/fd/3`). On other shells (or if you prefer pasting manually), run `:RemoteHelperSnippet` to copy a one-line `redit()` function, or opt in to `:RemoteInstallHelper` if you want a permanent `~/.local/bin/redit`.
- **Root-owned files (`/etc/*`) & full root parity (`root-login`, `sudo`, `su`):**
  Editing root-owned files has the exact same features (open, write, conflict detection, `:w!`, new files, mode preservation) whether you connected as `root`, elevate via `sudo`, or elevate via `su` (including fresh Arch Linux without `sudo`).
  - **Deliberate per-buffer confirmation:** The first write to any privileged buffer (including direct `root` SSH logins) requires typing `yes` at a prompt showing `root` and the exact path. Subsequent `:w` in the same buffer work seamlessly.
  - **In-memory credential TTL:** Elevation passwords are read via `inputsecret` (never on disk or in SSH argv), held in Neovim memory per host for at most 5 minutes, and can be wiped immediately with `:RemoteForget`.
  - **Unsearchable directories (`/etc/sudoers.d`):** Files inside directories the SSH user cannot search are detected as unreadable (never silently opened as an empty `[New File]`) and offer elevated open via `sudo`/`su`.
- **Inside remote `tmux`:** `redit` automatically wraps the OSC 1337 sequence in a `tmux` passthrough envelope (`ESC Ptmux; ... ESC \`). Enable `set -g allow-passthrough on` in your remote `~/.tmux.conf`.
- **Plain terminal SSH fallback:** If you are already in a regular terminal emulator (not `rustim ssh`), use `:RemoteEdit user@host:/path` from your local `rustim`.

---

## How It Works (and Why It Is Safe)

1. **Login-shell independent transport (`dd bs=1 count=NNN`):**
   Even if the remote login shell is `fish`, `csh`, or `tcsh`, the SSH command argument is a constant bootstrap with zero user data (`exec /bin/sh -c 's=$(dd bs=1 count=NNN 2>/dev/null); eval "$s"'`). All paths are POSIX single-quoted inside the script on stdin, and `dd bs=1` reads the exact script byte count so buffered shells (`dash`, `busybox`) never steal payload bytes from `cat`.
2. **Verified writes & conflict detection:**
   Before touching the target file, the remote script writes incoming bytes to a `0600` noclobber (`set -C`) temp file (no `mktemp` required), verifies POSIX `cksum` + byte count, checks that the remote file has not changed since it was read (refusing to clobber unless you use `:w!`), and commits via copy-over (`cat "$tmp" > "$target"`) to preserve permissions, owner, ACLs, hardlinks, and symlinks.
3. **Hardened security model preserved:**
   - All `rustim-ssh://` buffers and the private `0700` local mirror directory (`stdpath('run')/rustim-remote/`) are **unconditionally untrusted** by `lua/config/trust.lua` — `rust-analyzer`, `rustfmt`, `crates.nvim`, `dap`, and `jj` never run on remote files.
   - Local mirror writes use `noautocmd` so `BufWritePre` formatters never execute.
   - Hostnames, usernames, and ports are strictly validated and separated with `--` to prevent SSH option injection (CVE-2023-51385).
   - `TermRequest` OSC 1337 edit requests require a matching per-session `RUSTIM_NONCE`, a matching remote `uname -n` (blocking nested `ssh A -> ssh B` cross-host writes), zero control characters, length <= 4096, and are rate-limited.
