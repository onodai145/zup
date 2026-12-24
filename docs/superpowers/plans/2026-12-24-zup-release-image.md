# zup Docker イメージのリリース 実装計画

> **実行する人へ:** 必須のサブスキル: superpowers:subagent-driven-development(推奨)または superpowers:executing-plans で、タスクごとに実装する。手順は、チェックボックス(`- [ ]`)で追う。

**目的:** バージョンタグ(`v0.1.0`)を push すると、CI が全テストと、amd64 と arm64 の実機でのコンテナスモークを通してから、`ghcr.io/<リポジトリ>` に公開する。出自の証明(attestation)と SBOM、OCI のラベルを付ける。

**構成:** 版の正は `build.zig.zon` の `.version`。`build.zig` が読んでビルドオプションにし、`src/version.zig` 経由で起動ログ(`zup <版>`)に出す。タグの規則(形式、版の一致、`main` の履歴、付けるタグの計算)は、`scripts/release-check.sh`(POSIX sh)に切り出して、シェルのテスト(`scripts/test-release-check.sh`)で固める。`.github/workflows/release.yml` が `check` → `ci`(既存の `ci.yml` を `workflow_call` で呼ぶ)→ `image`(amd64 と arm64、実機のランナー)→ `publish` の順に動かす。

**技術:** Zig 0.17.1(`std.Build.Step.Options`、`std.SemanticVersion`)、POSIX sh、GitHub Actions(docker/*、actions/attest-*、anchore/sbom-action)、`gh`、`docker buildx imagetools`、`jq`。

**仕様:** `docs/superpowers/specs/2026-12-24-zup-release-image-design.md`(承認済み)。この計画で、仕様から決めたことが 4 つある(下の「この計画で決めたこと」)。

## 前提(今の `main` でできていること)

- `main` は PR #18 のマージコミット `85da8db`。第 1〜2d 段階、3a、3b が入っている。単体テストは 474 本、`test-image` が 37 本、`test-db` が 35 本、`test-captcha` が 21 本、スモークが 86 本、e2e が 301 本、`docker-smoke.sh` が 28 本。
- `Dockerfile` は、`TARGETARCH` で amd64 と arm64 を分けている。実行段は変えない。arm64 は、実機で動かしたことがない。
- `.github/workflows/ci.yml` は、`unit` と `integration` の 2 ジョブ。`integration` が `scripts/docker-smoke.sh` を走らせる(amd64 のみ)。`.github/workflows` に、ほかのファイルはない。タグも Release もない。
- `build.zig.zon` の `.version` は `"0.0.1"`。バイナリは版を出さない。
- `scripts/lib.sh` に `check`、`check_contains`、`summary`(シェルのテストの手本)。`scripts/docker-smoke.sh` は、`ZUP_IMAGE` が設定されていればビルドしない。
- このマシンには、MariaDB のヘッダ(`/usr/include/mariadb/mysql.h`)がない。**`zup` の実行ファイルは、ここではビルドできない**。`main.zig` がコンパイルできることは、Task 4 の `docker-smoke.sh`(イメージのビルド)と、PR の CI で確かめる。`zig build test`(`src/all_tests.zig`)は、MariaDB なしで動く。
- 開発の環境: ブランチ `docs/release-image-spec` に、仕様書とこの計画書がある。**実装は、ここから `feat/release-image` を切って行う**(仕様書と計画書も、同じ PR に入る)。
- Docker のイメージの取得(ベースイメージ、`mysql:latest`、Zig の取得)を伴う手順(Task 4 の `docker-smoke.sh`)は、ダウンロードを伴うので、**実行の前に、ユーザーの許可を取る**。

## コマンド(この計画の全体で使う)

```sh
S=/tmp/claude-1000/s/043035505950/scratchpad
C=$S/zc-release                 # Zig のキャッシュ。終わったら消す
zig build test --cache-dir $C --summary all     # 単体テスト(MariaDB 不要)
zig fmt --check src build.zig build.zig.zon
scripts/test-release-check.sh                   # この計画で足すシェルのテスト
```

## この計画で決めたこと(仕様の「計画で決める」の答え)

1. **版を読む方法**: `build.zig` の先頭で `const zon = @import("build.zig.zon");` とし、`zon.version` を `b.addOptions()` に渡す。0.17.1 の使い捨ての試作(`build.zig` + `std.SemanticVersion.parse` のテスト)で、動くことを確かめた。代替案(`.version` を `build.zig` に移す)は、要らない。
2. **SBOM のツール**: `anchore/sbom-action`(Syft)。形式は `spdx-json`(SPDX 2.3)。**index を渡すと、Syft は実行するランナーのプラットフォーム(linux/amd64)の SBOM を作る**。arm64 の SBOM は付かない。仕様の第 7 節の手順 4(index の digest のイメージから SPDX を作る)より狭い。`docs/release.md` に、この制限を書く。要望が出たら、プラットフォームごとの SBOM にする。
3. **ライセンスのラベル**: `AGPL-3.0-only`(`README.md` の表記と同じ)。
4. **作業の場所**: `scripts/release-check.sh` は、3 つのサブコマンド(`validate`、`on-main`、`tags`)を持つ。`validate` は `key=value` の行を標準出力に出す(`$GITHUB_OUTPUT` にそのまま追記できる)。

## Global Constraints(仕様から、そのまま)

- 公開先: `ghcr.io/onodai145/zup`(ワークフローでは `ghcr.io/${{ github.repository }}`)。取得は認証なし。CI は `GITHUB_TOKEN` だけで push する(追加のシークレットは登録しない)。
- アーキテクチャ: `linux/amd64` と `linux/arm64`。どちらも実機のランナー(`ubuntu-24.04`、`ubuntu-24.04-arm`)で `docker-smoke.sh` を通してから公開する。QEMU は使わない。
- 起動は、バージョンタグ `v*` の push だけ。`pull_request_target` と `workflow_dispatch` は使わない。
- 版の正は `build.zig.zon` の `.version`。タグ(`v` を除く)と一致しなければ、公開を止める。
- タグの形式: `^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$`。ビルドメタデータ(`+build`)は断る。
- タグのコミットは `origin/main` の祖先であること。
- 付けるタグ: 安定版 `0.1.0`、`0.1`、`latest`。プレリリースは `0.1.0-rc.1` だけ。メジャーだけのタグは付けない。公開済みの安定版の最大より小さい版は `latest` を動かさず、同じ `MAJOR.MINOR` により大きい版があれば `MAJOR.MINOR` も動かさない。
- 同じ版のタグがレジストリにあれば、公開を止める(公開した版は、書き換えない)。
- 証明: GitHub の attestation(出自の証明と SBOM)を index の digest に付け、`gh attestation verify` で自分で確かめてから、版のタグを付ける。buildx 自身の provenance と SBOM は付けない(`provenance: false`、`sbom: false`)。
- ラベル(OCI 標準): `source`、`revision`、`version`、`created`、`licenses`。
- 権限: `permissions` の既定は空(`{}`)。ジョブごとに必要なものだけ。`packages: write` は `image` と `publish` だけ。`attestations: write`、`id-token: write`、`contents: write` は `publish` だけ。
- 第三者のアクションは、コミットの SHA で固定し、コメントに版を書く。`run:` の中に `${{ }}` を書かない(値は `env:` で渡す)。
- 同じタグの同時実行は、キャンセルしない(`concurrency: release-${{ github.ref }}`、`cancel-in-progress: false`)。
- コミットは、件名だけの 1 行(本文なし)。末尾に `Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>` を、2 つ目の `-m` で付ける。PR の本文は日本語。
- 公開のリポジトリに、実在のドメイン、NFS のアドレス、ホストの IP、メールアドレスを書かない(`example.com` を使う)。
- タグの push(公開)は、この計画では行わない(Task 7、ユーザーの許可を、毎回取る)。

## Review Focus(仕様が含意するが、テストが直接は踏まない入力と失敗)

1. **タグのコミットが `main` の外(未マージのブランチ)にあるとき**: 公開されず、`check` で止まる。→ Task 2 の `on-main` のテスト。
2. **同じ版を 2 度出す、または、部分的に失敗したあとの再実行**: 2 度目は「すでにある」で止まり、タグを書き換えない。→ Task 2 の `tags` のテスト(既存のタグに同じ版)。
3. **古い版を、新しい版のあとに出す(`1.3.9` を `1.4.2` のあとに)**: `latest` と、より大きい版のある `MAJOR.MINOR` を動かさない。`1.3.10` は `1.3.9` より新しい(数として比べる)。→ Task 2 の `tags` のテスト。
4. **プレリリースの扱い**: `latest` と `MAJOR.MINOR` を動かさない。既存のプレリリースのタグは、安定版の比較に混ぜない。→ Task 2 の `tags` のテスト。
5. **埋め込んだ版が `build.zig.zon` と食い違う**: 起動ログの `zup <版>` が、`build.zig.zon` のものと一致しないと、コンテナのスモークが失敗する。→ Task 4 の `docker-smoke.sh` のチェック。
6. **レジストリのタグ一覧が取れない**(認証、ネットワーク)**とき**: 空の一覧として進まず、失敗する(`curl -f`、パイプにしない)。→ Task 5 の構造の検査(`release.yml` の `tags` の手順に `curl -fsS` があり、`jq` にパイプしていない)。実際の動きは、Task 7 のプレリリースで確かめる。

---

## ファイル構成

| ファイル | 役割 |
|---|---|
| `src/version.zig`(新) | `pub const string`(ビルドオプションの版)。テスト 1 本。 |
| `build.zig` | `build.zig.zon` から版を読み、`build_options` として `exe` と `tests` に渡す。 |
| `src/main.zig` | 起動の最初に `zup <版>` を出す。 |
| `src/all_tests.zig` | `version.zig` を足す。 |
| `scripts/release-check.sh`(新) | `validate`、`on-main`、`tags`。 |
| `scripts/test-release-check.sh`(新) | 上のシェルのテスト。 |
| `.github/workflows/ci.yml` | `workflow_call` を足す。`unit` ジョブで `test-release-check.sh` を走らせる。 |
| `scripts/docker-smoke.sh` | 起動ログの版が `build.zig.zon` と一致するチェックを足す(28 → 29 本)。 |
| `.github/workflows/release.yml`(新) | `check`、`ci`、`image`、`publish`。 |
| `docs/release.md`(新)、`docs/docker.md`、`deploy/docker/compose.example.yml`、`README.md` | 文書。 |

---

### Task 1: 版を埋め込み、起動ログに出す

**Files:**
- Create: `src/version.zig`
- Modify: `src/all_tests.zig`、`build.zig`、`src/main.zig`

**Interfaces:**
- Consumes: なし。
- Produces: `@import("version.zig").string: []const u8`(`build.zig.zon` の `.version`)。ビルドオプション名は `build_options`、フィールドは `version`。Task 4 が、起動ログの `zup <版>` に頼る。

- [ ] **Step 1: ブランチを切る**

```sh
git checkout docs/release-image-spec
git checkout -b feat/release-image
git status --short
```

Expected: ブランチ `feat/release-image` に切り替わる。`git status` は空。

- [ ] **Step 2: 失敗するテストを書く**

`src/version.zig`(新規):

```zig
//! The version of this build: the `.version` of build.zig.zon, which build.zig hands over as a build option.
const std = @import("std");
const build_options = @import("build_options");

pub const string: []const u8 = build_options.version;

test "the embedded version is a semantic version" {
    _ = try std.SemanticVersion.parse(string);
}
```

`src/all_tests.zig` の `_ = @import("upload.zig");` の次の行に足す:

```zig
    _ = @import("version.zig");
```

- [ ] **Step 3: 失敗を確かめる**

Run: `zig build test --cache-dir $C --summary all 2>&1 | tail -15`
Expected: FAIL。`no module named 'build_options' available within module` のような、コンパイルエラー(`build.zig` がまだ渡していない)。

- [ ] **Step 4: `build.zig` で版を渡す**

`build.zig` の先頭の `const std = @import("std");` の次の行に足す:

```zig
const zon = @import("build.zig.zon");
```

`    const worker = b.addExecutable(.{` の直前に足す:

```zig
    // The version comes from build.zig.zon, the one place it is written down (spec 2026-12-24, section 4).
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", zon.version);

```

`    linkImage(b, exe.root_module, image, target, optimize);\n    b.installArtifact(exe);` を次に置き換える:

```zig
    linkImage(b, exe.root_module, image, target, optimize);
    exe.root_module.addOptions("build_options", build_options);
    b.installArtifact(exe);
```

`    const run_tests = b.addRunArtifact(tests);` の直前に足す:

```zig
    tests.root_module.addOptions("build_options", build_options);
```

- [ ] **Step 5: テストが通ることを確かめる**

Run: `zig build test --cache-dir $C --summary all 2>&1 | tail -8; zig fmt --check src build.zig build.zig.zon && echo fmt-ok`
Expected: `Build Summary` が成功し、`475/475 tests passed`(474 + 1)に相当する行。`fmt-ok`。

- [ ] **Step 6: 起動ログに版を出す**

`src/main.zig` の `const storage = @import("storage.zig");` の次の行に足す:

```zig
const build_version = @import("version.zig");
```

`    const arena = init.arena.allocator();`(`pub fn main` の中。`const io = init.io;` の次の行)の次の行に足す:

```zig
    log.info("zup {s}", .{build_version.string});
```

- [ ] **Step 7: 整形の確認と、単体テストの再実行**

Run: `zig fmt --check src build.zig build.zig.zon && echo fmt-ok; zig build test --cache-dir $C --summary all 2>&1 | tail -4`
Expected: `fmt-ok`。テストは成功(475 本)。`main.zig` は、このマシンではコンパイルできない(MariaDB のヘッダがない)。Task 4 と CI で確かめる。

- [ ] **Step 8: コミット**

```sh
git add src/version.zig src/all_tests.zig build.zig src/main.zig
git commit -m "feat: embed the build.zig.zon version and log it at start-up" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 2: タグの規則(`scripts/release-check.sh`)とシェルのテスト

**Files:**
- Create: `scripts/release-check.sh`、`scripts/test-release-check.sh`(どちらも実行権限を付ける)

**Interfaces:**
- Consumes: `scripts/lib.sh` の `check`、`summary`。
- Produces(Task 3 と Task 5 が使う):
  - `scripts/release-check.sh validate <tag> <build.zig.zon>`: 成功すると標準出力に `version=<版>` と `prerelease=<true|false>` の 2 行。失敗は、終了コード 1 と標準エラーに理由。
  - `scripts/release-check.sh on-main <commit> <main-ref>`: コミットが `<main-ref>` の祖先なら 0、そうでなければ 1。
  - `scripts/release-check.sh tags <版> [既存のタグ…]`: 付けるタグを、1 行に 1 つ、標準出力に出す(1 行目は常に完全な版)。同じ版が既存にあれば、終了コード 1。

- [ ] **Step 1: 失敗するテストを書く**

`scripts/test-release-check.sh`(新規):

```sh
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
check "tags: a first stable version" "0|0.1.0,0.1,latest," "$(run tags 0.1.0)"
check "tags: a pre-release only gets its full version" "0|0.1.0-rc.1," "$(run tags 0.1.0-rc.1)"
check "tags: a pre-release does not move latest even with nothing newer" "0|1.0.0-rc.1," "$(run tags 1.0.0-rc.1 0.9.0 0.9 latest)"
check "tags: the next patch moves 0.1 and latest" "0|0.1.1,0.1,latest," "$(run tags 0.1.1 0.1.0 0.1 latest sha-abc 0.1.0-rc.1)"
check "tags: a version that is already there is refused" "1|" "$(run tags 0.1.0 0.1.0 0.1 latest)"
check "tags: a pre-release that is already there is refused" "1|" "$(run tags 0.1.0-rc.1 0.1.0-rc.1)"
check "tags: an older minor line does not move latest" "0|1.3.9,1.3," "$(run tags 1.3.9 1.4.2 1.4 1.3.8 1.3 latest)"
check "tags: 1.3.10 is newer than 1.3.9 (numbers, not text)" "0|1.3.10,1.3,latest," "$(run tags 1.3.10 1.3.9 1.3 latest)"
check "tags: an older patch moves neither latest nor its minor tag" "0|1.3.8," "$(run tags 1.3.8 1.3.9 1.3 latest)"
check "tags: pre-releases in the registry are not compared" "0|0.2.0,0.2,latest," "$(run tags 0.2.0 0.2.0-rc.1 0.1.0 latest)"
check "tags: a version with a leading v is refused" "1|" "$(run tags v0.1.0)"
check "tags: no version is refused" "1|" "$(run tags)"
check "no sub-command is refused" "1|" "$(run)"
check "an unknown sub-command is refused" "1|" "$(run frobnicate)"

summary
```

```sh
chmod +x scripts/test-release-check.sh
```

- [ ] **Step 2: 失敗を確かめる**

Run: `scripts/test-release-check.sh 2>&1 | tail -6`
Expected: `release-check.sh` がない。ほとんどのチェックが `FAIL`(`validate` の成功のケースが `127|` などになる)。最後に `0 passed` か少数の `passed` と、`failed`。終了コードは 1。

- [ ] **Step 3: 実装する**

`scripts/release-check.sh`(新規):

```sh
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
```

```sh
chmod +x scripts/release-check.sh
```

- [ ] **Step 4: 通ることを確かめる**

Run: `scripts/test-release-check.sh 2>&1 | tail -6; echo "status=$?"`
Expected: すべて `ok`。最後の行は `NN passed, 0 failed`(NN は 40 前後)。`$?` は `tail` のものなので、別に `scripts/test-release-check.sh >/dev/null; echo $?` で `0` を確かめる。

- [ ] **Step 5: シェルの検査**

Run: `shellcheck scripts/release-check.sh scripts/test-release-check.sh && echo shellcheck-ok`
Expected: `shellcheck-ok`。警告が出たら、直す(`# shellcheck disable` は、理由を書ける場合だけ)。

- [ ] **Step 6: コミット**

```sh
git add scripts/release-check.sh scripts/test-release-check.sh
git commit -m "feat: add the release tag rules and their shell tests" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 3: `ci.yml` を再利用できるようにし、シェルのテストを CI で走らせる

**Files:**
- Modify: `.github/workflows/ci.yml`

**Interfaces:**
- Consumes: Task 2 の `scripts/test-release-check.sh`。
- Produces: `ci.yml` が `workflow_call` で呼べる(Task 5 の `ci` ジョブが `uses: ./.github/workflows/ci.yml`)。

- [ ] **Step 1: `workflow_call` を足す**

`.github/workflows/ci.yml` の

```yaml
on:
  pull_request:
  push:
    branches: [main]
```

を次に置き換える:

```yaml
on:
  pull_request:
  push:
    branches: [main]
  workflow_call: # release.yml runs these same tests on the tagged commit
```

- [ ] **Step 2: `unit` ジョブに、シェルのテストを足す**

`      - name: Format` の手順の直前に足す:

```yaml
      - name: Release rules (shell tests of scripts/release-check.sh)
        run: scripts/test-release-check.sh
```

- [ ] **Step 3: 構文を確かめる**

Run: `python3 -I -c "import yaml,sys; d=yaml.safe_load(open('.github/workflows/ci.yml')); print(sorted(d[True].keys()))"`
Expected: `['pull_request', 'push', 'workflow_call']`(`on` は YAML では `True` として読まれる)。

- [ ] **Step 4: コミット**

```sh
git add .github/workflows/ci.yml
git commit -m "ci: let release.yml call the CI jobs and run the release rule tests" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 4: コンテナのスモークで、起動ログの版を確かめる

**Files:**
- Modify: `scripts/docker-smoke.sh`

**Interfaces:**
- Consumes: Task 1 の起動ログ `zup <版>`。
- Produces: `docker-smoke.sh` が 29 本のチェックになる(Task 5 のワークフローと、文書が数を言う)。

- [ ] **Step 1: チェックを足す(失敗するはずの形で)**

`scripts/docker-smoke.sh` の

```sh
check "non-loopback LISTEN is warned about" "1" "$(docker logs "$APP" 2>&1 | grep -c 'non-loopback')"
```

の次の行に足す:

```sh
ZON_VERSION="$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' "$HERE/../build.zig.zon" | head -n 1)"
check_contains "version: the start-up log names the version of build.zig.zon" "zup $ZON_VERSION" "$(docker logs "$APP" 2>&1)"
```

- [ ] **Step 2: 許可を取る**

この手順は、`docker build`(ベースイメージ、apt のパッケージ、Zig の取得)と、`mysql:latest` の取得を伴う。**ユーザーに、実行してよいか聞く**(許可があるまで進めない)。許可の文は、「Docker イメージのビルドと `docker-smoke.sh` の実行(ベースイメージ `debian:bookworm-slim`、`mysql:latest`、Zig の取得を伴う)をしてよいか」。

- [ ] **Step 3: 実行する**

許可を得たら:

```sh
scripts/test-db.sh start
scripts/docker-smoke.sh 2>&1 | tail -12
scripts/test-db.sh stop
```

Expected: `29 passed, 0 failed`。`version: the start-up log names the version of build.zig.zon` が `ok`。(これで、`main.zig` が実際にコンパイルできることも確かめられる。)

`docker-smoke.sh` が使うポート 18090 は、ほかの用途と同時に使わない。

- [ ] **Step 4: 赤の確認(任意だが、やる)**

チェックが本当に食い違いを見つけることを、1 回だけ確かめる。`src/main.zig` の `log.info("zup {s}", ...)` を、一時的に `log.info("zap {s}", ...)` に変えて `ZUP_IMAGE` なしで `scripts/docker-smoke.sh` を実行し、そのチェックだけが `FAIL` になるのを見て、元に戻す(`git checkout src/main.zig`)。(時間がかかるので、Step 3 が通っていて、時間がないときは、省いてよい。省いたら、台帳に書く。)

- [ ] **Step 5: コミット**

```sh
git add scripts/docker-smoke.sh
git commit -m "test: check that the container logs the build.zig.zon version" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 5: `release.yml`

**Files:**
- Create: `.github/workflows/release.yml`

**Interfaces:**
- Consumes: Task 2 の `scripts/release-check.sh`(`validate`、`on-main`、`tags`)と `scripts/test-release-check.sh`、Task 3 の `workflow_call` 付き `ci.yml`、`scripts/docker-smoke.sh`(`ZUP_IMAGE`)、`scripts/test-db.sh`。
- Produces: タグ `v*` の push で動くワークフロー。成果物のアーティファクト `digest-amd64`、`digest-arm64`(中身は、各アーキテクチャのイメージの digest の 16 進)。

アクションの SHA は、実装の前に、公開のタグから引いて固定した(2026-12-24 時点の最新のリリース)。

| アクション | 版 | SHA |
|---|---|---|
| actions/checkout | v7.0.1 | `3d3c42e5aac5ba805825da76410c181273ba90b1` |
| docker/setup-buildx-action | v4.4.1 | `f87e5991a6d7451dcb8d9637bfbc97413f497069` |
| docker/login-action | v4.8.0 | `8aa5831fb8d48d8f76594c7ddde61ae58019f550` |
| docker/build-push-action | v7.4.0 | `c3c9e263c25d99ce0380d002d59b67737d91b0dc` |
| docker/metadata-action | v6.2.0 | `dc802804100637a589fabce1cb79ff13a1411302` |
| actions/upload-artifact | v7.0.2 | `cf430e030ddbb5b0abf93d22962f4752f3646cd9` |
| actions/download-artifact | v8.0.2 | `9000827ccba6bdab643e8b6fd33ac0654aef8333` |
| actions/attest-build-provenance | v4.2.2 | `4d101475d8b20a2381f78447822ac1eab6504dd8` |
| actions/attest-sbom | v4.1.0 | `c604332985a26aa8cf1bdc465b92731239ec6b9e` |
| anchore/sbom-action | v0.24.4 | `dfcb83b97731532d72be422cbc51ee64adb6fd56` |

- [ ] **Step 1: 失敗する検査を書く(構造の検査)**

`$S/check-release-yml.py`(スクラッチパッドに置く。リポジトリには入れない):

```python
import re, subprocess, sys, yaml

path = ".github/workflows/release.yml"
text = open(path, encoding="utf-8").read()
d = yaml.safe_load(text)
errors = []

def need(cond, msg):
    if not cond:
        errors.append(msg)

need(d[True] == {"push": {"tags": ["v*"]}}, "the only trigger is a push of v* tags")
need(d["permissions"] == {}, "the default permissions are empty")
need(d["concurrency"]["cancel-in-progress"] is False, "concurrency does not cancel")
jobs = d["jobs"]
need(list(jobs) == ["check", "ci", "image", "publish"], "jobs are check, ci, image, publish: %s" % list(jobs))
need(jobs["ci"]["uses"] == "./.github/workflows/ci.yml", "ci calls ci.yml")
need(jobs["image"]["needs"] == ["check", "ci"], "image needs check and ci")
need(jobs["publish"]["needs"] == ["check", "image"], "publish needs check and image")
for name, j in jobs.items():
    perms = j.get("permissions")
    need(perms is not None, "%s has its own permissions" % name)
    for p in ("attestations", "id-token", "contents"):
        if perms and perms.get(p) == "write":
            need(name == "publish", "%s must not have %s: write" % (name, p))
    if perms and perms.get("packages") == "write":
        need(name in ("image", "publish"), "%s must not have packages: write" % name)
    for s in j.get("steps", []):
        u = s.get("uses")
        if u:
            need(re.fullmatch(r".+@[0-9a-f]{40}", u) is not None, "pinned to a SHA: %s" % u)
        r = s.get("run")
        if r:
            need("${{" not in r, "no expression in a run step: %s" % s.get("name"))
            p = subprocess.run(["bash", "-n"], input=r, text=True, capture_output=True)
            need(p.returncode == 0, "bash -n: %s: %s" % (s.get("name"), p.stderr.strip()))
need({m["arch"] for m in jobs["image"]["strategy"]["matrix"]["include"]} == {"amd64", "arm64"}, "both architectures")
need({m["runner"] for m in jobs["image"]["strategy"]["matrix"]["include"]} == {"ubuntu-24.04", "ubuntu-24.04-arm"}, "native runners")
tags_step = [s for s in jobs["publish"]["steps"] if s.get("id") == "tags"]
need(len(tags_step) == 1, "one tags step")
if tags_step:
    r = tags_step[0]["run"]
    need("curl -fsS" in r, "the tag list is fetched with curl -f")
    need("| jq" not in r, "the tag list is not piped into jq (a failed fetch must not look like an empty list)")
    need("release-check.sh tags" in r, "the tags come from release-check.sh")
need("provenance: false" in text and "sbom: false" in text, "buildx provenance and sbom are off")
need("workflow_dispatch" not in text and "pull_request_target" not in text, "no workflow_dispatch, no pull_request_target")

for e in errors:
    print("FAIL -", e)
print("%d problems" % len(errors))
sys.exit(1 if errors else 0)
```

- [ ] **Step 2: 失敗を確かめる**

Run: `python3 -I $S/check-release-yml.py; echo "status=$?"`
Expected: `release.yml` がないので、`FileNotFoundError`(終了コード 1)。

- [ ] **Step 3: `release.yml` を書く**

`.github/workflows/release.yml`(新規):

```yaml
name: release

# Publishes the container image when a version tag is pushed.
# Design: docs/superpowers/specs/2026-12-24-zup-release-image-design.md. How to release: docs/release.md.
# Third-party actions are pinned to commit SHAs (the tag is in the comment).

on:
  push:
    tags: ['v*']

permissions: {}

concurrency:
  group: release-${{ github.ref }}
  cancel-in-progress: false

env:
  IMAGE: ghcr.io/${{ github.repository }}

jobs:
  check:
    name: check the tag
    runs-on: ubuntu-24.04
    timeout-minutes: 10
    permissions:
      contents: read
    outputs:
      version: ${{ steps.rules.outputs.version }}
      prerelease: ${{ steps.rules.outputs.prerelease }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          fetch-depth: 0
          persist-credentials: false
      - name: Shell tests of the release rules
        run: scripts/test-release-check.sh
      - name: The tag matches build.zig.zon
        id: rules
        env:
          TAG: ${{ github.ref_name }}
        run: scripts/release-check.sh validate "$TAG" build.zig.zon >> "$GITHUB_OUTPUT"
      - name: The tagged commit is in the history of main
        run: scripts/release-check.sh on-main "$GITHUB_SHA" origin/main

  ci:
    name: tests
    needs: check
    permissions:
      contents: read
    uses: ./.github/workflows/ci.yml

  image:
    name: image (${{ matrix.arch }})
    needs: [check, ci]
    runs-on: ${{ matrix.runner }}
    timeout-minutes: 60
    permissions:
      contents: read
      packages: write
    strategy:
      fail-fast: true
      matrix:
        include:
          - arch: amd64
            runner: ubuntu-24.04
          - arch: arm64
            runner: ubuntu-24.04-arm
    env:
      ARCH: ${{ matrix.arch }}
      VERSION: ${{ needs.check.outputs.version }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - uses: docker/setup-buildx-action@f87e5991a6d7451dcb8d9637bfbc97413f497069 # v4.4.1
      - name: Labels
        id: meta
        uses: docker/metadata-action@dc802804100637a589fabce1cb79ff13a1411302 # v6.2.0
        with:
          images: ${{ env.IMAGE }}
          tags: type=raw,value=${{ needs.check.outputs.version }}
          labels: |
            org.opencontainers.image.licenses=AGPL-3.0-only
      - name: Build the image for the smoke test
        uses: docker/build-push-action@c3c9e263c25d99ce0380d002d59b67737d91b0dc # v7.4.0
        with:
          context: .
          platforms: linux/${{ matrix.arch }}
          load: true
          tags: zup:release-${{ matrix.arch }}
          labels: ${{ steps.meta.outputs.labels }}
          cache-from: type=gha,scope=release-${{ matrix.arch }}
          cache-to: type=gha,mode=max,scope=release-${{ matrix.arch }}
          provenance: false
          sbom: false
      - name: Start the test MySQL
        run: scripts/test-db.sh start
      - name: Container smoke test on the image just built
        env:
          ZUP_IMAGE: zup:release-${{ matrix.arch }}
        run: scripts/docker-smoke.sh
      - uses: docker/login-action@8aa5831fb8d48d8f76594c7ddde61ae58019f550 # v4.8.0
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}
      - name: Push the image by digest (no tag)
        id: push
        uses: docker/build-push-action@c3c9e263c25d99ce0380d002d59b67737d91b0dc # v7.4.0
        with:
          context: .
          platforms: linux/${{ matrix.arch }}
          labels: ${{ steps.meta.outputs.labels }}
          cache-from: type=gha,scope=release-${{ matrix.arch }}
          provenance: false
          sbom: false
          outputs: type=image,name=${{ env.IMAGE }},push-by-digest=true,name-canonical=true,push=true
      - name: Pull the pushed image by digest and run the smoke test on it
        env:
          DIGEST: ${{ steps.push.outputs.digest }}
        run: |
          set -eu
          docker pull "$IMAGE@$DIGEST"
          ZUP_IMAGE="$IMAGE@$DIGEST" scripts/docker-smoke.sh
      - name: Keep the digest
        env:
          DIGEST: ${{ steps.push.outputs.digest }}
        run: |
          set -eu
          mkdir digests
          printf '%s\n' "${DIGEST#sha256:}" > "digests/$ARCH"
      - uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2
        with:
          name: digest-${{ matrix.arch }}
          path: digests/${{ matrix.arch }}
          if-no-files-found: error
          retention-days: 7
      - name: Remove the test MySQL
        if: always()
        run: scripts/test-db.sh stop

  publish:
    name: publish
    needs: [check, image]
    runs-on: ubuntu-24.04
    timeout-minutes: 30
    permissions:
      contents: write
      packages: write
      attestations: write
      id-token: write
    env:
      VERSION: ${{ needs.check.outputs.version }}
      PRERELEASE: ${{ needs.check.outputs.prerelease }}
      GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - uses: actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333 # v8.0.2
        with:
          pattern: digest-*
          path: digests
          merge-multiple: true
      - uses: docker/setup-buildx-action@f87e5991a6d7451dcb8d9637bfbc97413f497069 # v4.4.1
      - uses: docker/login-action@8aa5831fb8d48d8f76594c7ddde61ae58019f550 # v4.8.0
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}
      - name: Combine the two images into one index (a temporary tag only)
        id: index
        run: |
          set -euo pipefail
          amd64=$(cat digests/amd64)
          arm64=$(cat digests/arm64)
          for d in "$amd64" "$arm64"; do
            printf '%s' "$d" | grep -Eq '^[0-9a-f]{64}$' || { echo "not a sha256 digest: $d" >&2; exit 1; }
          done
          docker buildx imagetools create -t "$IMAGE:sha-$GITHUB_SHA" "$IMAGE@sha256:$amd64" "$IMAGE@sha256:$arm64"
          digest=$(docker buildx imagetools inspect "$IMAGE:sha-$GITHUB_SHA" --format '{{json .Manifest}}' | jq -r .digest)
          platforms=$(docker buildx imagetools inspect "$IMAGE:sha-$GITHUB_SHA" --raw | jq -r '.manifests[].platform | "\(.os)/\(.architecture)"' | sort | tr '\n' ' ')
          [ "$platforms" = "linux/amd64 linux/arm64 " ] || { echo "unexpected platforms: $platforms" >&2; exit 1; }
          echo "digest=$digest" >> "$GITHUB_OUTPUT"
      - name: Decide the tags (a published version is never overwritten)
        id: tags
        run: |
          set -euo pipefail
          token=$(printf '%s' "$GH_TOKEN" | base64 -w0)
          curl -fsS --retry 3 -H "Authorization: Bearer $token" -o tags.json "https://ghcr.io/v2/${GITHUB_REPOSITORY}/tags/list?n=1000"
          jq -r '.tags[]?' tags.json > existing.txt
          # shellcheck disable=SC2046 # the registry tag names have no spaces
          tags=$(scripts/release-check.sh tags "$VERSION" $(cat existing.txt))
          { echo 'tags<<EOF'; echo "$tags"; echo 'EOF'; } >> "$GITHUB_OUTPUT"
      - name: SBOM (SPDX) of the image
        uses: anchore/sbom-action@dfcb83b97731532d72be422cbc51ee64adb6fd56 # v0.24.4
        with:
          image: ${{ env.IMAGE }}@${{ steps.index.outputs.digest }}
          registry-username: ${{ github.actor }}
          registry-password: ${{ secrets.GITHUB_TOKEN }}
          format: spdx-json
          output-file: sbom.spdx.json
          upload-artifact: false
          upload-release-assets: false
          dependency-snapshot: false
      - name: Attest the provenance
        uses: actions/attest-build-provenance@4d101475d8b20a2381f78447822ac1eab6504dd8 # v4.2.2
        with:
          subject-name: ${{ env.IMAGE }}
          subject-digest: ${{ steps.index.outputs.digest }}
          push-to-registry: true
      - name: Attest the SBOM
        uses: actions/attest-sbom@c604332985a26aa8cf1bdc465b92731239ec6b9e # v4.1.0
        with:
          subject-name: ${{ env.IMAGE }}
          subject-digest: ${{ steps.index.outputs.digest }}
          sbom-path: sbom.spdx.json
          push-to-registry: true
      - name: Verify the attestations ourselves
        env:
          DIGEST: ${{ steps.index.outputs.digest }}
        run: |
          set -eu
          gh attestation verify "oci://$IMAGE@$DIGEST" --repo "$GITHUB_REPOSITORY"
          gh attestation verify "oci://$IMAGE@$DIGEST" --repo "$GITHUB_REPOSITORY" --predicate-type https://spdx.dev/Document/v2.3
      - name: Add the version tags (this is the moment of publication)
        env:
          DIGEST: ${{ steps.index.outputs.digest }}
          TAGS: ${{ steps.tags.outputs.tags }}
        run: |
          set -euo pipefail
          args=""
          for t in $TAGS; do args="$args -t $IMAGE:$t"; done
          # shellcheck disable=SC2086 # the tag names have no spaces
          docker buildx imagetools create $args "$IMAGE@$DIGEST"
          for t in $TAGS; do
            got=$(docker buildx imagetools inspect "$IMAGE:$t" --format '{{json .Manifest}}' | jq -r .digest)
            [ "$got" = "$DIGEST" ] || { echo "$IMAGE:$t is $got, expected $DIGEST" >&2; exit 1; }
          done
      - name: GitHub Release
        env:
          DIGEST: ${{ steps.index.outputs.digest }}
        run: |
          set -eu
          {
            echo "## Container image"
            echo
            echo "    docker pull $IMAGE:$VERSION"
            echo
            echo "Verify the build (GitHub attestation):"
            echo
            echo "    gh attestation verify oci://$IMAGE@$DIGEST --repo $GITHUB_REPOSITORY"
            echo
            echo "Digest: \`$DIGEST\`. Pin the full version or the digest, not 0.x or latest."
          } > notes.md
          if [ "$PRERELEASE" = true ]; then set -- --prerelease; else set --; fi
          gh release create "$GITHUB_REF_NAME" --verify-tag --generate-notes --notes-file notes.md "$@"
```

- [ ] **Step 4: 構造の検査を通す**

Run: `python3 -I $S/check-release-yml.py; echo "status=$?"`
Expected: `0 problems`、`status=0`。`FAIL` が出たら、`release.yml` を直す(検査の方を弱めない)。

- [ ] **Step 5: シェルの検査と、actionlint**

Run: `shellcheck scripts/*.sh && echo shellcheck-ok; which actionlint || echo "actionlint is not installed"`
Expected: `shellcheck-ok`。`actionlint` は、入っていない。**入れてよいか、ユーザーに聞く**(許可がなければ、入れない。台帳に「actionlint は未実行」と書き、最終の報告に載せる)。入っているか許可が出たら、`actionlint .github/workflows/release.yml .github/workflows/ci.yml` を実行して、警告ゼロを確かめる。

- [ ] **Step 6: コミット**

```sh
git add .github/workflows/release.yml
git commit -m "ci: add the release workflow that publishes the image to ghcr.io" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 6: 文書

**Files:**
- Create: `docs/release.md`
- Modify: `docs/docker.md`、`deploy/docker/compose.example.yml`、`README.md`、`docs/ops.md`(スモークの本数がある場合だけ)

**Interfaces:**
- Consumes: Task 1〜5 の動き。
- Produces: 利用者と運用者が読む手順。

- [ ] **Step 1: `docs/release.md` を書く**

`docs/release.md`(新規):

````markdown
# イメージのリリース

zup の Docker イメージは、バージョンタグ(`v0.1.0` など)を push すると、CI が検証して、`ghcr.io/onodai145/zup` に公開する。設計は `docs/superpowers/specs/2026-12-24-zup-release-image-design.md`、ワークフローは `.github/workflows/release.yml`。

## 取得と検証(使う側)

```sh
docker pull ghcr.io/onodai145/zup:0.1.0
gh attestation verify oci://ghcr.io/onodai145/zup:0.1.0 --repo onodai145/zup
```

- 付くタグ: 安定版は `0.1.0`、`0.1`、`latest`。プレリリースは `0.1.0-rc.1` だけ(`0.1` と `latest` は動かない)。
- **本番は、完全な版(`0.1.0`)か、digest(`@sha256:…`)で固定する**。`0.1` と `latest` は、動くタグ。ghcr.io のタグは、あとから上書きできる。
- `linux/amd64` と `linux/arm64` の両方が入った 1 つのタグ。どちらも、公開の前に、実機のランナーで `scripts/docker-smoke.sh` を通している。
- 起動ログの最初に `zup <版>` が出る(`docker logs`)。
- SBOM(SPDX)も、同じ方法(`--predicate-type https://spdx.dev/Document/v2.3`)で確かめられる。**SBOM は linux/amd64 のものだけ**(Syft が、index を、実行したランナーのプラットフォームで読むため)。

## 出す手順(出す側)

1. 版を上げる PR を作る。`build.zig.zon` の `.version` を、出す版に書き換える(`0.1.0` や `0.1.0-rc.1`)。マージする。
2. `main` の、そのコミットに、タグを打って push する。`v` + 版(`.version` と一致すること)。

   ```sh
   git checkout main && git pull
   git tag v0.1.0
   git push origin v0.1.0
   ```

3. GitHub の Actions の `release` を見る。`check` → `tests` → `image (amd64)` と `image (arm64)` → `publish` の順に進む。
4. 終わると、GitHub Release ができ、イメージに版のタグが付く。

タグの規則: `v` + `MAJOR.MINOR.PATCH`(プレリリースは `-rc.1` のように、`.` 区切りの英数字)。`v1.2`、`1.2.3`、`v1.2.3+build` は断る。タグのコミットは、`main` の履歴にあること。`.version` とタグが違うと、止まる。同じ版のタグがレジストリにあっても止まる(公開した版は書き換えない)。

## 失敗したとき

- `check`、`tests`、`image` で失敗: 版のタグは付いていない(何も公開されていない)。直してから、**タグを消して打ち直す**か、新しい版にする。

  ```sh
  git push origin :refs/tags/v0.1.0   # リモートのタグを消す
  git tag -d v0.1.0                   # ローカルのタグを消す
  ```

  `image` が push した、タグのない digest がレジストリに残ることがある。害はなく、手では消さなくてよい。
- `publish` の、版のタグを付けるより前で失敗: 版のタグは付いていない。同じ実行を、GitHub の画面から再実行してよい(仮のタグ `sha-<コミット>` を上書きするだけ)。
- 版のタグを付けたあとで失敗(Release の作成など): 再実行は「同じ版がある」で止まる。足りないものだけを手で直す。
  - Release がなければ: `gh release create v0.1.0 --verify-tag --generate-notes`(プレリリースなら `--prerelease`)。
  - イメージに問題があれば: 版のタグを、パッケージの画面で消し、**新しい版**で出し直す。公開した版は、書き換えない。
- 公開した版に問題が見つかったとき: その版は消さず、直した次の版を出す。`latest` は、次の安定版で動く。

## 最初の公開のあとに、一度だけ(あなたの作業)

- ghcr.io のパッケージ `zup` が「非公開」になっていないか、パッケージの設定(リポジトリの Packages)で確かめる。非公開なら、取得に認証が要る。「公開」に変えると、元に戻せない可能性がある(未確認)ので、確かめてから変える。
- `v*` のタグに、リポジトリの ruleset をかけて、作れる人を絞る(書き込み権限のある人が、勝手に公開できないようにする)。

## 仕組み(要点)

- `check`: タグの形式、`build.zig.zon` との一致、`main` の履歴を、`scripts/release-check.sh` で確かめる(テストは `scripts/test-release-check.sh`)。
- `tests`: `ci.yml` を、タグのコミットで、そのまま呼ぶ(単体、DB、e2e、スモーク)。
- `image`: アーキテクチャごとに、実機のランナーで、ビルド → `docker-smoke.sh` → digest で push(タグなし)→ push した digest を取得して、もう一度 `docker-smoke.sh`。
- `publish`: 2 つを 1 つの index にまとめ(仮のタグだけ)→ レジストリの既存のタグを見て、付けるタグを決める → SBOM → 出自の証明と SBOM の attestation → `gh attestation verify` → 版のタグを付ける(ここが公開の瞬間)→ GitHub Release。
- 権限: 書き込みは、`image`(`packages`)と `publish`(`packages`、`attestations`、`id-token`、`contents`)だけ。シークレットは、組み込みの `GITHUB_TOKEN` だけ。
- 第三者のアクションは、コミットの SHA で固定している。更新は手で行う(`release.yml` の SHA とコメントの版を、そろえて書き換える)。
````

- [ ] **Step 2: `docs/docker.md` に、公開イメージの節を足す**

`docs/docker.md` の `## 検証済みと未検証` の直前に足す:

```markdown
## 公開イメージ(ghcr.io)

ビルドせずに、公開したイメージを使える: `ghcr.io/onodai145/zup:<版>`(`linux/amd64` と `linux/arm64`)。
compose の例では、`build:` の代わりに `image:` を書く(例の中のコメントを見る)。本番は、完全な版(`0.1.0`)か digest で固定する。
出し方、取得と検証(`gh attestation verify`)、失敗したときの直し方は、`docs/release.md`。
```

- [ ] **Step 3: compose の例に、`image:` の案内を足す**

`deploy/docker/compose.example.yml` の

```yaml
    image: zup:local
```

を次に置き換える:

```yaml
    image: zup:local
    # To use the published image instead of building: delete "build:" above and write
    #   image: ghcr.io/onodai145/zup:0.1.0   # pin the full version or the digest (docs/release.md)
```

- [ ] **Step 4: `README.md` の運用の一覧に足す**

`README.md` の

```markdown
- `docs/docker.md`: Docker での運用(イメージ、compose の例、Traefik と Cloudflare の前提、未検証の点)
```

の次の行に足す:

```markdown
- `docs/release.md`: イメージの公開(版の上げ方、タグの打ち方、取得と検証、失敗したとき)
```

- [ ] **Step 5: スモークの本数を、文書の中で直す**

Run: `grep -rn "28" docs/docker.md docs/ops.md README.md docs/cutover.md | grep -i "smoke\|スモーク\|項目\|checks"`
Expected: 該当する行があれば、`28` を `29` に直す。なければ、何もしない。

- [ ] **Step 6: 確認**

Run: `git diff --stat; grep -rn "onodai145" docs/release.md docs/docker.md deploy/docker/compose.example.yml | cut -c1-120`
Expected: 変更は文書の 4〜5 ファイル。`onodai145` は、公開のリポジトリの所有者名(`ghcr.io/onodai145/zup`)として、すでに公開の情報であり、秘匿の対象ではない。実在のドメイン、IP、メールアドレスは含まない。

- [ ] **Step 7: コミット**

```sh
git add docs/release.md docs/docker.md deploy/docker/compose.example.yml README.md
git add -u docs/ops.md docs/cutover.md 2>/dev/null || true
git commit -m "docs: document releasing and using the published image" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 7: 最初のプレリリース(**実装の完了とは分ける。ユーザーの許可を、手順ごとに取る**)

この Task は、実装者が自動で実行しない。ここまでの Task が PR としてマージされたあとに、ユーザーの許可を取って進める。外に出る操作(PR のマージ、タグの push、パッケージの公開)を含む。

**Files:**
- Modify(PR で): `build.zig.zon`(`.version` を `0.1.0-rc.1` に)。必要なら `docs/docker.md` の arm64 の行。

- [ ] **Step 1: 版を上げる PR**

`feat/release-image` の PR(Task 1〜6)がマージされたあと、新しいブランチで `build.zig.zon` の `.version = "0.0.1"` を `"0.1.0-rc.1"` に書き換え、PR を作る(件名: `chore: set the version to 0.1.0-rc.1`)。マージの許可は、ユーザーから取る。

- [ ] **Step 2: タグを打つ前の確認**

ユーザーに、次を聞く: 「`main` のコミット `<短い SHA>` に、タグ `v0.1.0-rc.1` を打って、origin に push してよいか。push すると、`release` のワークフローが動き、`ghcr.io/onodai145/zup` にイメージ(`0.1.0-rc.1` のタグ)と GitHub Release(プレリリース)を公開する」。許可がなければ、止める。

- [ ] **Step 3: タグを push して、見る**

許可を得たら:

```sh
git checkout main && git pull
git tag v0.1.0-rc.1
git push origin v0.1.0-rc.1
gh run watch   # または gh run list --workflow release
```

Expected: `check`、`tests`、`image (amd64)`、`image (arm64)`、`publish` のすべてが成功。見るところ:
  - `image (arm64)` の `docker-smoke.sh` が 29 本とも通る(arm64 で初めて動く)。`mysql:latest` と Mailpit の arm64 版が動くか。
  - `publish` の `Decide the tags` で、ghcr.io のタグ一覧が取れる(初回は、仮のタグ `sha-…` だけ)。
  - `gh attestation verify` が、両方通る。
  - `Add the version tags` の digest の一致の確認が通る。
  - GitHub Release の本文に、`--generate-notes` の自動生成の部分と、`notes.md`(イメージの取得と検証)の両方が出る。

- [ ] **Step 4: 結果を確かめる**

```sh
docker buildx imagetools inspect ghcr.io/onodai145/zup:0.1.0-rc.1
gh attestation verify oci://ghcr.io/onodai145/zup:0.1.0-rc.1 --repo onodai145/zup
gh release view v0.1.0-rc.1
```

Expected: 2 つのプラットフォーム、attestation の検証が成功、`latest` と `0.1` のタグが付いていない、Release がプレリリース。`docker pull` は、取得の許可を取ってから行う。

- [ ] **Step 5: 後始末と記録(PR で)**

- ghcr.io のパッケージの可視性を、ユーザーと確かめる(`docs/release.md` の「最初の公開のあとに」)。
- arm64 のスモークが通ったなら、`docs/docker.md` の「linux/arm64 は…未検証」(ビルドの節の 1 行と、表の 1 行)を、「CI(`release.yml`)の実機のランナーで、`docker-smoke.sh` を通した(版 `0.1.0-rc.1`)」に直す。本番の arm64 の実機での動作は、未確認のまま、と書く。
- 通らなかった項目があれば、仕様の第 13 節(未検証とリスク)に沿って、直すか、仕様を直すか、ユーザーに聞く。
- `v0.1.0` を出すかは、ユーザーが決める。

---

## 自己点検

**仕様との対応:**
- 第 2 節(決定事項): 公開先、アーキテクチャ、起動、版、起動ログ、証明、タグ、同じ版、最初の公開 → Task 1〜5、7。
- 第 3 節(流れ): Task 5。
- 第 4 節(版と起動ログ): Task 1、Task 4。
- 第 5 節(`check`、タグの規則、`latest`): Task 2、Task 5 の `check` ジョブと `tags` の手順。
- 第 6 節(`image`): Task 5(`load` のビルド → スモーク → digest で push → digest でもう一度スモーク → digest の保存)。
- 第 7 節(`publish`): Task 5。SBOM のプラットフォームの範囲は、「この計画で決めたこと」の 2。
- 第 8 節(失敗): Task 5 の構造(タグは最後)、`docs/release.md`。
- 第 9 節(セキュリティ): Task 5 の構造の検査(権限、SHA、`${{` なし、`workflow_dispatch` なし)。タグの保護は、あなたの作業(`docs/release.md`)。
- 第 10 節(構成と導入)、第 11 節(テスト): Task 1〜7。
- 第 13 節(未検証)のうち、1(版を読む方法)は、この計画で確かめた。2〜5 は、Task 7 で確かめる。

**プレースホルダの走査:** 「TBD」「後で」のような記述はない。アクションの SHA は、実際に引いた値。Task 7 の `<短い SHA>` は、実行時に決まる値(コミットの SHA)で、手順の中で「聞く文」の一部。

**型と名前の一貫:** `build_options.version`(Task 1)/ `build_version.string`(Task 1)/ `release-check.sh validate|on-main|tags`(Task 2、3、5)/ アーティファクト `digest-<arch>`(Task 5 の `image` が書き、`publish` が `pattern: digest-*` で読む。ファイル名は `amd64`、`arm64`)。

**仕様から変えたところ(ユーザーに知らせる):** SBOM が linux/amd64 だけを覆う(Syft の動きに由来。Task 5、`docs/release.md` に明記)。
