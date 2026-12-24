#!/bin/sh
# Shell tests of scripts/release.sh, in a throwaway repository with a local bare origin. No network.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/lib.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

git init -q --bare -b main "$WORK/origin.git"
git clone -q "$WORK/origin.git" "$WORK/repo" 2>/dev/null
G="$WORK/repo"
git -C "$G" config user.name tester
git -C "$G" config user.email tester@example.com
printf '.{\n    .name = .zup,\n    .version = "0.0.1",\n    .minimum_zig_version = "0.17.1",\n}\n' > "$G/build.zig.zon"
git -C "$G" add build.zig.zon
git -C "$G" commit -qm init
git -C "$G" push -q origin HEAD:main 2>/dev/null
git -C "$G" checkout -qB main origin/main 2>/dev/null

# release <args...> -> exit status of release.sh run inside the throwaway repository
release() {
  (cd "$G" && "$HERE/release.sh" "$@" >"$WORK/out" 2>&1)
  echo $?
}
# state -> "<branch>|<HEAD>|<changes>|<branches>": what a refusal must leave alone
state() {
  echo "$(git -C "$G" branch --show-current)|$(git -C "$G" rev-parse HEAD)|$(git -C "$G" status --porcelain)|$(git -C "$G" branch --format='%(refname:short)' | tr '\n' ',')"
}
refuses() { # description, message part, args...
  what=$1
  part=$2
  shift 2
  before=$(state)
  check "$what: fails" "1" "$(release "$@")"
  check_contains "$what: says why" "$part" "$(cat "$WORK/out")"
  check "$what: changes nothing" "$before" "$(state)"
}

refuses "no version" "usage"
refuses "two arguments" "usage" 0.1.0 0.2.0
for bad in v0.1.0 0.1 0.1.0+build 01.0.0 '0.1.0/x' ''; do
  refuses "version \"$bad\"" "is not a version" "$bad"
done
refuses "the current version" "already" 0.0.1

echo x > "$G/untracked"
refuses "a dirty tree" "not clean" 0.1.0
rm "$G/untracked"

git -C "$G" checkout -qb other
refuses "not on main" "run it on main" 0.1.0
git -C "$G" checkout -q main
git -C "$G" branch -qD other

git -C "$G" commit -q --allow-empty -m local-only
refuses "main differs from origin" "differs from origin/main" 0.1.0
git -C "$G" reset -q --hard origin/main

base=$(git -C "$G" rev-parse HEAD)
check "a release is prepared" "0" "$(release 0.1.0)"
check "on the release branch" "release/v0.1.0" "$(git -C "$G" branch --show-current)"
check "one commit on top of main" "$base" "$(git -C "$G" rev-parse HEAD~1)"
check "its subject" "chore(release): v0.1.0" "$(git -C "$G" log -1 --format=%s)"
check "only the version file changed" "build.zig.zon" "$(git -C "$G" diff --name-only HEAD~1)"
check "the new version is written" '    .version = "0.1.0",' "$(grep '\.version' "$G/build.zig.zon")"
check "the other version line is left" '    .minimum_zig_version = "0.17.1",' "$(grep minimum "$G/build.zig.zon")"
check "nothing was tagged" "" "$(git -C "$G" tag -l)"
check "nothing was pushed" "main" "$(git -C "$WORK/origin.git" branch --format='%(refname:short)')"

git -C "$G" checkout -q main
refuses "the branch is already there" "release/v0.1.0" 0.1.0

check "a pre-release is prepared" "0" "$(release 0.2.0-rc.1)"
check "with its version" '    .version = "0.2.0-rc.1",' "$(grep '\.version' "$G/build.zig.zon")"

summary
