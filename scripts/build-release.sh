#!/bin/sh
# Build self-contained, per-architecture rustim release tarballs + SHA256SUMS.
#
# Each tarball contains the rustim config, installer, launcher, deps.lock, and
# a vendor/ directory holding the pinned, SHA-256-verified upstream binaries
# for one OS/arch (Neovim, tree-sitter CLI, blink.cmp fuzzy matcher).
# Running `./install.sh` inside an unpacked release tarball installs everything
# offline with zero Homebrew and zero compilers.
#
# Usage:
#   ./scripts/build-release.sh [--version VER] [--target TARGET] [--out-dir DIR]
#                              [--deps-lock FILE] [--url-base URL]
#
# Targets: macos-x86_64, macos-arm64, linux-x86_64, linux-arm64, or "all" (default).
#
# Offline testing: pass --url-base file:///path/to/fixtures (or set
# RUSTIM_FETCH_URL_BASE) to fetch artifacts from a local folder instead of GitHub.

set -eu

REPO=$(cd -P -- "$(dirname -- "$0")/.." && pwd -P)
VERSION=""
TARGET="all"
OUT_DIR="$REPO/dist"
DEPS_LOCK="${RUSTIM_DEPS_LOCK:-$REPO/deps.lock}"
URL_BASE="${RUSTIM_FETCH_URL_BASE:-}"

ALL_TARGETS="macos-x86_64 macos-arm64 linux-x86_64 linux-arm64"

say()  { printf '%s\n' "$*"; }
warn() { printf 'build-release: %s\n' "$*" >&2; }
die()  { warn "$*"; exit 1; }

usage() {
  sed -n '/^# Usage:/,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case $1 in
    --version)     [ $# -ge 2 ] || die "--version needs a value"; VERSION=$2; shift ;;
    --version=*)   VERSION=${1#--version=} ;;
    --target)      [ $# -ge 2 ] || die "--target needs a value"; TARGET=$2; shift ;;
    --target=*)    TARGET=${1#--target=} ;;
    --out-dir)     [ $# -ge 2 ] || die "--out-dir needs a directory"; OUT_DIR=$2; shift ;;
    --out-dir=*)   OUT_DIR=${1#--out-dir=} ;;
    --deps-lock)   [ $# -ge 2 ] || die "--deps-lock needs a file"; DEPS_LOCK=$2; shift ;;
    --deps-lock=*) DEPS_LOCK=${1#--deps-lock=} ;;
    --url-base)    [ $# -ge 2 ] || die "--url-base needs a URL"; URL_BASE=$2; shift ;;
    --url-base=*)  URL_BASE=${1#--url-base=} ;;
    -h|--help)     usage; exit 0 ;;
    *)             usage >&2; die "unknown option: $1" ;;
  esac
  shift
done

[ -f "$DEPS_LOCK" ] || die "deps.lock not found: $DEPS_LOCK"
[ -f "$REPO/init.lua" ] && [ -d "$REPO/lua/config" ] ||
  die "$REPO does not look like a rustim checkout"

if [ -z "$VERSION" ]; then
  # Commit-based version (v<MAJOR>.<MINOR>.<commits>), see scripts/version.sh.
  # Outside a git checkout there is nothing to count: 0.0.0-dev. Inside one, a
  # failure (shallow clone, uncommitted VERSION) stops the build.
  if command -v git >/dev/null 2>&1 && git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1; then
    VERSION=$("$REPO/scripts/version.sh") || die "cannot work out the version (see above); pass --version"
  else
    VERSION="0.0.0-dev"
  fi
fi

# Reject unsafe version strings that could escape filenames or paths.
case $VERSION in
  ""|*/*|*..*) die "invalid --version: $VERSION" ;;
  *[!A-Za-z0-9._+-]*) die "invalid --version: $VERSION" ;;
esac

# The bundle's VERSION file (written below) holds the full version and is what
# `rustim --version` shows. The tracked VERSION file holds only the series
# (MAJOR.MINOR); the patch number comes from commits (scripts/version.sh).
if [ -r "$REPO/VERSION" ]; then
  IFS= read -r tracked < "$REPO/VERSION" || :
  tracked=${tracked%"$(printf '\r')"}
  case ${VERSION#v} in
    "${tracked#v}".*) ;;
    *) printf 'build-release: warning: VERSION file says series %s, building %s\n' "$tracked" "$VERSION" >&2 ;;
  esac
fi

# Portable SHA-256 helper: prints lowercase 64-hex digest.
sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -- "$1" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 -- "$1" | awk '{print tolower($1)}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$1" | awk '{print tolower($NF)}'
  else
    die "need sha256sum, shasum, or openssl for SHA-256 verification"
  fi
}

fetch_file() {
  url=$1 dst=$2
  if [ -n "$URL_BASE" ]; then
    fname=${url##*/}
    url="${URL_BASE%/}/$fname"
  fi
  case $url in
    file://*)
      src=${url#file://}
      [ -f "$src" ] || die "local fixture not found: $src"
      cp -- "$src" "$dst"
      ;;
    https://*)
      if command -v curl >/dev/null 2>&1; then
        curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --output "$dst" -- "$url"
      elif command -v wget >/dev/null 2>&1; then
        wget -q --https-only -O "$dst" -- "$url"
      else
        die "need curl or wget to download $url"
      fi
      ;;
    *)
      die "refusing non-https URL: $url"
      ;;
  esac
}

verify_sha256() {
  file=$1 expected=$2 label=$3
  expected=$(printf '%s' "$expected" | tr 'A-F' 'a-f')
  case $expected in
    *[!0-9a-f]*) die "invalid sha256 in deps.lock for $label: $expected" ;;
  esac
  [ ${#expected} -eq 64 ] || die "invalid sha256 length in deps.lock for $label"
  actual=$(sha256_file "$file")
  if [ "$actual" != "$expected" ]; then
    die "SHA-256 mismatch for $label: expected $expected, got $actual"
  fi
}

# Reject tar archives containing absolute paths or '..' traversal segments.
check_tar_safe() {
  archive=$1
  bad=$(tar -tzf "$archive" | awk '
    /^\// || /(^|\/)\.\.(\/|$)/ { print; exit 0 }
  ')
  [ -z "$bad" ] || die "refusing unsafe tar entry in $archive: $bad"
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/rustim-release.XXXXXX")
trap 'rm -rf -- "$WORK"' EXIT INT TERM

mkdir -p -- "$OUT_DIR"
OUT_DIR=$(cd -P -- "$OUT_DIR" && pwd -P)

build_one() {
  tgt=$1
  case $tgt in
    macos-x86_64) os=macos; arch=x86_64 ;;
    macos-arm64)  os=macos; arch=arm64 ;;
    linux-x86_64) os=linux; arch=x86_64 ;;
    linux-arm64)  os=linux; arch=arm64 ;;
    *) die "unsupported target: $tgt (expected: $ALL_TARGETS, or all)" ;;
  esac

  bundle_name="rustim-${VERSION}-${tgt}"
  stage="$WORK/$bundle_name"
  mkdir -p -- "$stage/vendor"

  say "==> Building $bundle_name"

  # 1. Copy rustim runtime, config, installer, and docs (exclude VCS, tests, scratch).
  for item in init.lua lua colors bin doc docs install.sh lazy-lock.json \
              README.md USERGUIDE.md LICENSE NOTICE CONTRIBUTING.md; do
    [ -e "$REPO/$item" ] || continue
    cp -R -- "$REPO/$item" "$stage/"
  done
  cp -- "$DEPS_LOCK" "$stage/deps.lock"
  printf '%s\n' "$VERSION" > "$stage/VERSION"

  # 2. Fetch and verify every pinned dependency for this os/arch from deps.lock.
  #    Format: name version os arch kind sha256 url
  #    Assets are placed verbatim in vendor/<filename> so install.sh re-verifies
  #    their SHA-256 against deps.lock and unpacks them offline.
  count=0
  while read -r name ver los larch kind sha url rest <&3; do
    case $name in ''|'#'*) continue ;; esac
    [ "$los" = "$os" ] && [ "$larch" = "$arch" ] || continue
    [ -n "$url" ] && [ -z "$rest" ] || die "deps.lock: malformed line for $name"
    asset=${url##*/}
    case $asset in ''|*/*|*..*) die "deps.lock: unsafe filename in URL: $url" ;; esac

    dst="$stage/vendor/$asset"
    fetch_file "$url" "$dst"
    verify_sha256 "$dst" "$sha" "$name-$ver ($tgt)"
    if [ "$kind" = "tar.gz" ]; then
      check_tar_safe "$dst"
    fi
    count=$((count + 1))
  done 3< "$DEPS_LOCK"

  [ "$count" -gt 0 ] || die "deps.lock has no entries for $os/$arch"

  # 3. Pack the release tarball and record its SHA-256.
  tarball="$OUT_DIR/$bundle_name.tar.gz"
  tar -czf "$tarball" -C "$WORK" "$bundle_name"
  sum=$(sha256_file "$tarball")
  printf '%s  %s.tar.gz\n' "$sum" "$bundle_name" >> "$WORK/SHA256SUMS.new"
  say "    wrote $tarball ($count assets, sha256 $sum)"
}

if [ "$TARGET" = "all" ]; then
  for t in $ALL_TARGETS; do
    build_one "$t"
  done
else
  build_one "$TARGET"
fi

# Merge/replace entries in OUT_DIR/SHA256SUMS so single-target rebuilds stay clean.
if [ -f "$OUT_DIR/SHA256SUMS" ]; then
  awk '
    NR == FNR { seen[$2] = 1; next }
    !($2 in seen) { print }
  ' "$WORK/SHA256SUMS.new" "$OUT_DIR/SHA256SUMS" > "$WORK/SHA256SUMS.merged"
  cat "$WORK/SHA256SUMS.new" >> "$WORK/SHA256SUMS.merged"
  LC_ALL=C sort -k2,2 "$WORK/SHA256SUMS.merged" > "$OUT_DIR/SHA256SUMS"
else
  LC_ALL=C sort -k2,2 "$WORK/SHA256SUMS.new" > "$OUT_DIR/SHA256SUMS"
fi

say "==> SHA256SUMS updated: $OUT_DIR/SHA256SUMS"
