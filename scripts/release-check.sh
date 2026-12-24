#!/bin/sh
# The tag rules of the image release (docs/superpowers/specs/2026-12-24-zup-release-image-design.md, sections 5 and 7).
#   release-check.sh validate <tag> <build.zig.zon>      checks the tag and prints version= and prerelease= lines
#   release-check.sh on-main <commit> <main-ref>         the commit is in the history of main
#   release-check.sh tags <version> [existing tag ...]   prints the tags to publish, one per line
#   release-check.sh list-tags <repository>              every tag in ghcr.io (needs GH_TOKEN)
#   release-check.sh unpublished <version> <repository>  early check: fails when the version is already there
#   release-check.sh notes <image> <version> <digest> <repository>   the image section of a GitHub Release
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

# Every page of the registry's tag list. Anything unexpected is an error: an empty or short list would let a
# published version be overwritten.
cmd_list_tags() {
  [ $# -eq 1 ] || die "usage: list-tags <repository>"
  [ -n "${GH_TOKEN:-}" ] || die "GH_TOKEN is not set"
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  token=$(printf '%s' "$GH_TOKEN" | base64 -w0)
  url="https://ghcr.io/v2/$1/tags/list?n=1000"
  : > "$work/all"
  while [ -n "$url" ]; do
    curl -fsS --retry 3 -H "Authorization: Bearer $token" -D "$work/headers" -o "$work/body" "$url" || die "cannot list the tags of $1"
    jq -e 'has("tags") and (.tags == null or (.tags | type) == "array")' "$work/body" >/dev/null 2>&1 || die "unexpected tag list for $1"
    jq -r '.tags[]?' "$work/body" >> "$work/all"
    next=$(tr -d '\r' < "$work/headers" | sed -n 's/^[Ll]ink: *<\([^>]*\)>.*rel="next".*/\1/p' | head -n 1)
    case $next in
      "") url="" ;;
      /v2/*) url="https://ghcr.io$next" ;;
      *) die "unexpected next page link: $next" ;;
    esac
  done
  cat "$work/all"
}

# Saves a full build for a version that is already published. The registry may not know the package yet, so a
# list that cannot be read only warns here; the publish job reads it again and does fail.
cmd_unpublished() {
  [ $# -eq 2 ] || die "usage: unpublished <version> <repository>"
  if ! existing=$("$0" list-tags "$2"); then
    echo "release-check: the tag list of $2 could not be read; the publish job checks it again" >&2
    return 0
  fi
  # shellcheck disable=SC2086 # tag names have no spaces
  cmd_tags "$1" $existing >/dev/null
}

cmd_notes() {
  [ $# -eq 4 ] || die "usage: notes <image> <version> <digest> <repository>"
  cat <<EOF
## Container image

    docker pull $1:$2

Verify the build (GitHub attestation):

    gh attestation verify oci://$1@$3 --repo $4

Digest: \`$3\`. Pin the full version or the digest, not 0.x or latest.
EOF
}

cmd=${1:-}
if [ $# -gt 0 ]; then shift; fi
case $cmd in
  validate) cmd_validate "$@" ;;
  on-main) cmd_on_main "$@" ;;
  tags) cmd_tags "$@" ;;
  list-tags) cmd_list_tags "$@" ;;
  unpublished) cmd_unpublished "$@" ;;
  notes) cmd_notes "$@" ;;
  *) die "usage: release-check.sh validate|on-main|tags|list-tags|unpublished|notes ..." ;;
esac
