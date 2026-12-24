#!/bin/sh
# Shell tests of scripts/release-check.sh (the tag rules of docs/superpowers/specs/2026-12-24-zup-release-image-design.md,
# sections 5 and 7). No network, no Docker.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/lib.sh"
RC="$HERE/release-check.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

zon() { # version -> $WORK/build.zig.zon, written the way Zig writes it
  printf '.{\n    .name = .zup,\n    .version = "%s",\n    .minimum_zig_version = "0.17.1",\n}\n' "$1" > "$WORK/build.zig.zon"
}

# run <args...> -> "<exit status>|<standard output with the newlines as commas>"
run() {
  out=$("$RC" "$@" 2>/dev/null)
  st=$?
  printf '%s|%s' "$st" "$(printf '%s' "$out" | tr '\n' ',')"
}

# validate: the format of the tag and the match with build.zig.zon
zon 0.1.0
check "validate: a stable tag that matches" "0|version=0.1.0,prerelease=false" "$(run validate v0.1.0 "$WORK/build.zig.zon")"
zon 0.1.0-rc.1
check "validate: a pre-release tag that matches" "0|version=0.1.0-rc.1,prerelease=true" "$(run validate v0.1.0-rc.1 "$WORK/build.zig.zon")"
zon 0.1.0
check "validate: the tag differs from build.zig.zon" "1|" "$(run validate v0.1.1 "$WORK/build.zig.zon")"
check "validate: a pre-release tag against a stable version" "1|" "$(run validate v0.1.0-rc.1 "$WORK/build.zig.zon")"
for bad in v1.2 1.2.3 v1.2.3+build v01.2.3 v1.2.3- v1.2.3-rc..1 v1.2.3-rc. vx.y.z v v1.2.3.4 "v1.2.3 " ""; do
  check "validate: refuses the tag \"$bad\"" "1|" "$(run validate "$bad" "$WORK/build.zig.zon")"
done
printf '.{\n    .name = .zup,\n}\n' > "$WORK/nover.zon"
check "validate: no .version in the file" "1|" "$(run validate v0.1.0 "$WORK/nover.zon")"
check "validate: no file" "1|" "$(run validate v0.1.0 "$WORK/missing.zon")"

# on-main: a throwaway repository with main and a side branch
G="$WORK/repo"
git init -q -b main "$G"
git -C "$G" config user.name tester
git -C "$G" config user.email tester@example.com
git -C "$G" config commit.gpgsign false
git -C "$G" commit -q --allow-empty -m a
A=$(git -C "$G" rev-parse HEAD)
git -C "$G" checkout -q -b side
git -C "$G" commit -q --allow-empty -m b
B=$(git -C "$G" rev-parse HEAD)
cd "$G" || exit 1
check "on-main: a commit in the history of main" "0|" "$(run on-main "$A" main)"
check "on-main: a commit that is only on a side branch" "1|" "$(run on-main "$B" main)"
check "on-main: a commit that does not exist" "1|" "$(run on-main 0000000000000000000000000000000000000000 main)"
cd "$HERE" || exit 1

# tags: the tags to publish, from the version and the tags already in the registry
check "tags: a first stable version" "0|0.1.0,0.1,latest" "$(run tags 0.1.0)"
check "tags: a pre-release only gets its full version" "0|0.1.0-rc.1" "$(run tags 0.1.0-rc.1)"
check "tags: a pre-release does not move latest even with nothing newer" "0|1.0.0-rc.1" "$(run tags 1.0.0-rc.1 0.9.0 0.9 latest)"
check "tags: the next patch moves 0.1 and latest" "0|0.1.1,0.1,latest" "$(run tags 0.1.1 0.1.0 0.1 latest sha-abc 0.1.0-rc.1)"
check "tags: a version that is already there is refused" "1|" "$(run tags 0.1.0 0.1.0 0.1 latest)"
check "tags: a pre-release that is already there is refused" "1|" "$(run tags 0.1.0-rc.1 0.1.0-rc.1)"
check "tags: an older minor line does not move latest" "0|1.3.9,1.3" "$(run tags 1.3.9 1.4.2 1.4 1.3.8 1.3 latest)"
check "tags: 1.3.10 is newer than 1.3.9 (numbers, not text)" "0|1.3.10,1.3,latest" "$(run tags 1.3.10 1.3.9 1.3 latest)"
check "tags: an older patch moves neither latest nor its minor tag" "0|1.3.8" "$(run tags 1.3.8 1.3.9 1.3 latest)"
check "tags: pre-releases in the registry are not compared" "0|0.2.0,0.2,latest" "$(run tags 0.2.0 0.2.0-rc.1 0.1.0 latest)"
check "tags: a version with a leading v is refused" "1|" "$(run tags v0.1.0)"
check "tags: no version is refused" "1|" "$(run tags)"
check "no sub-command is refused" "1|" "$(run)"
check "an unknown sub-command is refused" "1|" "$(run frobnicate)"

# list-tags and unpublished: a fake curl stands in for the registry
mkdir "$WORK/bin"
cat > "$WORK/bin/curl" <<'FAKE'
#!/bin/sh
# Serves $FAKE/page<N>.json and .hdr for the N-th call; a missing page is an HTTP error (exit 22, as curl -f does).
hdr=""; out=""; url=""
while [ $# -gt 0 ]; do
  case $1 in
    -D) hdr=$2; shift ;;
    -o) out=$2; shift ;;
    -H | --retry) shift ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
n=$(($(cat "$FAKE/calls" 2>/dev/null || echo 0) + 1))
echo "$n" > "$FAKE/calls"
echo "$url" >> "$FAKE/urls"
[ -r "$FAKE/page$n.json" ] || exit 22
cp "$FAKE/page$n.json" "$out"
if [ -r "$FAKE/page$n.hdr" ]; then cp "$FAKE/page$n.hdr" "$hdr"; else : > "$hdr"; fi
FAKE
chmod +x "$WORK/bin/curl"
FAKE="$WORK/registry"
export FAKE
PATH="$WORK/bin:$PATH"
GH_TOKEN=test-token
export GH_TOKEN
registry() { rm -rf "$FAKE"; mkdir "$FAKE"; }
page() { printf '%s' "$2" > "$FAKE/page$1.json"; }
next() { printf 'HTTP/2 200\r\nlink: </v2/o/r/tags/list?last=%s&n=1000>; rel="next"\r\n\r\n' "$2" > "$FAKE/page$1.hdr"; }

registry; page 1 '{"name":"o/r","tags":["0.1.0","latest"]}'
check "list-tags: one page" "0|0.1.0,latest" "$(run list-tags o/r)"
registry; page 1 '{"name":"o/r","tags":["a","b"]}'; next 1 b; page 2 '{"name":"o/r","tags":["c"]}'
check "list-tags: follows the next page" "0|a,b,c" "$(run list-tags o/r)"
check "list-tags: the second request is the linked one" "https://ghcr.io/v2/o/r/tags/list?last=b&n=1000" "$(tail -n 1 "$FAKE/urls")"
registry; page 1 '{"name":"o/r","tags":null}'
check "list-tags: a package without tags" "0|" "$(run list-tags o/r)"
registry
check "list-tags: a failed request is an error" "1|" "$(run list-tags o/r)"
registry; page 1 '{"name":"o/r","tags":["a"]}'; next 1 a
check "list-tags: a failed second page is an error" "1|" "$(run list-tags o/r)"
registry; page 1 '{"errors":[]}'
check "list-tags: a body without tags is an error" "1|" "$(run list-tags o/r)"
registry; page 1 'not json'
check "list-tags: a body that is not JSON is an error" "1|" "$(run list-tags o/r)"

registry; page 1 '{"tags":["0.1.0"]}'
check "unpublished: a new version" "0|" "$(run unpublished 0.2.0 o/r)"
registry; page 1 '{"tags":["0.1.0"]}'
check "unpublished: a version already in the registry is refused" "1|" "$(run unpublished 0.1.0 o/r)"
registry
check "unpublished: an unreadable registry does not stop the early check (publish checks again)" "0|" "$(run unpublished 0.1.0 o/r)"

# notes: the image section of a GitHub Release
NOTES=$("$RC" notes ghcr.io/o/r 0.1.0 sha256:abc o/r 2>/dev/null)
check "notes: exit status" "0" "$?"
check_contains "notes: pull command" "docker pull ghcr.io/o/r:0.1.0" "$NOTES"
check_contains "notes: verify command" "gh attestation verify oci://ghcr.io/o/r@sha256:abc --repo o/r" "$NOTES"
check "notes: missing arguments are refused" "1|" "$(run notes ghcr.io/o/r)"

summary
