# rustim roadmap

rustim keeps a short list of "special features": things a plain Neovim config
does not do. Each one must keep the [security model](../README.md#security-model)
intact. A feature that would run code from a file or a remote machine without
your consent does not ship.

## Shipped

- **Remote editing over plain SSH.** `rustim ssh host` and `:RemoteEdit`. The
  remote side needs only `/bin/sh`. See [REMOTE.md](REMOTE.md).
- **Same editing as root.** Root login, `sudo` and `su` all give the same
  features as a normal user. The first root write in each buffer needs a typed
  confirmation.

## Next candidates

These are ideas, not promises. Open an issue to discuss one before you build it.

- **Remote browsing and grep.** Pick and search remote files from Telescope,
  still with nothing but `/bin/sh` on the server.
- **Project-based remote editing (add-on).** LSP, formatters and
  project-wide search for a remote project, as an optional add-on, never in the
  core. The goal: no setup on the remote at all, and fast enough to feel local.
  Ideas under consideration: rust-analyzer *on* the remote for a project you
  trusted there (if a toolchain is present), or a local, read-only, incremental
  mirror of the project that local tools can index. Remote code still never
  runs locally without `:Trust`.
- **Native Windows.** Today rustim supports Linux (WSL included) and macOS.
  Windows needs: an installer that is not POSIX sh (PowerShell), launchers
  instead of the `bin/` shell scripts, and a remote-editing transport without
  OpenSSH ControlMaster, which Windows' OpenSSH does not offer. Parts of
  `lua/config/platform.lua` already handle Windows paths; they are untested.
- **Trust audit view.** One screen that shows why a buffer is or is not trusted
  and which parent `.cargo/config.toml` / `rust-toolchain.toml` files apply.

## How a feature gets in

1. A short design note in the issue: what it does, what the remote or project
   must provide, and what an attacker controlling that side could do.
2. Tests that run offline (mock `ssh`, private `XDG_*` folders), as in `tests/`.
3. Plain-English comments in the code that explain the *why*.
