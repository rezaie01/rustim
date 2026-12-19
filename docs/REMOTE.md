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

- `:RemoteEdit user@host:/path/to/file` (key: `<leader>Re`)
- `:RemoteBrowse user@host:/etc` (key: `<leader>Rb`)
- `:edit rustim-ssh://user@host//abs/path` (two slashes `//` for an absolute remote path; one slash `/` for a path relative to the remote `$HOME`)

#### Remote folder popup (`:RemoteBrowse`)

`:RemoteBrowse` opens the remote folder in a popup with the same keys as the local File Browser. Press `<C-/>` (or `<F1>`; in Normal mode also `?` or `<leader>`) to see this popup's keys and run one directly:

| Insert | Normal | Action |
| --- | --- | --- |
| `<CR>` | `<CR>` | Open file / enter folder (`../` goes up) |
| `<C-g>` | `g` | Parent folder |
| `<A-c>` | `c` | New file (a name ending in `/` makes a folder; never overwrites) |
| `<A-n>` | `n` | New folder (nested names like `a/b` are fine) |
| `<A-d>` | `d` | Delete, after a `[y/N]` question |

- Names are relative to the folder shown: absolute paths, `.` / `..` parts and control characters are refused.
- Symbolic links are shown as `name@` (`name@/` for a link to a folder). Deleting a link removes only the link; its target stays.
- Deleting a folder first tells you how many items it holds. Just before deleting, rustim checks again that the path is still the same kind of thing (file, folder or link); if it changed in the meantime, nothing is deleted. `/` and your remote home folder (or any folder containing it) are never deleted.
- Every name reaches the remote shell only quoted (`'...'`) and after `--`, inside the script sent on stdin (never in the SSH command line), so names like `-rf`, `$(...)`, `*` or quotes stay literal.
- Without a UI or without Telescope, `:RemoteBrowse` falls back to a plain list (open / enter only).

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

## Saved Connections, Profiles and Password Logins

### Profiles

Every host you open is remembered in `stdpath("state")/remote_hosts.json`
(mode `0600`). Like Tabby's saved SSH connections, an entry can be turned into
a profile with `:RemoteProfile [host]` (`Space R p`, or `<C-e>` / `<C-n>` in the
remote popups):

| Field | Effect |
|---|---|
| Name | Alias: `:RemoteEdit lab:/etc/hosts`, `rustim-ssh://lab//etc/hosts`, `:RemoteShell lab` |
| Auth | `auto` (default), `key` (never ask for a password: `PasswordAuthentication=no`), `password` (skip keys: avoids "Too many authentication failures" with a full agent) |
| Identity file | `-i <file>` with `IdentitiesOnly=yes` (absolute path or `~/...`) |
| Jump host | `-J` chain, `[user@]host[:port][,...]` |
| Start directory | Where `:RemoteBrowse` starts |
| Keyring | Keep the password in the OS keyring (`secret-tool`, Linux): `yes`, `no`, or `ask` after the next password login |

Your `~/.ssh/config` keeps working as before: profiles only add options on top.
Every field is validated (no `-` prefixes, no control characters, every jump hop
parsed like a host) so a profile cannot inject SSH options.

### Password, one-time code and host-key prompts

Scripted SSH calls always run with `BatchMode=yes`, so ssh can never write a
prompt over the editor or wait for input nobody can see. When a host needs a
person (password, keyboard-interactive / OTP, an unknown host key, a key
passphrase), rustim:

1. starts one `ssh -N -o ControlMaster=yes` login on a private pseudo-terminal;
2. shows each of ssh's own prompts in Neovim's command line: secrets through
   `inputsecret()` (not echoed, not in history), host-key questions as plain text
   with the fingerprint;
3. once logged in, every read, write, check and directory listing reuses that
   connection (socket in a private `0700` directory; it stays up for 10 idle
   minutes, like `rustim ssh`), then retries what you asked for.

Where the password goes: from your keyboard to ssh's terminal. It is never in a
command line, an environment variable, a file, the host list or the undo
history, and rustim drops it right after the prompt is answered. With the
keyring on, it is stored and looked up through `secret-tool` on stdin/stdout.
Background checks never log in: if the connection is gone they wait until you
touch the file yourself.

`:RemoteConnect [host]` logs in on purpose (for example before a long session);
`:RemoteDisconnect [host]` closes the shared connection. `:RemoteForget` still
clears the cached `sudo`/`su` passwords (a separate, 5-minute in-memory cache).

## When Someone Else Edits the Remote File

A remote buffer remembers the POSIX `cksum` of the version it was opened or last
saved at. rustim behaves like Neovim does for local files (`autoread`, the
"file changed since reading it" warning), with the remote round trip in mind:

| Situation | What happens |
|---|---|
| Remote changed, you have **no** unsaved edits | The buffer reloads by itself (when `'autoread'` is on, the Neovim default) and says so. Your cursor and view stay where they were. |
| Remote changed, you **have** unsaved edits | Your text is never touched. The buffer is flagged (`b:rustim_remote_changed`) and you get one warning per remote version. |
| Remote file deleted | Your buffer is kept and flagged as `deleted`; `:w` recreates the file. |
| You `:w` after the remote changed | The write is refused on the remote side (compare-and-swap on the `cksum`). With a UI you are asked: **Diff**, **Overwrite**, or **Cancel**. |

Commands (all under `Space R`):

- `:RemoteCheck` (`Space R c`): check now.
- `:RemoteDiff` (`Space R d`): the current remote version in a read-only split,
  diffed against your buffer. `do` pulls a remote hunk into your buffer; close the
  split to end the diff. The split is a scratch buffer and can never be written
  back to the host.
- `:RemoteReload` (`Space R r`): load the remote version. With unsaved edits it
  refuses; `:RemoteReload!` takes the remote version, and one `u` brings yours
  back.
- `:w!`: keep your version and overwrite the remote file.

When checks run: on `BufEnter`, `FocusGained` and `CursorHold`, at most once
every 5 seconds per buffer, in the background (the editor never waits for
the network). They only compute `cksum` on the host, so no file content is
transferred, and they use `BatchMode=yes` with a 5 second connect timeout, so a
check can never ask for a password or hang. Buffers opened through `sudo`/`su`
are only checked on `:RemoteCheck`, because a check needs the elevation password.

| Setting | Default | Effect |
|---|---|---|
| `vim.g.rustim_remote_check_interval` | `5` | Seconds between automatic checks per buffer; `0` turns automatic checks off (`:RemoteCheck` still works) |
| `vim.g.rustim_remote_autoreload` | follows `'autoread'` | `false`: never reload by itself, only flag and warn |

Why not watch the file live (inotify over SSH)? It would need a long-running
process and a tool such as `inotifywait` on every host, and it still cannot see
edits made while the connection was down. A cheap check at the moments you look
at the buffer, plus the guarded write, covers every case with nothing installed
on the host.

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
