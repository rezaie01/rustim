#!/bin/sh
# Offline tests for install.sh and the bin/rustim launcher.
#
#   sh tests/install.sh
#
# Every case runs with a throwaway HOME and a PATH that holds only basic
# utilities plus small fake programs (a fake apt-get, curl, nvim ...). So the
# tests never touch your real config, never download anything and never run
# a real package manager.

set -u

ROOT=$(cd -P -- "$(dirname -- "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/rustim-install-test.XXXXXX")
trap 'rm -rf -- "$T"' EXIT

passed=0 failed=0
ok()   { passed=$((passed + 1)); printf '  [PASS] %s\n' "$1"; }
fail() { failed=$((failed + 1)); printf '  [FAIL] %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/         /'; }

# Basic utilities the installer and launcher need, nothing else.
SYS=$T/sys
mkdir -p "$SYS"
for c in sh awk sed dirname basename uname id date mkdir ln rm readlink cut \
         mktemp cp mv cat grep chmod head tr ls env sha256sum shasum true; do
  # System folders first (a shell may wrap a command like rm), then PATH.
  # Only real paths: `command -v` prints alias text for an alias.
  for p in "/usr/bin/$c" "/bin/$c" "$(command -v "$c" 2>/dev/null)"; do
    case $p in /*) [ -x "$p" ] && { ln -s "$p" "$SYS/$c"; break; } ;; esac
  done
done

# A fresh HOME, and a stub folder that comes first on PATH. Stubs are
# created per case with stub NAME 'shell code'.
fresh() {
  H=$T/home.$1; STUB=$T/stub.$1
  rm -rf -- "$H" "$STUB"; mkdir -p "$H" "$STUB"
}
stub() {
  printf '#!/bin/sh\n%s\n' "$2" > "$STUB/$1"; chmod +x "$STUB/$1"
}
# All tools present: stubs for every command the dependency step checks.
all_tools() {
  for c in git curl tar gunzip unzip cc make rg tree-sitter; do stub "$c" 'exit 0'; done
  stub rustup 'echo "rustup $*" >> "$HOME/rustup.log"'
  stub nvim 'echo "NVIM v0.13.0"'
}
inst() {
  HOME=$H PATH=$STUB:$SYS XDG_CONFIG_HOME= XDG_DATA_HOME= \
    sh "$ROOT/install.sh" "$@" > "$T/out" 2>&1
}
has() { grep -qF -- "$1" "$T/out"; }

echo "== install.sh =="

# 1. A pasted README line with a comment, in a zsh without interactivecomments.
fresh comment; all_tools
if inst --dry-run '#' or: ./install.sh --dry-run to only see && has "ignored a shell comment"; then
  ok "a shell comment passed as arguments is ignored, not an 'unknown option'"
else fail "comment arguments" "$(cat "$T/out")"; fi

fresh unknown; all_tools
if ! inst --bogus && has "unknown option: --bogus"; then
  ok "a real unknown option is still refused"
else fail "unknown option" "$(cat "$T/out")"; fi

# 2. Install and uninstall with every dependency present.
fresh plain; all_tools
if inst && [ -L "$H/.config/rustim" ] && [ "$(readlink "$H/.config/rustim")" = "$ROOT" ] &&
   [ -L "$H/.local/bin/rustim" ] && has "ok: Neovim 0.13.0" && has "ok: tree-sitter CLI" &&
   grep -q "component add rust-analyzer rustfmt clippy" "$H/rustup.log"; then
  ok "install: links config + launcher; present tools are only checked"
else fail "install with all tools" "$(cat "$T/out")"; fi
if inst --uninstall && [ ! -e "$H/.config/rustim" ] && [ ! -e "$H/.local/bin/rustim" ]; then
  ok "uninstall removes what install made"
else fail "uninstall" "$(cat "$T/out")"; fi

# 3. Missing tools: the plan in --dry-run, and nothing changed.
fresh missing
stub apt-get 'exit 0'
if inst --dry-run && has "apt-get install -y git curl tar gzip unzip build-essential ripgrep" &&
   has "would install Neovim 0.13.0" && has "would install tree-sitter 0.27.3" &&
   has "would install rustup with rust-analyzer, rustfmt and clippy" &&
   [ ! -e "$H/.local" ] && [ ! -e "$H/.config" ]; then
  ok "dry run lists packages, Neovim, tree-sitter, rustup and changes nothing"
else fail "dry run with missing tools" "$(cat "$T/out")"; fi

# 4. A download whose hash does not match the one in install.sh is refused.
fresh badhash; all_tools; rm "$STUB/nvim"
stub curl 'while [ $# -gt 0 ]; do [ "$1" = -o ] && { echo evil > "$2"; shift; }; shift; done'
if ! inst && has "refused" && [ ! -e "$H/.local/share/rustim-deps/nvim.tar.gz" ] &&
   [ ! -e "$H/.local/share/rustim-deps/nvim" ]; then
  ok "a download with the wrong SHA-256 is refused and deleted"
else fail "hash check" "$(cat "$T/out")"; fi

# 5. Too-old Neovim: --no-deps refuses, as before.
fresh old; all_tools; stub nvim 'echo "NVIM v0.11.0"'
if ! inst --no-deps && has "Neovim 0.11.0 is too old"; then
  ok "--no-deps: too-old Neovim stops the install"
else fail "--no-deps old nvim" "$(cat "$T/out")"; fi

# 6. --no-deps never installs, only reports.
fresh nodeps; stub nvim 'echo "NVIM v0.13.0"'; stub apt-get 'echo CALLED >> "$HOME/apt.log"'
if inst --no-deps && has "missing: git" && [ ! -e "$H/apt.log" ]; then
  ok "--no-deps reports missing tools and installs nothing"
else fail "--no-deps" "$(cat "$T/out")"; fi

# 7. Uninstall removes our nvim link from BIN_DIR, but never a foreign one.
fresh links; all_tools
mkdir -p "$H/.local/bin" "$H/.local/share/rustim-deps/nvim/bin"
ln -s "$H/.local/share/rustim-deps/nvim/bin/nvim" "$H/.local/bin/nvim"
ln -s /usr/bin/true "$H/.local/bin/tree-sitter"
if inst --uninstall && [ ! -L "$H/.local/bin/nvim" ] && [ -L "$H/.local/bin/tree-sitter" ]; then
  ok "uninstall removes only dependency links that point into rustim-deps"
else fail "uninstall dependency links" "$(cat "$T/out")"; fi

# 8. A foreign config folder stops the install before any dependency is installed.
fresh conflict; stub apt-get 'echo CALLED >> "$HOME/apt.log"'
mkdir -p "$H/.config/rustim"
if ! inst && has "already exists and is not ours" && [ ! -e "$H/apt.log" ] && [ ! -e "$H/.local" ]; then
  ok "a foreign ~/.config/rustim stops the install before dependencies"
else fail "conflict before deps" "$(cat "$T/out")"; fi

# 9. macOS without Command Line Tools: /usr/bin stubs do not count as present.
fresh mac; all_tools; stub brew 'exit 0'
stub uname 'case $1 in -s) echo Darwin ;; -m) echo arm64 ;; esac'
stub xcode-select 'exit 2'
if inst --dry-run && has "would run: xcode-select --install" && has "brew install git"; then
  ok "macOS: missing Command Line Tools detected despite the /usr/bin stubs"
else fail "macOS CLT detection" "$(cat "$T/out")"; fi

echo "== bin/rustim =="

# 10. The launcher prefers the downloaded Neovim and can find tree-sitter.
fresh launcher
deps=$H/.local/share/rustim-deps
mkdir -p "$deps/nvim/bin" "$deps/bin"
printf '#!/bin/sh\necho "deps-nvim APP=$NVIM_APPNAME PATH=$PATH args=$*"\n' > "$deps/nvim/bin/nvim"
chmod +x "$deps/nvim/bin/nvim"
stub nvim 'echo path-nvim'
out=$(HOME=$H PATH=$STUB:$SYS XDG_DATA_HOME= NVIM_APPNAME= RUSTIM_NVIM= sh "$ROOT/bin/rustim" a.rs)
case $out in
  "deps-nvim APP=rustim PATH=$STUB:$SYS:$deps/bin args=a.rs") ok "launcher: downloaded Neovim, rustim-deps/bin appended to PATH" ;;
  *) fail "launcher with rustim-deps" "$out" ;;
esac
out=$(HOME=$H PATH=$STUB:$SYS XDG_DATA_HOME= RUSTIM_NVIM=$STUB/nvim sh "$ROOT/bin/rustim")
[ "$out" = path-nvim ] && ok "launcher: RUSTIM_NVIM still wins" || fail "RUSTIM_NVIM override" "$out"
rm -rf -- "$deps"
out=$(HOME=$H PATH=$STUB:$SYS XDG_DATA_HOME= RUSTIM_NVIM= sh "$ROOT/bin/rustim")
[ "$out" = path-nvim ] && ok "launcher: without rustim-deps, nvim from PATH" || fail "launcher plain" "$out"

printf '\n=== Results: %d passed, %d failed ===\n' "$passed" "$failed"
[ "$failed" = 0 ]
