# Contributing to rustim

Thanks for helping. A few rules keep rustim safe and readable.

## Security first

- Never weaken the trust gate (`lua/config/trust.lua`, `lua/config/run_gate.lua`),
  `exrc`/`modeline` being off, or the "remote files are never trusted" rule.
- Anything that starts a program must say where its arguments come from, and why
  a hostile file, repository or remote machine cannot choose that program.
- Security problems: please report them privately to the maintainer (GitHub:
  rezaie01) before opening a public issue.

## Code style

- Write for a reader who is new to the file. Explain *why* in plain English,
  not what each line does.
- Shell scripts are POSIX `sh`, not bash, unless the file says otherwise. Scripts
  that run on a remote machine may use only `/bin/sh` and POSIX utilities.
- One plugin per file in `lua/plugins/`. Commit `lazy-lock.json` when it changes.

## Tests

Every change needs a test that runs offline and never touches your real config.
The *Tests* section in the [README](README.md) lists the suites. Always point
`XDG_STATE_HOME` at a throwaway folder, so a test can never change your real trust
list. Tests for remote editing use a mock `ssh`. They never contact a real host.

## License

By contributing you agree that your work is licensed under Apache-2.0, like the
rest of rustim.
