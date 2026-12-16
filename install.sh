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
#
# What it never does:
#   * It never deletes or overwrites a file or folder it did not create.
#     Anything in the way is either left alone (and the install stops) or,
#     with --as-default, moved aside to a timestamped backup.
#   * It never downloads anything. Plugins are fetched by Neovim itself on the
#     first start, pinned by lazy-lock.json.
#
# Usage: ./install.sh [--as-default] [--copy] [--bin-dir DIR] [--dry-run]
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

# Oldest Neovim we accept: 0.12.3 has the fix for CVE-2026-11487.
MIN_NVIM=0.12.3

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
    --bin-dir)
      [ $# -ge 2 ] || die "--bin-dir needs a folder"
      BIN_DIR=$2; shift ;;
    --bin-dir=*)  BIN_DIR=${1#--bin-dir=} ;;
    -h|--help)    usage; exit 0 ;;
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
  [ "$DRY" = 1 ] && say "Dry run: nothing was changed."
  exit 0
fi

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------

if command -v nvim >/dev/null 2>&1; then
  # First line looks like "NVIM v0.13.0" (maybe with a "-dev" suffix).
  have=$(nvim --version 2>/dev/null | sed -n '1s/^NVIM v\([0-9.]*\).*/\1/p')
  if [ -n "$have" ] && ! version_ge "$have" "$MIN_NVIM"; then
    die "Neovim $have is too old; rustim needs $MIN_NVIM or newer"
  fi
else
  warn "nvim is not on PATH; installing anyway, but you need Neovim >= $MIN_NVIM"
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
        .git|.jj|.xc|nvim.log) continue ;;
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
