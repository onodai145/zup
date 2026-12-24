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

1. 最新の `main` で、版を上げるコミットを作る。`release/v0.1.0` ブランチができ、`build.zig.zon` の `.version` だけが書き換わる(プレリリースは `0.1.0-rc.1` のように指定する)。push やタグはしない。

   ```sh
   scripts/release.sh 0.1.0
   git push -u origin release/v0.1.0
   gh pr create
   ```

   作業ツリーが綺麗で、`main` が `origin/main` と同じでなければ、何も変えずに止まる。`.version` がすでにその版なら(最初の公開を同じ版で出すときなど)、この手順は要らない。
2. PR をマージし、`main` の、そのコミットに、注釈付きのタグを打って push する。**この push が公開になる**。

   ```sh
   git checkout main && git pull
   git tag -a v0.1.0 -m v0.1.0
   git push origin v0.1.0
   ```

3. GitHub の Actions の `release` を見る。`check` → `tests` → `image (amd64)` と `image (arm64)` → `publish` の順に進む。
4. 終わると、GitHub Release ができ、イメージに版のタグが付く。

**タグは 1 本ずつ push する**。公開は、タグが違っても、1 つずつ順に動く。実行中のほかに待てる実行は 1 本だけで、3 本目を push すると、待っていた実行は取り消される。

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
  - Release がなければ、次の手順で作る。`<digest>` は `docker buildx imagetools inspect ghcr.io/onodai145/zup:0.1.0` の `Digest:`。プレリリースなら `--prerelease`、そのイメージに `latest` が付いていなければ `--latest=false` を足す。

    ```sh
    gh api --method POST repos/onodai145/zup/releases/generate-notes -f tag_name=v0.1.0 --jq .body > notes.md
    echo >> notes.md
    scripts/release-check.sh notes ghcr.io/onodai145/zup 0.1.0 <digest> onodai145/zup >> notes.md
    gh release create v0.1.0 --verify-tag --title v0.1.0 --notes-file notes.md
    ```
  - イメージに問題があれば: 版のタグを、パッケージの画面で消し、**新しい版**で出し直す。公開した版は、書き換えない。
- 公開した版に問題が見つかったとき: その版は消さず、直した次の版を出す。`latest` は、次の安定版で動く。

## 最初の公開のあとに、一度だけ(あなたの作業)

- ghcr.io のパッケージ `zup` が「非公開」になっていないか、パッケージの設定(リポジトリの Packages)で確かめる。非公開なら、取得に認証が要る。「公開」に変えると、元に戻せない可能性がある(未確認)ので、確かめてから変える。

`v*` のタグには、リポジトリの ruleset(`release tags (v*)`)を設定してある。

## 仕組み(要点)

- `check`: タグの形式、`build.zig.zon` との一致、`main` の履歴、版が未公開であること(読めなければ警告だけで、`publish` でもう一度確かめる)を、`scripts/release-check.sh` で確かめる(テストは `scripts/test-release-check.sh`)。
- `tests`: `ci.yml` を、タグのコミットで、そのまま呼ぶ(単体、DB、e2e、スモーク)。
- `image`: アーキテクチャごとに、実機のランナーで、ビルド → `docker-smoke.sh` → digest で push(タグなし)→ push した digest を取得して、もう一度 `docker-smoke.sh`。
- `publish`: 2 つを 1 つの index にまとめ(仮のタグだけ)→ レジストリの既存のタグを見て、付けるタグを決める → SBOM → 出自の証明と SBOM の attestation → `gh attestation verify` → 版のタグを付ける(ここが公開の瞬間)→ GitHub Release。
- 権限: 書き込みは、`image`(`packages`)と `publish`(`packages`、`attestations`、`id-token`、`contents`)だけ。シークレットは、組み込みの `GITHUB_TOKEN` だけ。
- 第三者のアクションは、コミットの SHA で固定している。更新は手で行う(`release.yml` の SHA とコメントの版を、そろえて書き換える)。
