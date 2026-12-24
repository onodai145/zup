# zup Docker イメージのリリース 設計仕様書

- 日付: 2026-12-24
- 対象: zup の Docker イメージを、バージョンタグから、CI で検証して、GitHub Container Registry(ghcr.io)に公開できるようにする。
- 親の仕様: `2026-12-18-zup-docker-design.md`(イメージ、compose、`docker-smoke.sh`)。
- 状態: 未承認(2026-12-24 起草)。実装計画は、承認のあとに書く。

## 1. 目的と範囲

いまの zup のイメージは、使う人が `docker compose up --build` で、自分でビルドする。`Dockerfile` と `scripts/docker-smoke.sh`(28 本)はあるが、公開の仕組みがない(タグも Release もなく、`.github/workflows` は `ci.yml` だけ。`build.zig.zon` の `.version` は `0.0.1` で、バイナリには版が出ない)。

この仕様は、**バージョンタグを push すると、CI が全テストと、amd64 と arm64 の実機でのコンテナスモークを通してから、`ghcr.io/onodai145/zup` に公開する**仕組みを決める。利用者は、ビルドせずに、版を指定して取得できる。

### 含めないもの

- Docker Hub など、ghcr.io 以外への公開。
- `main` へのマージごとの自動公開(`edge` などの動くタグ)。
- cosign による署名(GitHub の attestation で足りる。第 12 節)。
- Dependabot などによる、アクションとベースイメージの自動更新。
- `Dockerfile` の実行段の変更(いまテストしているものを、そのまま公開する)。
- 旧 PHP のイメージ、Traefik、compose の運用の変更(compose の例に `image:` を足すだけ)。
- 古い版のイメージの自動削除。

## 2. 決定事項

| 項目 | 決定 |
|---|---|
| 公開先 | `ghcr.io/onodai145/zup`(公開リポジトリ。取得は認証なし。CI は `GITHUB_TOKEN` だけで push する) |
| アーキテクチャ | `linux/amd64` と `linux/arm64`。**どちらも実機のランナーで `docker-smoke.sh` を通してから**公開する。QEMU は使わない |
| 起動 | バージョンタグ `v*` の push だけ。手動実行と、`main` へのマージでは公開しない |
| 版の決め方 | `build.zig.zon` の `.version` を正とする。タグ(`v` を除く)と一致しなければ、公開を止める |
| 起動ログ | `zup <版>` の行を出す(版は、ビルド時に `.version` から埋め込む) |
| 証明 | GitHub の attestation(出自の証明と SBOM)を index の digest に付ける。OCI 標準のラベルを付ける。buildx 自身の provenance と SBOM は付けない |
| 安定版のタグ | `0.1.0`、`0.1`、`latest` |
| プレリリースのタグ | `0.1.0-rc.1` だけ(`0.1` と `latest` は動かさない) |
| 同じ版 | 同じ版のタグがレジストリにあれば、公開を止める |
| 最初の公開 | プレリリース `v0.1.0-rc.1` で、全経路を確かめる。そのあと `v0.1.0` を公開するかは、そのときに決める |

## 3. 全体の流れ

1. 版を上げる PR で、`build.zig.zon` の `.version` を書き換えて、`main` にマージする(プレリリースなら `0.1.0-rc.1`)。
2. `main` のそのコミットに、`v0.1.0-rc.1` のタグを打って push する。
3. `release.yml` が、次の 4 つのジョブを、この順に動かす。
   - `check`: タグと版の検査(第 5 節)。
   - `ci`: 既存の `ci.yml` を、タグのコミットで、そのまま呼ぶ。
   - `image`(amd64 と arm64 の 2 本、並行): ビルド → スモーク → アーキテクチャ別の digest として push(第 6 節)。
   - `publish`: index にまとめる → 証明 → 検証 → 版のタグを付ける → GitHub Release を作る(第 7 節)。
4. 前のジョブが失敗したら、次のジョブは動かない。版のタグは、`publish` の最後の段階まで付かない。

## 4. 版と起動ログ

- 版の唯一の正は、`build.zig.zon` の `.version`。Zig の `.version` は、セマンティックバージョン(`0.1.0`、`0.1.0-rc.1`)でなければならない。
- `build.zig` が `build.zig.zon` から版を読み、ビルドオプション(モジュール)として、`main.zig` に渡す。`main.zig` は、起動の最初に `info: zup <版>` を出す。
- テスト: 埋め込んだ版が、`build.zig.zon` の `.version` と一致する(`zig build test`)。版の文字列が、`std.SemanticVersion.parse` で読める。
- `build.zig.zon` を `build.zig` から読む方法(`@import("build.zig.zon")` か、`b.dependency` 経由か)は、Zig 0.17.1 で、実際に試して決める(計画の最初のタスク)。読めなければ、`.version` を `build.zig` の定数に移し、`build.zig.zon` と一致することをテストで確かめる。
- この段階では、`/api` や画面に、版は出さない。

## 5. `check` ジョブとタグの規則

判定と、付けるタグの計算は、YAML に書かず、`scripts/release-check.sh` に置く。テストは `scripts/test-release-check.sh`(シェル。`ci.yml` の `unit` ジョブで毎回走る)。

- **タグの形式**: `^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$`。`v1.2`、`1.2.3`、`v1.2.3+build` は断る(ビルドメタデータは使わない)。
- **未公開の早期確認**: レジストリに同じ版があれば、ビルドの前に止める(一覧が読めないときは警告だけ。`publish` の確認が本番)。そのため `check` に `packages: read` を与える。
- **版の一致**: タグから `v` を除いたものが、`build.zig.zon` の `.version` と、一致する。
- **`main` の履歴**: タグのコミットが `origin/main` の祖先であること(`git merge-base --is-ancestor`)。
- **出力**: プレリリースか(`-` を含むか)、付けるタグの一覧。
  - `v0.1.0` → `0.1.0`、`0.1`、`latest`
  - `v0.1.0-rc.1` → `0.1.0-rc.1`
  - `v1.4.2` → `1.4.2`、`1.4`、`latest`(`1` のような、メジャーだけのタグは付けない。0 系では意味がなく、1 系以降も、必要になってから足す)
- **`latest` の規則**: 安定版のうち、公開済みの安定版の最大より小さい版(たとえば、`1.4.2` のあとに出す `1.3.9`)では、`latest` を動かさない。同じ `MAJOR.MINOR` の中で、より大きい版がすでにあるときも、`MAJOR.MINOR` のタグを動かさない。この比較は、レジストリの既存のタグが要るので、`check` ジョブでは行わず、`publish` ジョブで行う(第 7 節の手順 3)。`check` ジョブの出力は、あくまで「候補」。

## 6. `image` ジョブ

- ランナー: amd64 は `ubuntu-24.04`、arm64 は `ubuntu-24.04-arm`(公開リポジトリでは無料。GitHub の発表: arm64 の標準ランナーの一般提供、2025-08-07)。
- 手順:
  1. `docker/setup-buildx-action`。
  2. `docker/build-push-action` で、`load: true`、`push: false`、タグ `zup:release-<arch>` で、イメージをビルドする。キャッシュは、GitHub Actions のキャッシュ(`type=gha`、アーキテクチャごとのスコープ)。
  3. `scripts/test-db.sh start`(テスト用の MySQL)、`ZUP_IMAGE=zup:release-<arch> scripts/docker-smoke.sh`。失敗したら、ジョブが失敗する。
  4. ghcr.io にログインし、同じ `build-push-action`(同じキャッシュから、層を再利用する)で、`push-by-digest=true`、`name-canonical=true` として push する。タグは付けない。provenance と sbom は、`false`。
  5. push した digest のイメージを `docker pull` し、`ZUP_IMAGE=ghcr.io/onodai145/zup@<digest>` で、`docker-smoke.sh` をもう一度通す(下の注記)。
  6. 手順 5 が通ったら、digest を、アーティファクトとして保存する。
- 権限: このジョブだけ `packages: write`(ほかは `contents: read`)。
- **テストしたものと公開するものを同じにする**: 手順 2 と手順 4 は、同じ入力(同じコミット、同じ `Dockerfile`)から作るが、層が同じになる保証はない。`apt-get` が、ビルドのたびに現在のパッケージを入れる(`Dockerfile` の注記どおり)ので、キャッシュが使えないと、中身が違いうるからである。そこで、手順 4 のあとに、**push した digest のイメージを `docker pull` して、もう一度 `docker-smoke.sh` を通す**(手順 5)。これで、公開するイメージそのものをテストしたことになる。キャッシュの有無にかかわらず、必ず行う。失敗したら、タグがないので、公開はされない。時間は、スモークの 1 回分(数分)増える。

## 7. `publish` ジョブ

1. `docker/login-action`(ghcr.io)。
2. 2 つの digest を、`docker buildx imagetools create` で、1 つの index にまとめ、仮のタグ `sha-<コミットの ID>`(このリポジトリは SHA-256 なので 64 桁)で push する。
3. レジストリの既存のタグを調べる。付けようとする版のタグ(`0.1.0` など)が、すでにあれば、ここで失敗する。既存のタグの一覧は、第 5 節の `latest` の規則にも使う(`scripts/release-check.sh tags <版> <既存のタグ…>` が、付けるタグを最終的に決める)。
4. index の digest に、attestation を付ける。
   - 出自の証明: `actions/attest`(`push-to-registry: true`)。
   - SBOM: index の digest のイメージから、`anchore/sbom-action` で SPDX を作り(linux/amd64 のもの)、`actions/attest`(`sbom-path`、`push-to-registry: true`)で付ける。
   - 実装のときの変更: `actions/attest-sbom` は非推奨になっていたので、どちらも `actions/attest` にした。storage record は作らない(組織のリポジトリだけの機能で、権限が増える)。
5. 自分で検証する: `gh attestation verify oci://ghcr.io/onodai145/zup@<digest> --repo onodai145/zup`。両方のアーキテクチャが index に入っていること(`imagetools inspect`)。
6. 版のタグを付ける(`imagetools create -t 0.1.0 -t 0.1 -t latest ghcr.io/…@<digest>`。`latest` と `MAJOR.MINOR` は、第 5 節の規則のとき)。これが、公開の瞬間。
7. GitHub Release を作る(`gh release create v0.1.0 --generate-notes`。プレリリースなら `--prerelease`。Release の "Latest" は、イメージの `latest` を付けるときだけ `--latest`、それ以外は `--latest=false`。ノートの末尾に、イメージの取得と検証のコマンドを書く)。
- ラベル(OCI 標準)は、`docker/metadata-action` で作り、`image` ジョブのビルドで付ける: `org.opencontainers.image.source`(リポジトリ)、`revision`(コミット)、`version`、`created`、`licenses`(`AGPL-3.0-only` か `-or-later` かは、`LICENSE` と、各ファイルの表記を見て、計画で決める)。
- 権限: このジョブだけ `packages: write`、`attestations: write`、`id-token: write`、`contents: write`。

## 8. 失敗したときの扱い

- `check`、`ci`、`image` のどこで失敗しても、版のタグは付かない。利用者の目に触れるものはない。直してから、同じタグを消して打ち直すか(まだ公開していないので、よい)、新しい版にする。`image` が push した、アーキテクチャ別の digest(タグなし)は残るが、取得する手がかりがない。
- `publish` の手順 2〜5 で失敗しても、版のタグは付かない。再実行すれば、仮のタグ `sha-…` を上書きして、やり直せる。
- 手順 6 のあとに失敗(Release の作成など)したときだけ、再実行は、手順 3 の「同じ版がある」で止まる。この場合は、`docs/release.md` の手順で、手で直す: 足りない Release を `gh release create` で作る。イメージに問題があれば、版のタグをパッケージの画面で消し、**新しい版**で出し直す(公開したあとの版を、書き換えない)。
- 公開した版に問題が見つかったとき: その版を消さず、修正を入れた次の版を出す。`latest` は、次の安定版で動く。

## 9. セキュリティ

- 起動は、タグの push だけ。`pull_request_target` と、`workflow_dispatch` は使わない。シークレットは `GITHUB_TOKEN` だけ(追加の登録は要らない)。
- `permissions` の既定は `contents: read`。書き込み権限は、第 6 節と第 7 節のジョブにだけ与える。
- 第三者のアクションは、`ci.yml` と同じく、コミットの SHA で固定し、コメントに版を書く。使うもの: `actions/checkout`、`docker/setup-buildx-action`、`docker/login-action`、`docker/build-push-action`、`docker/metadata-action`、`actions/upload-artifact`、`actions/download-artifact`、`actions/attest`、`anchore/sbom-action`、`jdx/mise-action`(`ci.yml` が使っているもの)。SHA は、実装のときに、各リポジトリのタグから、`gh api` で引く(推測で書かない)。
- `concurrency: release`(全タグで 1 つ。キャンセルしない)。タグごとに分けると、別の版の公開が並行して、`latest` を取り合う(実装後のレビューで変更)。
- タグの保護(**あなたの側の作業。おすすめ**): `v*` のタグに ruleset をかけ、作成できる人を絞る。書き込み権限を持つ人が、勝手に公開できないようにする。
- ghcr.io のタグは、上書きできる。だから、本番は digest(`@sha256:…`)か、完全な版(`0.1.0`)で固定することを、文書に書く。`0.1` と `latest` は、動くタグ。
- イメージの中身(非 root、読み取り専用のルート、`cap_drop`、`init`)は、`docker-smoke.sh` が、これまでどおり確かめる。

## 10. 構成と導入

### 10.1 ファイル

| ファイル | 役割 |
|---|---|
| `.github/workflows/release.yml`(新) | 第 3 節〜第 7 節 |
| `.github/workflows/ci.yml` | `workflow_call` を足す。`unit` ジョブに `scripts/test-release-check.sh` を足す |
| `scripts/release-check.sh`(新)、`scripts/test-release-check.sh`(新) | 第 5 節 |
| `build.zig`、`build.zig.zon`、`src/main.zig` | 第 4 節(版を埋め込み、起動ログに出す)。テストを足す |
| `docs/release.md`(新) | 版を上げる PR、タグの打ち方、見るところ、証明の確かめ方、失敗の直し方、パッケージを公開にする作業 |
| `docs/docker.md`、`deploy/docker/compose.example.yml` | 公開イメージの節、compose の例に `image:`(`build:` も残す)、arm64 の「未検証」の更新 |
| `README.md` | 公開イメージの取得の 1 行 |

`Dockerfile` は、変えない。

### 10.2 導入する側(あなたの作業)

- 最初の公開のあと、ghcr.io のパッケージ `zup` の可視性を確認し、「非公開」なら、パッケージの設定で「公開」にする(GitHub の画面操作。ワークフローからはできない)。初回の可視性が、リポジトリから継承されるか、非公開になるかは、ドキュメントで確かめていない。**公開に変えると、元に戻せない可能性がある(これもドキュメントで確かめていない)ので、あなたが確認してから行う**。
- `v*` のタグの保護(第 9 節)。
- 版を上げる PR の作成とマージ、タグの push(公開の判断は、あなたが行う。この仕様の実装では、タグを打たない)。
- 利用者は、`docker pull ghcr.io/onodai145/zup:0.1.0` で取得し、`gh attestation verify` で確かめられる。

## 11. テスト

- 純粋な部分: `scripts/test-release-check.sh`(正しいタグ、形式の誤り、版の不一致、`main` の外のコミット、安定版とプレリリースのタグの一覧、古い版での `latest`)。`ci.yml` の `unit` ジョブで走る。
- 版: `zig build test`(第 4 節)。
- `release.yml` 全体: 本物のタグでしか動かない。最初の公開を、プレリリース `v0.1.0-rc.1` にして、全経路(ビルド、スモーク、push、証明、検証、タグ、Release)を、arm64 の実機を含めて通す。`latest` は動かない。
- ローカル: `actionlint` が使えれば、構文を確かめる(入っていなければ、インストールの許可を先に求める)。`docker-smoke.sh` は、arm64 では、まだ、実機で走らせたことがない(未検証)。
- 公開(タグの push)は、あなたの許可を、毎回取る。

## 12. 検討して採らなかった案

- **QEMU で、1 つのジョブで両方をビルド**: 速いが、arm64 をテストできない(あなたの選択と合わない)。
- **テストなしで、ビルドと公開だけ**: 壊れたイメージが公開される。
- **`main` へのマージごとに `edge` を公開**: 不安定な版が公開され、レジストリと CI の時間が増える。
- **Docker Hub への公開**: アカウントとトークンの登録が要る。ghcr.io で足りる。要望が出てから足す。
- **cosign の署名**: attestation と役割が重なる。要望が出てから足す。
- **タグだけを版の正にする**: `build.zig.zon` の版とずれていく。
- **buildx の provenance と SBOM**: アーキテクチャ別に push してから index にまとめるとき、証明が index に入らない扱いにくさがある。GitHub の attestation に一本化する。

## 13. 未検証とリスク

1. **`build.zig` から `build.zig.zon` の版を読む方法**: 0.17.1 で、未確認(第 4 節。代替案がある)。
2. **ghcr.io のパッケージの初回の可視性**: ドキュメントで確かめていない(第 10.2 節)。
3. **arm64 での `docker-smoke.sh`**: 実機で、まだ走らせていない。テスト用の MySQL(`mysql:latest`。ピン留めなし)と Mailpit(digest 固定)の arm64 版が、動くかは、最初の実行で分かる。動かなければ、イメージの指定を直す。
4. **`imagetools create` で、index にまとめたあとの attestation**(出自の証明と SBOM が、index の digest に付き、`gh attestation verify` が通るか): `v0.1.0-rc.1` で確かめる。SBOM の作成ツールは、計画で決める。
5. **SHA で固定するアクションの SHA**: 実装のときに引く(第 9 節)。
6. **ビルドの再現性**: `apt-get` が、そのときの現在のパッケージを入れるので、同じコミットでも、別の日に作ると、中身が違いうる(ベースイメージは digest で固定)。公開した digest が、その版の、唯一の実体。
7. **孤立した digest**: `image` が push して、`publish` が使わなかったアーキテクチャ別の digest は、レジストリに残る(タグなし)。害はなく、自動では消さない。
8. **公開の取り消し**: 公開した版は、書き換えない。問題があれば、次の版を出す(第 8 節)。
9. **GitHub Actions の仕様の変更**(ランナーの名前、アクションの入出力): SHA で固定しているので、勝手には変わらない。更新は、手で行う(Dependabot は、範囲外)。

## 14. 実装の分け方

1 つの計画で足りる(コード変更は小さく、大半は、ワークフローと、シェルと、文書)。順序: 版の埋め込み(第 4 節)→ `release-check.sh` とテスト → `ci.yml` の変更 → `release.yml` → 文書 → 最初のプレリリース(あなたの許可を取って、タグを打つ。このタスクは、計画の最後に置き、実装の完了とは分ける)。
