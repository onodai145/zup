# zup

[![ci](https://github.com/onodai145/zup/actions/workflows/ci.yml/badge.svg)](https://github.com/onodai145/zup/actions/workflows/ci.yml)

[uPste](https://github.com/lwatsondev/uPste)(PHP / Laravel 製のファイルホスト。アーカイブ済み)と互換のアップロードとファイル配信を、Zig で実装したものです。

既存の MySQL のテーブルと、アップロード済みのファイルを、そのまま使います。移行のためのスキーマ変更はありません。

## 機能

- **アップロードと配信**: uPste 互換の `POST /api/upload`。配信は Range と HEAD に対応し、閲覧数を数えます。
- **Web UI**: ログイン、ブラウザからのアップロード、一覧と検索と削除、アップロードのカレンダー表示、API キーの再発行、設定、bash スクリプトの配布、FAQ。
- **管理画面**: ユーザーの一覧、BAN と解除、削除、ユーザーごとのアップロードの管理。
- **登録とメール**: 登録、メール確認、パスワードリセット、承認と却下。登録には honeypot、投稿の最短時間、接続元ごとの回数制限があります。
- **キャプチャ**(任意): reCAPTCHA v2、Cloudflare Turnstile、hCaptcha から選びます。
- **画像**: JPEG と PNG の EXIF などの付加情報の除去。一覧のサムネイルは、seccomp などで閉じ込めた別プロセスで作ります。

## 特徴

- 単一のバイナリ。DB は MariaDB Connector/C(libmariadb)の prepared statement だけで触ります。
- 旧 uPste と同名の環境変数(`DB_*`、`UPLOAD_URL`、`UPLOAD_SLUG_LENGTH` など)で設定します。
- 配信は、`x-accel`、`x-sendfile`、または zup 自身のストリーム配信から選べます。マークアップ、SVG、JS などは `text/plain` に固定します。
- 公開はリバースプロキシ(nginx、Docker では Traefik)の背後に限る前提です。TLS はプロキシが受け持ちます。遅いクライアントへのタイムアウト、同時接続数の上限、アップロードの回数制限は、zup 自身も持ちます(`docs/ops.md` の「接続の守り」)。zup は、既定ではループバックでしか待ち受けません(`LISTEN`、`docs/docker.md`)。
- Web UI は、外部のスクリプトや CDN を使いません(Pico CSS を埋め込んでいます。キャプチャを有効にした場合だけ、登録とパスワードリセットの依頼のページが提供元のスクリプトを読み込みます)。セッションはメモリ上で、再起動すると全員がログインし直します(`docs/ops.md` の「Web UI」)。

## 旧 uPste からの切り替え

画面、管理画面、API、ファイル配信のすべてを、同じホストで一度に zup に切り替えます。スキーマと保存先は変えないので、振り分けを戻せば旧 PHP に戻れます。手順は `docs/cutover.md` にあります。

## Docker で使う

旧 uPste の DB と保存先がある前提です。compose の例は、Traefik と NFS を使い、ホスト全体を zup に向ける構成なので、**起動の前に自分の環境に合わせて編集してください**。

```sh
cp deploy/docker/zup.env.example deploy/docker/zup.env   # DB と URL などを編集する。git には入れない
# deploy/docker/compose.example.yml の、ドメイン、UID:GID、NFS、Traefik の値を編集する
docker compose -f deploy/docker/compose.example.yml up -d --build
```

ビルドせずに公開イメージを使う場合は、compose の `build:` を消して `image: ghcr.io/onodai145/zup:<版>` を指定します。版の一覧は [Releases](https://github.com/onodai145/zup/releases) にあります。取得に認証は要りません。本番は、完全な版(`0.1.0`)か digest で固定してください。

zup 用の DB ユーザーの権限は `docs/ops.md`、イメージと構成の詳細は `docs/docker.md` を見てください。

## ソースからビルドする

必要なもの:

- Zig **0.17.1**(`mise install` で、`mise.toml` の版が入ります)
- MariaDB Connector/C(ヘッダ、`libmariadb.so`、認証プラグイン)。Debian / Ubuntu では `libmariadb-dev` と `libmariadb3`。
- libcurl(メールの送信とキャプチャの検証。使わなくてもビルドと実行に要ります)。Debian / Ubuntu では `libcurl4-openssl-dev` と `libcurl4`。
- libjpeg(libjpeg-turbo)、libpng、giflib(画像ワーカー。Debian / Ubuntu では `libjpeg-dev`、`libpng-dev`、`libgif-dev`)。
- Zig のパッケージ [dusty](https://github.com/lalinsky/dusty) v0.6.0(HTTP サーバー)。初回の `zig build` が取得し、`build.zig.zon` のハッシュで検証します(取得にはネットワークが要ります)。MIT の著作権表示は `THIRD_PARTY_LICENSES` にあります。
- Zig のパッケージ [zt](https://github.com/lalinsky/zt) v0.2.1(画面のテンプレート)。`zig build` が `src/web/views/*.zt` から `.zig` を作ります。取得と検証、著作権表示は dusty と同じです。
- 本番では、リバースプロキシ(nginx か Traefik)と、MariaDB か MySQL(MySQL 8 以降の既定の認証には、`caching_sha2_password` のプラグインが必要)

```sh
mise install
zig build --release=safe    # 本番用。引数なしの zig build は Debug になる
zig build test              # 単体テスト(DB 不要)
```

Debian と Ubuntu では、ヘッダの場所の指定が要ります(`docs/ops.md`)。DB 層、HTTP 層、本番バイナリの end-to-end のテストは、`docs/ops.md` の「テスト」を見てください(Docker の MySQL を使います)。CI(GitHub Actions)も同じテストを実行します。

## ドキュメント

- `docs/ops.md`: ビルドの依存、認証プラグイン、設定、DB ユーザー、ファイルの権限
- `docs/cutover.md`: 旧 uPste からの切り替え手順(事前確認、切り替え、確認、戻し方)
- `docs/docker.md`: Docker での運用(イメージ、compose の例、Traefik と Cloudflare の前提、未検証の点)
- `docs/release.md`: イメージの公開(版の上げ方、タグの打ち方、取得と検証、失敗したとき)
- `deploy/`: `zup.service`(systemd)、`nginx.conf.example`、`zup.env.example`
- `docs/superpowers/specs/`: 段階ごとの設計(仕様)

## セキュリティ

- **zup を、リバースプロキシなしで、インターネットに直接公開しないでください。** zup は HTTPS を終端しません。
- 配信ホストは、アプリ本体と別のドメインにすることを推奨します。配信レスポンスには、zup が `X-Content-Type-Options: nosniff` と `Content-Security-Policy: sandbox` を付けます(sandbox は PDF・動画・音声を除く)。

## 未検証の点

次は、まだ確認していません。

- 本番の DB サーバーへの zup の接続と、zup 用ユーザーの権限(版 10.8.3、認証方式、文字セットは本番で確認済み。zup と MariaDB 10.8.3 の接続は手元のサーバーで確認済み)
- 本番の既存のファイル名が、許可する文字に収まること(`docs/cutover.md` の事前確認)
- systemd のサンドボックスを、`User=zup` と実パス(`/usr/local/bin`、`/srv/upste/...`)で動かした確認
- arm64 の実機での運用(公開イメージは、CI の arm64 ランナーでスモークテストを通しています。長時間の運用と、利用環境の機器では未確認です)
- Safari での配信ファイルと画面の表示、画面の CSP(確認したのは Chrome 159 と Firefox 162 です)
- 利用環境の Traefik(Traefik v3.7 の Docker プロバイダで、compose の例の振り分けは手元で確認済み)、Cloudflare の背後、NFS 上の動作(`docs/docker.md`)

## ライセンス

Copyright (C) 2026 onodai145

[GNU Affero General Public License v3.0 のみ](LICENSE)(`AGPL-3.0-only`)。

zup は、uPste(同じく AGPL-3.0)の挙動、API、DB スキーマに基づいて、Zig で一から書いたものです。uPste のコードを訳したものではありません。ただし、クリーンルーム設計ではありません(同じ作業者が、uPste のソースを読んだうえで、仕様と実装を書きました)。エラーメッセージの文言、JSON のキー、nginx の `types` の一覧、`tests/schema.sql` は、互換性のために uPste と同じものを使っています。

zup が uPste の二次的著作物(翻案など)にあたるかどうかは、確定していません。判断が分かれうるため、念のため uPste と同じライセンスにしています。

AGPL は、zup を改変してネットワーク越しに提供する場合にも、改変したソースを利用者へ公開することを求めます(第 13 条)。
