#!/bin/sh
# Print rustim's release version, derived from git history.
#
#   ./scripts/version.sh            v0.3.12
#   ./scripts/version.sh --series   0.3
#
# Versions are v<MAJOR>.<MINOR>.<N>. The tracked VERSION file holds only the
# series (MAJOR.MINOR, e.g. "0.3"); N is the number of commits since the start
# of that series:
#
#   * the tag v<MAJOR>.<MINOR>.0, if it exists, or else
#   * the last commit that changed the VERSION file.
#
# So bumping VERSION to 0.4 makes that commit v0.4.0, and every commit after it
# adds one. Merge commits count like any other commit.
#
# This runs git, so it is for building and releasing only (scripts/build-release.sh,
# .github/workflows/release.yml). rustim itself never runs git to learn its
# version: it reads the VERSION file, which a release bundle carries stamped
# with the full version.

set -eu

die() { printf 'version.sh: %s\n' "$*" >&2; exit 1; }

REPO=$(cd -P -- "$(dirname -- "$0")/.." && pwd -P)

mode=full
case ${1:-} in
  '') ;;
  --series) mode=series ;;
  -h|--help) sed -n '2,20s/^# \{0,1\}//p' "$0"; exit 0 ;;
  *) die "unknown option: $1" ;;
esac

[ -r "$REPO/VERSION" ] || die "no VERSION file in $REPO"
cr=$(printf '\r')
IFS= read -r series < "$REPO/VERSION" || :
series=${series%"$cr"}
series=${series#v}
case $series in
  *[!0-9.]*|.*|*.|*..*|'') die "VERSION must hold MAJOR.MINOR (e.g. 0.3), not '$series'" ;;
esac
case $series in
  *.*.*) die "VERSION must hold MAJOR.MINOR only (e.g. 0.3), not '$series'; the patch number comes from commits" ;;
  *.*) ;;
  *) die "VERSION must hold MAJOR.MINOR (e.g. 0.3), not '$series'" ;;
esac

if [ "$mode" = series ]; then
  printf '%s\n' "$series"
  exit 0
fi

command -v git >/dev/null 2>&1 || die "git not found"
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || die "$REPO is not a git checkout"
[ "$(git -C "$REPO" rev-parse --is-shallow-repository)" = false ] ||
  die "shallow clone: commit count would be wrong (use 'git fetch --unshallow' or fetch-depth: 0)"

# The count is about committed history, so the series must be committed too:
# an uncommitted bump (0.3 -> 0.4) would count from the old series' commits.
committed=$(git -C "$REPO" show HEAD:VERSION 2>/dev/null | head -n 1) || committed=
committed=${committed%"$cr"}
[ "${committed#v}" = "$series" ] ||
  die "VERSION says $series but HEAD has '${committed}': commit VERSION first"

if base=$(git -C "$REPO" rev-parse -q --verify "refs/tags/v$series.0^{commit}" 2>/dev/null); then
  :
else
  base=$(git -C "$REPO" log -1 --format=%H -- VERSION)
  [ -n "$base" ] || die "VERSION is not committed yet"
fi

git -C "$REPO" merge-base --is-ancestor "$base" HEAD ||
  die "series base $base is not an ancestor of HEAD"

n=$(git -C "$REPO" rev-list --count "$base..HEAD")
printf 'v%s.%s\n' "$series" "$n"
