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
#   * It downloads nothing unless you ask for --prebuilt. Plugins are fetched
#     by Neovim itself on the first start, pinned by lazy-lock.json.
#
# --prebuilt: instead of asking you to install Neovim and the tree-sitter CLI
# yourself (Homebrew builds them from source on older Macs), fetch the
# official upstream release binaries for your OS and CPU. Every file is
# pinned by version and SHA-256 in deps.lock and is refused unless its hash
# matches. They go to ~/.local/share/rustim/vendor and are used only by the
# rustim command; your own `nvim` is not touched. Files already next to this
# script in vendor/ (a release bundle, or downloaded by hand) are used
# instead of the network, and checked the same way.
#
# Usage: ./install.sh [--as-default] [--copy] [--prebuilt] [--bin-dir DIR] [--dry-run]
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
PREBUILT=0            # 1: fetch pinned upstream binaries (see deps.lock)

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

# Resolve a symlink's immediate target to a path (relative targets are resolved
# against the symlink's directory). Fails if $1 is not a symlink.
resolve_link_path() {
  [ -L "$1" ] || return 1
  rl_t=$(link_target "$1")
  case $rl_t in
    '') return 1 ;;
    /*) printf '%s\n' "$rl_t" ;;
    *)  printf '%s\n' "$(dirname -- "$1")/$rl_t" ;;
  esac
}

# True if $1 is a rustim checkout or unpacked release directory.
is_rustim_tree() {
  [ -d "$1" ] && [ -f "$1/init.lua" ] && [ -f "$1/bin/rustim" ] && [ -f "$1/deps.lock" ]
}

# True if $1 is an unpacked rustim release tree (not a git/jj checkout).
is_rustim_release_tree() {
  is_rustim_tree "$1" && [ ! -e "$1/.git" ] && [ ! -e "$1/.jj" ]
}

# True if dotted version $2 (new) is >= $1 (old), refusing downgrades or unknown versions.
can_upgrade_versions() {
  cu_old=${1#v} cu_new=${2#v}
  case $cu_old in ''|*[!0-9.]*) return 1 ;; esac
  case $cu_new in ''|*[!0-9.]*) return 1 ;; esac
  version_ge "$cu_new" "$cu_old"
}

# True if $1 is a symlink pointing to another rustim release or checkout tree.
is_rustim_config_link() {
  [ -L "$1" ] || return 1
  rl_dir=$(resolve_link_path "$1") || return 1
  is_rustim_tree "$rl_dir"
}

# True if $1 is a symlink pointing to bin/rustim inside an upgradeable rustim release tree.
is_rustim_launcher_link() {
  [ -L "$1" ] || return 1
  rl_bin=$(resolve_link_path "$1") || return 1
  case $rl_bin in
    */bin/rustim)
      rl_tree=$(dirname -- "$(dirname -- "$rl_bin")")
      is_rustim_release_tree "$rl_tree" &&
        can_upgrade_versions "$(tree_version "$rl_tree")" "$(tree_version "$SRC")"
      ;;
    *) return 1 ;;
  esac
}

# Short version label for a rustim tree (from VERSION, else release dir name).
tree_version() {
  tv_ver= tv_cr=$(printf '\r')
  if [ -r "$1/VERSION" ]; then
    IFS= read -r tv_ver < "$1/VERSION" || :
    tv_ver=${tv_ver%"$tv_cr"}
  fi
  if [ -z "$tv_ver" ]; then
    tv_base=$(basename -- "$1")
    tv_ver=$(printf '%s\n' "$tv_base" | sed -n 's/^rustim-\(v[0-9][0-9.]*\).*/\1/p')
  fi
  case $tv_ver in
    ''|*[!A-Za-z0-9._+-]*) printf '%s\n' "$1" ;;
    v*) printf '%s\n' "$tv_ver" ;;
    *)  printf 'v%s\n' "$tv_ver" ;;
  esac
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
    --prebuilt)   PREBUILT=1 ;;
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

# Prebuilt binaries live apart from the config, so the config can stay a
# plain link to the checkout. bin/rustim looks in the same place.
VENDOR=${XDG_DATA_HOME:-$HOME/.local/share}/$APP/vendor
VENDOR_MARK=$VENDOR/.rustim-vendor   # proves the folder is ours to replace
LOCK=$SRC/deps.lock

# ---------------------------------------------------------------------------
# Prebuilt dependencies (--prebuilt)
# ---------------------------------------------------------------------------

# OS and CPU in the names deps.lock uses. A shell under Rosetta reports
# x86_64 on an Apple Silicon Mac; the native arm64 build is the right one.
detect_platform() {
  case $(uname -s) in
    Linux)  OS=linux ;;
    Darwin) OS=macos ;;
    *) die "--prebuilt: no prebuilt binaries for $(uname -s); install Neovim >= $MIN_NVIM yourself" ;;
  esac
  case $(uname -m) in
    x86_64|amd64)  ARCH=x86_64 ;;
    arm64|aarch64) ARCH=arm64 ;;
    *) die "--prebuilt: no prebuilt binaries for CPU $(uname -m); install Neovim >= $MIN_NVIM yourself" ;;
  esac
  if [ "$OS" = macos ] && [ "$ARCH" = x86_64 ] &&
     [ "$(sysctl -n sysctl.proc_translated 2>/dev/null)" = 1 ]; then
    ARCH=arm64
  fi
  # The Linux builds are linked against glibc; they do not start on musl
  # (Alpine). Say so now instead of leaving a binary that cannot run.
  # (A glibc system answers getconf GNU_LIBC_VERSION, even with musl-dev.)
  if [ "$OS" = linux ] && ! getconf GNU_LIBC_VERSION >/dev/null 2>&1 &&
     ldd --version 2>&1 | grep -qi musl; then
    die "--prebuilt: the upstream Linux builds need glibc; on musl use your package manager's neovim"
  fi
}

# Print the SHA-256 of file $1, with whatever tool this system has.
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum -- "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 -- "$1" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then openssl dgst -sha256 -r -- "$1" | awk '{print $1}'
  else die "--prebuilt: need sha256sum, shasum or openssl to check downloads"
  fi
}

# Download $1 to $2 over HTTPS only. No shell, no `| sh`: the file is
# only written, and checked by the caller before anything uses it.
fetch() {
  case $1 in https://*) ;; *) die "refusing non-https URL in deps.lock: $1" ;; esac
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --proto '=https' --tlsv1.2 --retry 2 -o "$2" -- "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -q --https-only -O "$2" -- "$1"
  else
    die "--prebuilt: need curl or wget to download $1"
  fi
}

# Get asset $url into $2 and check it against $sha. A copy in $SRC/vendor/
# (release bundle or manual download) is used instead of the network.
get_asset() {
  # (POSIX sh has no `local`: these names must not clash with the caller's.)
  asset=${1##*/} out=$2
  if [ -f "$SRC/vendor/$asset" ]; then
    cp -- "$SRC/vendor/$asset" "$out"
  else
    fetch "$1" "$out" || die "download failed: $1"
  fi
  got=$(sha256_of "$out")
  if [ "$got" != "$sha" ]; then
    rm -f -- "$out"
    die "checksum mismatch for $asset: expected $sha, got $got. Nothing was installed from it."
  fi
}

# Unpack one checked asset into $VENDOR/<name>-<version>.
# Each version folder is built in a temporary folder and moved in whole, so
# an interrupted install never leaves a half-unpacked tool behind.
install_asset() {
  dir=$VENDOR/$name-$ver
  if [ -e "$dir" ]; then
    say "ok: $name $ver already in $dir"
    return 0
  fi
  if [ "$DRY" = 1 ]; then
    if [ -f "$SRC/vendor/${url##*/}" ]; then from="$SRC/vendor/${url##*/}"; else from=$url; fi
    say "would fetch $from, check sha256 $sha, unpack to $dir"
    return 0
  fi
  tmp=$(mktemp -d "$VENDOR/.tmp.XXXXXX")
  CLEANUP=$tmp
  file=$tmp/${url##*/}
  get_asset "$url" "$file"
  mkdir -- "$tmp/out"
  case $kind in
    tar.gz)
      tar -xzf "$file" -C "$tmp/out"
      # Upstream tarballs hold one top folder (nvim-macos-x86_64/...).
      set -- "$tmp/out"/*
      [ $# -eq 1 ] && [ -x "$1/bin/nvim" ] || die "$name: unexpected archive layout in ${url##*/}"
      mv -- "$1" "$tmp/pkg" ;;
    gz)
      mkdir -- "$tmp/pkg"
      gzip -dc -- "$file" > "$tmp/pkg/$name"
      chmod 755 "$tmp/pkg/$name" ;;
    lib)
      mkdir -- "$tmp/pkg"
      case $OS in macos) ext=dylib ;; *) ext=so ;; esac
      cp -- "$file" "$tmp/pkg/libblink_cmp_fuzzy.$ext" ;;
    *) die "deps.lock: unknown kind '$kind' for $name" ;;
  esac
  # Files we downloaded ourselves carry no quarantine flag, but a bundle
  # fetched with a browser does. The hash was checked above, so clear it.
  if [ "$OS" = macos ] && command -v xattr >/dev/null 2>&1; then
    xattr -dr com.apple.quarantine "$tmp/pkg" 2>/dev/null || :
  fi
  mv -- "$tmp/pkg" "$dir"
  rm -rf -- "$tmp"
  CLEANUP=
  say "installed $name $ver to $dir (sha256 ok)"
}

# Point $VENDOR/bin/$1 at $2 (relative to $VENDOR), replacing only our links.
vendor_link() {
  if [ "$DRY" = 1 ]; then say "would link $VENDOR/bin/$1 -> $2"; return 0; fi
  ln -sf -- "../$2" "$VENDOR/bin/$1"
}

install_prebuilt() {
  detect_platform
  [ -f "$LOCK" ] || die "--prebuilt: $LOCK is missing"
  # A symlink is never ours, even one to a folder with our marker in it.
  if [ -L "$VENDOR" ] || { [ -e "$VENDOR" ] && [ ! -f "$VENDOR_MARK" ]; }; then
    die "$VENDOR exists and was not made by this installer; move it away first"
  fi
  # On a first install, a failure part-way removes the whole folder again
  # (see the EXIT trap), so a failed --prebuilt leaves nothing behind.
  [ -e "$VENDOR" ] || VENDOR_NEW=1
  run mkdir -p -- "$VENDOR/bin"
  [ "$DRY" = 1 ] || : > "$VENDOR_MARK"
  found=0 keep=' '
  # deps.lock: name version os arch kind sha256 url
  while read -r name ver los larch kind sha url rest <&3; do
    case $name in ''|'#'*) continue ;; esac
    [ "$los" = "$OS" ] && [ "$larch" = "$ARCH" ] || continue
    [ -n "$url" ] && [ -z "$rest" ] || die "deps.lock: malformed line for $name"
    case $sha in
      *[!0-9a-f]*) die "deps.lock: bad sha256 for $name" ;;
    esac
    [ ${#sha} -eq 64 ] || die "deps.lock: bad sha256 for $name"
    case $name$ver in */*|*..*) die "deps.lock: bad name or version: $name $ver" ;; esac
    found=$((found + 1))
    keep="$keep$name-$ver "
    install_asset
    case $name in
      nvim)        vendor_link nvim "$name-$ver/bin/nvim" ;;
      tree-sitter) vendor_link tree-sitter "$name-$ver/tree-sitter" ;;
      blink.cmp)   case $OS in macos) ext=dylib ;; *) ext=so ;; esac
                   run mkdir -p -- "$VENDOR/lib"
                   if [ "$DRY" = 1 ]; then say "would link $VENDOR/lib/libblink_cmp_fuzzy.$ext"
                   else ln -sf -- "../$name-$ver/libblink_cmp_fuzzy.$ext" "$VENDOR/lib/libblink_cmp_fuzzy.$ext"; fi ;;
    esac
  done 3< "$LOCK"
  [ "$found" -gt 0 ] || die "--prebuilt: deps.lock has nothing for $OS/$ARCH"
  # After a deps.lock bump, drop the versions it no longer names, so only the
  # pinned version of each tool is left to find. Only <tool>-<version>
  # folders inside our own (marked) vendor folder are considered.
  for old in "$VENDOR"/nvim-* "$VENDOR"/tree-sitter-* "$VENDOR"/blink.cmp-*; do
    [ -d "$old" ] || continue
    case $keep in *" ${old##*/} "*) continue ;; esac
    run rm -rf -- "$old"
    did "removed old $old" "would remove old $old"
  done
  VENDOR_NEW=0
}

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
  if [ ! -L "$VENDOR" ] && [ -f "$VENDOR_MARK" ]; then
    run rm -rf -- "$VENDOR"
    did "removed $VENDOR" "would remove $VENDOR"
  elif [ -e "$VENDOR" ] || [ -L "$VENDOR" ]; then
    warn "left $VENDOR alone: it was not created by this installer"
  fi
  say "Your plugin data stays in ${XDG_DATA_HOME:-$HOME/.local/share}/$APP and" \
      "${XDG_STATE_HOME:-$HOME/.local/state}/$APP; delete those by hand if you want."
  [ "$DRY" = 1 ] && say "Dry run: nothing was changed."
  exit 0
fi

# An unpacked release bundle carries the upstream files in vendor/: use them
# without being asked, so `./install.sh` there needs no network at all.
if [ "$PREBUILT" = 0 ] && [ -d "$SRC/vendor" ]; then
  say "found bundled binaries in $SRC/vendor; installing them (as --prebuilt)"
  PREBUILT=1
fi

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------

if [ "$PREBUILT" = 1 ]; then
  : # rustim brings its own Neovim; the one on PATH does not matter.
elif command -v nvim >/dev/null 2>&1; then
  # First line looks like "NVIM v0.13.0" (maybe with a "-dev" suffix).
  have=$(nvim --version 2>/dev/null | sed -n '1s/^NVIM v\([0-9.]*\).*/\1/p')
  if [ -n "$have" ] && ! version_ge "$have" "$MIN_NVIM"; then
    die "Neovim $have is too old; rustim needs $MIN_NVIM or newer (or use --prebuilt)"
  fi
else
  warn "nvim is not on PATH; installing anyway, but you need Neovim >= $MIN_NVIM (or use --prebuilt)"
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

  if is_rustim_config_link "$dest"; then
    old_dir=$(resolve_link_path "$dest")
    if [ -e "$old_dir/.git" ] || [ -e "$old_dir/.jj" ]; then
      die "$dest points at a checkout ($old_dir). Run 'git pull' in $old_dir, or move the link away first."
    fi
    old_ver=$(tree_version "$old_dir")
    new_ver=$(tree_version "$SRC")
    if ! can_upgrade_versions "$old_ver" "$new_ver"; then
      die "$dest points at $old_ver (this is $new_ver). Uninstall the newer copy or move the link away first; this installer will not downgrade it."
    fi
    run rm -- "$dest"
    did "upgrading $dest ($old_ver -> $new_ver)" "would upgrade $dest ($old_ver -> $new_ver)"
  elif [ -e "$dest" ] || [ -L "$dest" ]; then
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
        .git|.jj|.xc|vendor|nvim.log) continue ;;
      esac
      run cp -R -- "$entry" "$dest/"
    done
    did "copied $SRC to $dest" "would copy $SRC to $dest"
  else
    run ln -s -- "$SRC" "$dest"
    did "linked $dest -> $SRC" "would link $dest -> $SRC"
  fi
}

# A failed download or checksum must not leave a temporary folder behind.
CLEANUP= VENDOR_NEW=0
cleanup() {
  [ -z "$CLEANUP" ] || rm -rf -- "$CLEANUP"
  if [ "$VENDOR_NEW" = 1 ] && [ "$DRY" = 0 ] && [ ! -L "$VENDOR" ]; then
    rm -rf -- "$VENDOR"
  fi
}
trap cleanup EXIT
# Binaries first: if a download or checksum fails, nothing else has changed.
[ "$PREBUILT" = 1 ] && install_prebuilt

place_config "$DEST" no-backup
[ "$AS_DEFAULT" = 1 ] && place_config "$DEFAULT_DEST" backup

# ---------------------------------------------------------------------------
# Launcher
# ---------------------------------------------------------------------------

if [ -L "$LAUNCHER" ] && [ "$(link_target "$LAUNCHER")" = "$LAUNCHER_TARGET" ]; then
  say "ok: $LAUNCHER already installed"
elif is_rustim_launcher_link "$LAUNCHER"; then
  run rm -- "$LAUNCHER"
  run ln -s -- "$LAUNCHER_TARGET" "$LAUNCHER"
  did "upgraded $LAUNCHER -> $LAUNCHER_TARGET" "would upgrade $LAUNCHER -> $LAUNCHER_TARGET"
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
if [ "$AS_DEFAULT" = 1 ]; then
  if [ "$PREBUILT" = 1 ]; then
    say "       Plain \`nvim\` also reads this config, but it is your own nvim"
    say "       (if any), not the prebuilt one; use \`rustim\` for that."
  else
    say "       or plain:       nvim"
  fi
fi
say "First start installs the pinned plugins; see USERGUIDE.md section 1."
