#!/bin/sh
# Prepares a release: writes the version into build.zig.zon and commits it on release/v<version>.
# The push, the pull request, the merge and the tag stay manual (docs/release.md).
#   release.sh <MAJOR.MINOR.PATCH[-prerelease]>
set -eu

die() {
  echo "release: $*" >&2
  exit 1
}

[ $# -eq 1 ] || die "usage: scripts/release.sh <version>, for example 0.1.0"
version=$1
checks="$(cd "$(dirname "$0")" && pwd)/release-check.sh"
# With no existing tags, this only checks the form of the version.
"$checks" tags "$version" >/dev/null 2>&1 || die "\"$version\" is not a version (MAJOR.MINOR.PATCH or MAJOR.MINOR.PATCH-prerelease, without v)"

cd "$(git rev-parse --show-toplevel)"
[ -z "$(git status --porcelain)" ] || die "the working tree is not clean"
[ "$(git branch --show-current)" = main ] || die "run it on main"
git fetch -q origin main || die "cannot fetch origin/main"
[ "$(git rev-parse HEAD)" = "$(git rev-parse FETCH_HEAD)" ] || die "main differs from origin/main: update it first"

current=$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' build.zig.zon | head -n 1)
[ -n "$current" ] || die "no .version in build.zig.zon"
[ "$current" != "$version" ] || die "build.zig.zon is already at $version: merge is done, only the tag is left (docs/release.md)"

branch="release/v$version"
git checkout -q -b "$branch" || die "cannot create $branch"
sed -i "s/^\( *\.version = \"\).*\(\",\)\$/\1$version\2/" build.zig.zon
"$checks" validate "v$version" build.zig.zon >/dev/null
git commit -qm "chore(release): v$version" build.zig.zon

cat <<EOF
Committed v$version on $branch (it was $current). Next:

    git push -u origin $branch
    gh pr create
    (merge it)
    git checkout main && git pull
    git tag -a v$version -m v$version
    git push origin v$version      # this publishes the release
EOF
