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

summary
