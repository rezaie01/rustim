#!/bin/sh
# rustim installer.
#
# What it does, in plain words:
#   * Makes this checkout reachable as a Neovim config, by default under the
#     name "rustim" (~/.config/rustim). Neovim picks a config by the
#     NVIM_APPNAME variable, so rustim then lives next to any config you
#     already have instead of replacing it.
#   * Puts a small `rustim` launcher into ~/.local/bin. It starts Neovim with
#     NVIM_APPNAME=rustim, so `rustim file.rs` opens rustim and plain `nvim`
#     stays yours.
#   * Installs what rustim needs and you do not have yet (see "Dependencies"
#     below). Skip that step with --no-deps; then it only reports what is
#     missing.
#
# Dependencies, and where they come from:
#   * git, curl, tar, gzip, unzip, a C compiler, make, ripgrep: your system's
#     package manager (apt, dnf, yum, pacman, zypper, apk or Homebrew). That
#     may ask for your sudo password. On macOS the compiler and make come from
#     the Xcode Command Line Tools.
#   * Neovim and the tree-sitter CLI, only if missing or too old: the official
#     GitHub release, pinned to one version and checked against a SHA-256 hash
#     written in this file. They go to ~/.local/share/rustim-deps, never into
#     system folders, and never replace a Neovim you already have: the rustim
#     launcher uses them, plain `nvim` stays as it was.
#   * rustup with rust-analyzer, rustfmt and clippy: the official rustup
#     installer from https://sh.rustup.rs. Skipped if you already have cargo
#     without rustup (a distro Rust); then add those three yourself.
#
# What it never does:
#   * It never deletes or overwrites a file or folder it did not create.
#     Anything in the way is either left alone (and the install stops) or,
#     with --as-default, moved aside to a timestamped backup.
#   * It never puts anything personal into the checkout. Your own settings go
#     to lua/user/ (ignored by git); see USERGUIDE.md section 13.
#
# Usage: ./install.sh [--as-default] [--copy] [--bin-dir DIR] [--no-deps] [--dry-run]
#        ./install.sh --uninstall [--as-default] [--bin-dir DIR] [--dry-run]
#
# The script is plain POSIX sh so it runs on Linux, macOS, WSL and the BSDs.

set -eu

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------

# The folder this script lives in is the checkout we install. `cd -P` resolves
# symlinks, so running the script through a link still finds the real folder.
SRC=$(cd -P -- "$(dirname -- "$0")" && pwd -P)

CONFIG_HOME=${XDG_CONFIG_HOME:-$HOME/.config}
BIN_DIR=$HOME/.local/bin
APP=rustim            # the NVIM_APPNAME; also the config folder name
AS_DEFAULT=0          # 1: also become ~/.config/nvim (with backup)
COPY=0                # 1: copy the files instead of linking to the checkout
DRY=0                 # 1: print what would happen, change nothing
UNINSTALL=0
DEPS=1                # 0: --no-deps, only report what is missing

# Oldest Neovim we accept: 0.12.3 has the fix for CVE-2026-11487.
MIN_NVIM=0.12.3

# Downloaded dependencies live here, apart from the Neovim data folder of any
# config, so --uninstall and `rm -rf` of one never touch the other.
DEPS_DIR=${XDG_DATA_HOME:-$HOME/.local/share}/rustim-deps

# Pinned releases. To update: change the version, download each file once,
# and write its `sha256sum` here. A download whose hash differs is refused.
NVIM_VERSION=0.13.0
NVIM_SHA_linux_x86_64=c5729f72f4e1928b5a986237f6b9e0751471724734389c3d6110dab857a805a0
NVIM_SHA_linux_arm64=2b7008f7f7dbf794b5d9e9a21422d629b4e46df98954b67eca1e0700c21f98b8
NVIM_SHA_macos_arm64=e7370c530d093f0e3091fb49a0251f541bfa2dcadc09f39acc78521e0f011c47
NVIM_SHA_macos_x86_64=3762e9267659514fd361f3bed754be47ac28b416c4fa83098c88ff2a286eee79
TS_VERSION=0.27.3
TS_SHA_linux_x64=7e2749220beb2aa6cfdde777b71539bd6dfbbcaf6ad5ecf5c2fe19eeeabb2c6e
TS_SHA_linux_arm64=e6f441fac912f570d5acb20102207d72ed7dd45ce4f14db6396e1a72efbbb1e5
TS_SHA_macos_arm64=81bf1414c73c7256cf30bf4c82a9f962b1aee49fa610ff540c5459d02fffba28
TS_SHA_macos_x64=453ba0fee336703215130066b346b12912b15146bedb9fe16d72dbc02b2bdc10

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

say()  { printf '%s\n' "$*"; }
warn() { printf 'rustim: %s\n' "$*" >&2; }
die()  { warn "$*"; exit 1; }

# Run a command, or only show it in --dry-run mode. Every change to your
# files goes through here, so --dry-run really changes nothing.
run() {
  if [ "$DRY" = 1 ]; then
    printf 'would run:'
    printf ' %s' "$@"
    printf '\n'
  else
    "$@"
  fi
}

# Report a change after run(): $1 says what happened, $2 what would happen
# in --dry-run mode, so a dry run never claims it moved or linked anything.
did() {
  if [ "$DRY" = 1 ]; then say "$2"; else say "$1"; fi
}

usage() {
  sed -n '/^# Usage:/,/^# The script/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

# Where does the symlink $1 point? Empty if it is not a symlink.
# `readlink` without flags exists on Linux, macOS and the BSDs.
link_target() {
  if [ -L "$1" ]; then readlink -- "$1"; fi
}

# True if $1 is a symlink that points at this checkout. Only those are ours to
# replace or remove.
is_our_link() {
  [ -L "$1" ] && [ "$(link_target "$1")" = "$SRC" ]
}

# Compare dotted versions: true if $1 >= $2.
version_ge() {
  # Split both on dots and compare field by field as numbers.
  awk -v a="$1" -v b="$2" 'BEGIN {
    na = split(a, x, "."); nb = split(b, y, ".")
    for (i = 1; i <= 3; i++) {
      if ((x[i] + 0) > (y[i] + 0)) exit 0
      if ((x[i] + 0) < (y[i] + 0)) exit 1
    }
    exit 0
  }'
}

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------

while [ $# -gt 0 ]; do
  case $1 in
    --as-default) AS_DEFAULT=1 ;;
    --copy)       COPY=1 ;;
    --dry-run|-n) DRY=1 ;;
    --uninstall)  UNINSTALL=1 ;;
    --no-deps)    DEPS=0 ;;
    --bin-dir)
      [ $# -ge 2 ] || die "--bin-dir needs a folder"
      BIN_DIR=$2; shift ;;
    --bin-dir=*)  BIN_DIR=${1#--bin-dir=} ;;
    -h|--help)    usage; exit 0 ;;
    # A word starting with "#" is a shell comment that reached us as an
    # argument. zsh does that when its option `interactivecomments` is off
    # (the default in an interactive zsh), e.g. after pasting a README line.
    # Everything from there on is the comment, so it is ignored, not an error.
    \#*)
      warn "ignored a shell comment passed as arguments: $*"
      break ;;
    *)            usage >&2; die "unknown option: $1" ;;
  esac
  shift
done

case $BIN_DIR in
  /*) ;;
  *) die "--bin-dir must be an absolute path, got: $BIN_DIR" ;;
esac

# Sanity check: are we really next to a rustim checkout?
[ -f "$SRC/init.lua" ] && [ -d "$SRC/lua/config" ] ||
  die "$SRC does not look like a rustim checkout (no init.lua / lua/config)"

DEST=$CONFIG_HOME/$APP
DEFAULT_DEST=$CONFIG_HOME/nvim
LAUNCHER=$BIN_DIR/rustim
# The launcher links into the checkout, or into the copy with --copy, so that
# a copy keeps working after the checkout is gone.
LAUNCHER_TARGET=$SRC/bin/rustim
[ "$COPY" = 1 ] && LAUNCHER_TARGET=$DEST/bin/rustim

# ---------------------------------------------------------------------------
# Uninstall: remove only what install created (links to this checkout and
# the launcher). Copies and backups are left for you to delete by hand.
# ---------------------------------------------------------------------------

if [ "$UNINSTALL" = 1 ]; then
  # The default config location is only touched when you name --as-default.
  if [ "$AS_DEFAULT" = 1 ]; then set -- "$DEST" "$LAUNCHER" "$DEFAULT_DEST"
  else set -- "$DEST" "$LAUNCHER"; fi
  # Links to downloaded dependencies, but only those that point into DEPS_DIR.
  for tool in nvim tree-sitter; do
    case $(link_target "$BIN_DIR/$tool") in
      "$DEPS_DIR"/*) run rm -- "$BIN_DIR/$tool"
                     did "removed $BIN_DIR/$tool" "would remove $BIN_DIR/$tool" ;;
    esac
  done
  for p in "$@"; do
    if is_our_link "$p" || { [ "$p" = "$LAUNCHER" ] && [ -L "$p" ] &&
         { [ "$(link_target "$p")" = "$SRC/bin/rustim" ] ||
           [ "$(link_target "$p")" = "$DEST/bin/rustim" ]; }; }; then
      run rm -- "$p"
      did "removed $p" "would remove $p"
    elif [ -e "$p" ] || [ -L "$p" ]; then
      warn "left $p alone: it was not created by this installer"
    fi
  done
  say "Your plugin data stays in ${XDG_DATA_HOME:-$HOME/.local/share}/$APP and" \
      "${XDG_STATE_HOME:-$HOME/.local/state}/$APP; delete those by hand if you want."
  [ -d "$DEPS_DIR" ] && say "Downloaded Neovim / tree-sitter stay in $DEPS_DIR;" \
      "delete it by hand if nothing else uses them. rustup: \`rustup self uninstall\`."
  [ "$DRY" = 1 ] && say "Dry run: nothing was changed."
  exit 0
fi

# ---------------------------------------------------------------------------
# Dependencies
# ---------------------------------------------------------------------------

have() { command -v "$1" >/dev/null 2>&1; }

OS=$(uname -s)
ARCH=$(uname -m)

# Run a command as root: directly if we are root, else through sudo.
as_root() {
  if [ "$(id -u)" = 0 ]; then run "$@"
  elif have sudo; then run sudo "$@"
  else return 1; fi
}

# The first package manager we know, or empty.
pkg_manager() {
  for pm in brew apt-get dnf yum pacman zypper apk; do
    if have "$pm"; then printf '%s\n' "$pm"; return 0; fi
  done
}

# The package that provides command $2 for package manager $1. Names differ
# between distributions, mostly for the C compiler and ripgrep's "rg".
pkg_for() {
  case $1:$2 in
    apt-get:cc)   echo build-essential ;;
    apk:cc)       echo build-base ;;
    *:cc)         echo gcc ;;
    apt-get:make) echo build-essential ;;
    apk:make)     echo build-base ;;
    *:rg)         echo ripgrep ;;
    *:gunzip)     echo gzip ;;
    *)            echo "$2" ;;
  esac
}

# Install packages $2... with package manager $1.
pkg_install() {
  pm=$1; shift
  case $pm in
    brew)    run brew install "$@" ;;
    apt-get) as_root apt-get update && as_root apt-get install -y "$@" ;;
    dnf)     as_root dnf install -y "$@" ;;
    yum)     as_root yum install -y "$@" ;;
    pacman)  as_root pacman -S --needed --noconfirm "$@" ;;
    zypper)  as_root zypper --non-interactive install "$@" ;;
    apk)     as_root apk add "$@" ;;
  esac
}

# Print the SHA-256 of file $1 (sha256sum on Linux, shasum on macOS).
sha256_of() {
  if have sha256sum; then sha256sum -- "$1" | cut -d' ' -f1
  else shasum -a 256 -- "$1" | cut -d' ' -f1; fi
}

# Download URL $1 to file $2 and refuse it unless its hash is $3.
fetch() {
  run curl --proto '=https' --tlsv1.2 -fsSL -o "$2" "$1"
  [ "$DRY" = 1 ] && return 0
  got=$(sha256_of "$2")
  if [ "$got" != "$3" ]; then
    rm -f -- "$2"
    die "download of $1 has SHA-256 $got, expected $3; refused"
  fi
}

# Make $BIN_DIR/$1 a link to $2, but only if no "$1" is on PATH at all and the
# name is free: we never shadow or replace a program you already have.
offer_on_path() {
  if have "$1" || [ -e "$BIN_DIR/$1" ] || [ -L "$BIN_DIR/$1" ]; then return 0; fi
  run mkdir -p -- "$BIN_DIR"
  run ln -s -- "$2" "$BIN_DIR/$1"
  did "linked $BIN_DIR/$1 -> $2" "would link $BIN_DIR/$1 -> $2"
}

# The Neovim version on PATH ("0.13.0"), or empty.
nvim_version() {
  have nvim || return 0
  # First line looks like "NVIM v0.13.0" (maybe with a "-dev" suffix).
  nvim --version 2>/dev/null | sed -n '1s/^NVIM v\([0-9.]*\).*/\1/p'
}

# 1. Small system tools: everything else is fetched or built with them.
deps_system() {
  missing=
  for c in git curl tar gunzip unzip cc make rg; do
    have "$c" || missing="$missing $c"
  done
  # On macOS /usr/bin/git, cc and make always exist, even without the Command
  # Line Tools: they are stubs that only open the install dialog. So ask
  # xcode-select whether the real tools are there.
  if [ "$OS" = Darwin ] && ! xcode-select -p >/dev/null 2>&1; then
    for c in git cc make; do
      case " $missing " in *" $c "*) ;; *) missing="$missing $c" ;; esac
    done
  fi
  [ -n "$missing" ] || { say "ok: system tools present"; return 0; }

  if [ "$OS" = Darwin ]; then
    # The compiler and make come with Apple's Command Line Tools, not brew.
    case $missing in *" cc"*|*" make"*)
      run xcode-select --install || true
      warn "macOS asks you to install the Command Line Tools in a dialog;" \
           "run this installer again when that has finished." ;;
    esac
  fi

  pm=$(pkg_manager)
  pkgs=
  for c in $missing; do
    [ "$OS" = Darwin ] && { [ "$c" = cc ] || [ "$c" = make ]; } && continue
    # git comes with the Command Line Tools too, unless brew can add it.
    [ "$OS" = Darwin ] && [ "$c" = git ] && [ -z "$pm" ] && continue
    p=$(pkg_for "$pm" "$c")
    case " $pkgs " in *" $p "*) ;; *) pkgs="$pkgs $p" ;; esac
  done
  [ -n "$pkgs" ] || return 0
  # shellcheck disable=SC2086  # $pkgs is a list of plain package names
  if [ -z "$pm" ] || ! pkg_install "$pm" $pkgs; then
    die "could not install:$pkgs. Install them with your package manager" \
        "and run this installer again (or use --no-deps)."
  fi
  did "installed:$pkgs" "would install:$pkgs"
}

# 2. Neovim, only if missing or older than MIN_NVIM.
deps_nvim() {
  v=$(nvim_version)
  if [ -n "$v" ] && version_ge "$v" "$MIN_NVIM"; then
    say "ok: Neovim $v"; return 0
  fi
  if [ -x "$DEPS_DIR/nvim/bin/nvim" ]; then
    say "ok: Neovim from $DEPS_DIR/nvim"; return 0
  fi
  if [ "$OS" = Linux ] && have apk; then
    # Alpine uses musl; the official build needs glibc, so take Alpine's own.
    as_root apk add neovim || die "could not install Neovim with apk"
    return 0
  fi
  case $OS:$ARCH in
    Linux:x86_64)              plat=linux-x86_64 sha=$NVIM_SHA_linux_x86_64 ;;
    Linux:aarch64|Linux:arm64) plat=linux-arm64  sha=$NVIM_SHA_linux_arm64 ;;
    Darwin:arm64)              plat=macos-arm64  sha=$NVIM_SHA_macos_arm64 ;;
    Darwin:x86_64)             plat=macos-x86_64 sha=$NVIM_SHA_macos_x86_64 ;;
    *) die "no Neovim build for $OS/$ARCH; install Neovim >= $MIN_NVIM yourself" ;;
  esac
  dir=$DEPS_DIR/nvim-$NVIM_VERSION-$plat
  run mkdir -p -- "$DEPS_DIR"
  fetch "https://github.com/neovim/neovim/releases/download/v$NVIM_VERSION/nvim-$plat.tar.gz" \
        "$DEPS_DIR/nvim.tar.gz" "$sha"
  run rm -rf -- "$dir"                 # a half-finished earlier attempt
  run mkdir -p -- "$dir"
  run tar -xzf "$DEPS_DIR/nvim.tar.gz" -C "$dir" --strip-components=1
  run rm -f -- "$DEPS_DIR/nvim.tar.gz"
  # "nvim" always points at the version in use; the launcher looks there.
  run ln -sfn -- "$dir" "$DEPS_DIR/nvim"
  did "installed Neovim $NVIM_VERSION to $dir" "would install Neovim $NVIM_VERSION to $dir"
  if [ -n "$v" ]; then
    warn "your nvim on PATH ($v) is older than $MIN_NVIM and stays as it is;" \
         "the rustim command uses $NVIM_VERSION"
  fi
  offer_on_path nvim "$DEPS_DIR/nvim/bin/nvim"
}

# 3. tree-sitter CLI: nvim-treesitter compiles the parsers with it.
deps_tree_sitter() {
  if have tree-sitter || [ -x "$DEPS_DIR/bin/tree-sitter" ]; then
    say "ok: tree-sitter CLI"; return 0
  fi
  if [ "$OS" = Linux ] && have apk; then
    as_root apk add tree-sitter-cli || die "could not install tree-sitter-cli with apk"
    return 0
  fi
  case $OS:$ARCH in
    Linux:x86_64)              plat=linux-x64   sha=$TS_SHA_linux_x64 ;;
    Linux:aarch64|Linux:arm64) plat=linux-arm64 sha=$TS_SHA_linux_arm64 ;;
    Darwin:arm64)              plat=macos-arm64 sha=$TS_SHA_macos_arm64 ;;
    Darwin:x86_64)             plat=macos-x64   sha=$TS_SHA_macos_x64 ;;
    *) die "no tree-sitter build for $OS/$ARCH; install the tree-sitter CLI yourself" ;;
  esac
  run mkdir -p -- "$DEPS_DIR/bin"
  fetch "https://github.com/tree-sitter/tree-sitter/releases/download/v$TS_VERSION/tree-sitter-$plat.gz" \
        "$DEPS_DIR/bin/tree-sitter.gz" "$sha"
  run gunzip -f -- "$DEPS_DIR/bin/tree-sitter.gz"
  run chmod 755 -- "$DEPS_DIR/bin/tree-sitter"
  did "installed tree-sitter $TS_VERSION to $DEPS_DIR/bin" \
      "would install tree-sitter $TS_VERSION to $DEPS_DIR/bin"
  offer_on_path tree-sitter "$DEPS_DIR/bin/tree-sitter"
}

# 4. Rust: rustup and the three components rustim uses.
deps_rust() {
  rustup=
  if have rustup; then rustup=rustup
  elif [ -x "${CARGO_HOME:-$HOME/.cargo}/bin/rustup" ]; then rustup=${CARGO_HOME:-$HOME/.cargo}/bin/rustup
  elif have cargo; then
    warn "cargo without rustup (a distro Rust?): left alone. Make sure" \
         "rust-analyzer, rustfmt and clippy are installed."
    return 0
  else
    if [ "$DRY" = 1 ]; then tmp=rustup-init.sh
    else tmp=$(mktemp "${TMPDIR:-/tmp}/rustup-init.XXXXXX"); fi
    run curl --proto '=https' --tlsv1.2 -fsSL -o "$tmp" https://sh.rustup.rs
    run sh "$tmp" -y --profile minimal \
        --component rust-analyzer --component rustfmt --component clippy
    [ "$DRY" = 1 ] || rm -f -- "$tmp"
    did "installed rustup with rust-analyzer, rustfmt and clippy" \
        "would install rustup with rust-analyzer, rustfmt and clippy"
    return 0
  fi
  # `component add` does nothing for components you already have.
  run "$rustup" component add rust-analyzer rustfmt clippy ||
    warn "rustup could not add rust-analyzer, rustfmt, clippy; try it by hand"
  say "ok: rustup with rust-analyzer, rustfmt, clippy"
}

# Stop before installing anything if the install would fail later anyway:
# a config folder of the same name that is not ours.
if ! is_our_link "$DEST" && { [ -e "$DEST" ] || [ -L "$DEST" ]; }; then
  die "$DEST already exists and is not ours. Move it away, or uninstall the" \
      "old copy first; this installer will not overwrite it."
fi

if [ "$DEPS" = 1 ]; then
  deps_system
  deps_nvim
  deps_tree_sitter
  deps_rust
else
  # --no-deps: only report, the way older versions of this installer did.
  for c in git curl tar gunzip unzip cc make rg tree-sitter rustup; do
    have "$c" || warn "missing: $c (see the Dependencies list in $0)"
  done
  v=$(nvim_version)
  if [ -z "$v" ]; then
    warn "nvim is not on PATH; installing anyway, but you need Neovim >= $MIN_NVIM"
  elif ! version_ge "$v" "$MIN_NVIM"; then
    die "Neovim $v is too old; rustim needs $MIN_NVIM or newer"
  fi
fi

# ---------------------------------------------------------------------------
# Install one config location. $1 = where the config should appear.
# $2 = "backup" if an existing foreign config may be moved aside.
# ---------------------------------------------------------------------------

place_config() {
  dest=$1 may_backup=$2

  if is_our_link "$dest"; then
    say "ok: $dest already points at $SRC"
    return 0
  fi

  if [ -e "$dest" ] || [ -L "$dest" ]; then
    if [ "$may_backup" != backup ]; then
      die "$dest already exists and is not ours. Move it away, or uninstall the" \
          "old copy first; this installer will not overwrite it."
    fi
    # Move, never delete: the backup name has a timestamp, and we refuse to
    # reuse a name that already exists.
    bak=$dest.bak.$(date +%Y%m%d-%H%M%S)
    [ ! -e "$bak" ] && [ ! -L "$bak" ] || die "backup target $bak exists; try again in a second"
    run mv -- "$dest" "$bak"
    did "moved your old $dest to $bak" "would move your old $dest to $bak"
  fi

  run mkdir -p -- "$(dirname -- "$dest")"
  if [ "$COPY" = 1 ]; then
    # A copy does not follow later `git pull`s, but survives moving or deleting
    # the checkout. Version-control and scratch folders stay behind: they are
    # not part of the config, and .git can be large.
    run mkdir -p -- "$dest"
    for entry in "$SRC"/* "$SRC"/.[!.]* "$SRC"/..?*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue   # unmatched glob
      case ${entry##*/} in
        .git|.jj|nvim.log) continue ;;
      esac
      run cp -R -- "$entry" "$dest/"
    done
    did "copied $SRC to $dest" "would copy $SRC to $dest"
  else
    run ln -s -- "$SRC" "$dest"
    did "linked $dest -> $SRC" "would link $dest -> $SRC"
  fi
}

place_config "$DEST" no-backup
[ "$AS_DEFAULT" = 1 ] && place_config "$DEFAULT_DEST" backup

# ---------------------------------------------------------------------------
# Launcher
# ---------------------------------------------------------------------------

if [ -L "$LAUNCHER" ] && [ "$(link_target "$LAUNCHER")" = "$LAUNCHER_TARGET" ]; then
  say "ok: $LAUNCHER already installed"
elif [ -e "$LAUNCHER" ] || [ -L "$LAUNCHER" ]; then
  warn "$LAUNCHER exists and is not ours; skipped. Start rustim with" \
       "NVIM_APPNAME=$APP nvim instead."
else
  run mkdir -p -- "$BIN_DIR"
  run ln -s -- "$LAUNCHER_TARGET" "$LAUNCHER"
  did "linked $LAUNCHER" "would link $LAUNCHER -> $LAUNCHER_TARGET"
  case :$PATH: in
    *:"$BIN_DIR":*) ;;
    *) warn "$BIN_DIR is not on your PATH; add it to use the rustim command" ;;
  esac
fi

say ""
if [ "$DRY" = 1 ]; then
  say "Dry run: nothing was changed. Run it again without --dry-run to install."
  exit 0
fi
say "Done. Start it with:  rustim"
[ "$AS_DEFAULT" = 1 ] && say "       or plain:       nvim"
say "First start installs the pinned plugins; see USERGUIDE.md section 1."
