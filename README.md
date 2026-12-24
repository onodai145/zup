# zup

[uPste](https://github.com/lwatsondev/uPste)(PHP / Laravel 製のファイルホスト。アーカイブ済み)と互換のアップロードとファイル配信を、Zig で実装したものです。

既存の MySQL のテーブルと、アップロード済みのファイルを、そのまま使います。移行のためのスキーマ変更はありません。

## 状況

**第 1 段階(コア)と、第 2 段階の 2a(ログイン、セッション、アカウントのトップ)、2b(一覧、削除、API キー、設定、FAQ)、2c(管理画面)、2d(メール、登録、パスワードリセット、承認と却下)、第 3 段階の 3a-1(JPEG と PNG の付加情報の除去)、3a-2a(画像ワーカーと閉じ込め)、3a-2b(サムネイルの経路と一覧)が実装済みです。**

| 段階 | 内容 | 状況 |
|---|---|---|
| 1 | `POST /api/upload` とファイル配信(Range、HEAD、閲覧数の加算) | 実装済み |
| 2a | Web UI: ログイン、ログアウト、アカウントのトップ(ブラウザからのアップロード) | 実装済み(`UI_BASE_PATH=/z` の下。旧 PHP と共存) |
| 2b | Web UI: アップロードの一覧と削除、API キーの再発行、設定、bash スクリプトの配布、FAQ | 実装済み(同上) |
| 2c | Web UI: 管理画面(ユーザーの一覧、BAN と解除、削除、ユーザーごとのアップロードの一覧と削除) | 実装済み(同上) |
| 2d | メール(API キーの再発行の通知、パスワードリセット、登録、メール確認、承認と却下) | 実装済み(同上)。登録は honeypot と投稿の最短時間、接続元ごとの回数制限つき。画面を `/` に移す最終の切り替えの手順は `docs/cutover.md` の第 8 節(手順の文書化までで、切り替えの実行は運用者の判断) |
| 3a-1 | JPEG と PNG の EXIF などの付加情報の除去(`STRIP_EXIF`) | 実装済み |
| 3a-2a | 画像ワーカー(隔離したプロセスで、JPEG、PNG、GIF を 128×128 に縮める)と、閉じ込め(seccomp など)、起動時の自己検査(`THUMBNAILS`、`THUMBNAIL_WORKERS`) | 実装済み |
| 3a-2b | サムネイルの経路(`/u/uploads/{番号}/thumbnail`、初めて表示されるときに作る)と、一覧のサムネイル | 実装済み |
| 3b | キャプチャ(reCAPTCHA v2、Cloudflare Turnstile、hCaptcha から選ぶ。登録とパスワードリセットの依頼。`CAPTCHA_PROVIDER` など) | 実装済み |

第 1 段階では、nginx が `/api/upload` と配信だけを zup に振り分け、残りは旧 PHP に渡します(並行運用)。いつでも nginx の振り分けを戻せば、元の状態になります。第 2 段階の画面は、共存の間は `UI_BASE_PATH=/z` の下に置き、最終の切り替えで、画面の入口(`/`、`/login`、`/register`、`/u`、`/a` など)も zup に移せます(手順と戻し方は `docs/cutover.md` の第 8 節)。

## 特徴

- 単一のバイナリ。DB は MariaDB Connector/C(libmariadb)の prepared statement だけで触ります。
- 旧 uPste と同名の環境変数(`DB_*`、`UPLOAD_URL`、`UPLOAD_SLUG_LENGTH` など)で設定します。
- 配信は、`x-accel`、`x-sendfile`、または zup 自身のストリーム配信から選べます。マークアップ、SVG、JS などは `text/plain` に固定します。
- 公開はリバースプロキシ(nginx、Docker では Traefik)の背後に限る前提です。TLS、リクエストの大きさ、遅いクライアント対策はプロキシが受け持ちます。zup は、既定ではループバックでしか待ち受けません(`LISTEN`、`docs/docker.md`)。
- Web UI は、外部のスクリプトや CDN を使いません(Pico CSS を埋め込んでいます)。セッションはメモリ上で、再起動すると全員がログインし直します(`docs/ops.md` の「Web UI」)。

## 必要なもの

- Zig **0.17.1**(`mise install` で、`mise.toml` の版が入ります)
- MariaDB Connector/C(ヘッダ、`libmariadb.so`、認証プラグイン)。Debian / Ubuntu では `libmariadb-dev` と `libmariadb3`。
- libjpeg(libjpeg-turbo)、libpng、giflib(画像ワーカー。Debian / Ubuntu では `libjpeg-dev`、`libpng-dev`、`libgif-dev`)。
- リバースプロキシ(本番。nginx か Traefik)、MariaDB か MySQL(MySQL 8 以降の既定の認証には、`caching_sha2_password` のプラグインが必要)

## ビルドとテスト

```
mise install
zig build --release=safe    # 本番用。引数なしの zig build は Debug になる
zig build test              # 単体テスト(DB 不要)
```

DB 層、HTTP 層、本番バイナリの end-to-end のテストは、`docs/ops.md` の「テスト」を見てください(Docker の MySQL を使います)。CI(GitHub Actions)も同じテストを実行します。

## 運用

- `docs/ops.md`: ビルドの依存、認証プラグイン、設定、DB ユーザー、ファイルの権限
- `docs/cutover.md`: 旧 uPste からの切り替え手順(コア段階と、画面を `/` に移す最終の切り替え)
- `docs/docker.md`: Docker での運用(イメージ、compose の例、Traefik と Cloudflare の前提、未検証の点)
- `docs/release.md`: イメージの公開(版の上げ方、タグの打ち方、取得と検証、失敗したとき)
- `deploy/`: `zup.service`(systemd)、`nginx.conf.example`、`zup.env.example`
- `docs/superpowers/specs/2026-12-18-zup-core-design.md`: 設計(仕様)

## セキュリティ

- **zup を、リバースプロキシなしで、インターネットに直接公開しないでください。** タイムアウトや接続数の上限は、プロキシに任せています。
- 配信ホストは、アプリ本体と別のドメインにすることを推奨します。配信レスポンスには、zup が `X-Content-Type-Options: nosniff` と `Content-Security-Policy: sandbox` を付けます(sandbox は PDF・動画・音声を除く)。

## 未検証の点

次は、まだ確認していません。

- 本番の DB サーバーへの zup の接続と、zup 用ユーザーの権限(版 10.8.3、認証方式、文字セットは本番で確認済み。zup と MariaDB 10.8.3 の接続は手元のサーバーで確認済み)
- 本番の既存のファイル名が、許可する文字に収まること(`docs/cutover.md` の事前確認)
- systemd のサンドボックスを、`User=zup` と実パス(`/usr/local/bin`、`/srv/upste/...`)で動かした確認
- Safari での配信ファイルと画面の表示、画面の CSP(確認したのは Chrome 159 と Firefox 162 です)
- 利用環境の Traefik(Traefik v3.7 の Docker プロバイダで、compose の例の振り分けは手元で確認済み)、Cloudflare の背後、NFS 上の動作(`docs/docker.md`)

## ライセンス

Copyright (C) 2026 onodai145

[GNU Affero General Public License v3.0 のみ](LICENSE)(`AGPL-3.0-only`)。

zup は、uPste(同じく AGPL-3.0)の挙動、API、DB スキーマに基づいて、Zig で一から書いたものです。uPste のコードを訳したものではありません。ただし、クリーンルーム設計ではありません(同じ作業者が、uPste のソースを読んだうえで、仕様と実装を書きました)。エラーメッセージの文言、JSON のキー、nginx の `types` の一覧、`tests/schema.sql` は、互換性のために uPste と同じものを使っています。

zup が uPste の二次的著作物(翻案など)にあたるかどうかは、確定していません。判断が分かれうるため、念のため uPste と同じライセンスにしています。

AGPL は、zup を改変してネットワーク越しに提供する場合にも、改変したソースを利用者へ公開することを求めます(第 13 条)。
