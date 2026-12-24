#!/bin/sh
# The tag rules of the image release (docs/superpowers/specs/2026-12-24-zup-release-image-design.md, sections 5 and 7).
#   release-check.sh validate <tag> <build.zig.zon>      checks the tag and prints version= and prerelease= lines
#   release-check.sh on-main <commit> <main-ref>         the commit is in the history of main
#   release-check.sh tags <version> [existing tag ...]   prints the tags to publish, one per line
set -eu

TAG_RE='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'
STABLE_RE='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

die() {
  echo "release-check: $*" >&2
  exit 1
}

# newer A B: success when A is a greater stable version than B (numbers, not text).
newer() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$1" ]
}

cmd_validate() {
  [ $# -eq 2 ] || die "usage: validate <tag> <build.zig.zon>"
  tag=$1
  printf '%s' "$tag" | grep -Eq "$TAG_RE" || die "the tag \"$tag\" is not vMAJOR.MINOR.PATCH or vMAJOR.MINOR.PATCH-prerelease"
  version=${tag#v}
  [ -r "$2" ] || die "cannot read $2"
  zon=$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' "$2" | head -n 1)
  [ -n "$zon" ] || die "no .version in $2"
  [ "$zon" = "$version" ] || die "the tag says $version but $2 says $zon: raise .version first"
  pre=false
  case $version in *-*) pre=true ;; esac
  echo "version=$version"
  echo "prerelease=$pre"
}

cmd_on_main() {
  [ $# -eq 2 ] || die "usage: on-main <commit> <main-ref>"
  git merge-base --is-ancestor "$1" "$2" || die "commit $1 is not in the history of $2: tag a commit that is merged into main"
}

cmd_tags() {
  [ $# -ge 1 ] || die "usage: tags <version> [existing tag ...]"
  version=$1
  shift
  printf 'v%s' "$version" | grep -Eq "$TAG_RE" || die "\"$version\" is not a version (MAJOR.MINOR.PATCH or MAJOR.MINOR.PATCH-prerelease)"
  for t in "$@"; do
    if [ "$t" = "$version" ]; then
      die "the tag $version is already in the registry: a published version is never overwritten"
    fi
  done
  echo "$version"
  case $version in *-*) return 0 ;; esac
  minor=${version%.*}
  move_minor=true
  move_latest=true
  for t in "$@"; do
    printf '%s' "$t" | grep -Eq "$STABLE_RE" || continue
    if newer "$t" "$version"; then
      move_latest=false
      if [ "${t%.*}" = "$minor" ]; then move_minor=false; fi
    fi
  done
  if $move_minor; then echo "$minor"; fi
  if $move_latest; then echo latest; fi
  return 0
}

cmd=${1:-}
if [ $# -gt 0 ]; then shift; fi
case $cmd in
  validate) cmd_validate "$@" ;;
  on-main) cmd_on_main "$@" ;;
  tags) cmd_tags "$@" ;;
  *) die "usage: release-check.sh validate|on-main|tags ..." ;;
esac
