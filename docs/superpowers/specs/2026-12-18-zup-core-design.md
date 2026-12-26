# zup コア段階 設計仕様書

- 日付: 2026-12-18
- 対象: uPste(PHP / Laravel 5.2、アーカイブ済み)の Zig による互換再実装「zup」のうち、第1段階(コア)
- 参照元: `lwatsondev/uPste`(ローカル: `~/repos/github.com/lwatsondev/uPste`)

## 1. 目的

メンテされなくなった uPste を、**既存の DB とアップロード済みファイルをそのまま使い回せる形で**、Zig で置き換える。主な利用者は作者本人だが、サービスはインターネットに公開される。動機の一部は Zig を使うこと自体にある。

成功基準:

1. 既存クライアント(ShareX、curl、`resources/views/account/resources/bash.blade.php` のスクリプト)が、設定の変更なしで `POST /api/upload` を使える。
2. 既存のアップロード済みファイルが、移行作業なしで配信される。
3. DB スキーマを変更しない。旧 PHP に戻すのが nginx の upstream の切り戻しだけで済む。
4. 公開運用に耐える(第10節)。

## 2. スコープ

全機能の移植は1つの仕様書には大きすぎるため、3段階に分ける。各段階で仕様、計画、実装を回す。**本書は第1段階のみを定義する。**

| 段階 | 内容 |
|---|---|
| 1. コア(本書) | 設定、MySQL 層、HTTP の土台、`POST /api/upload`、`GET /{name}` の配信、保存レイアウト互換、ビューカウンタ |
| 2. Web UI | 登録、ログイン、セッション、アカウント画面、管理画面、パスワードリセット、メール、所有者閲覧の除外(2a〜2d に分ける。2a: `2026-12-18-zup-web-ui-2a-design.md`) |
| 3. 付随機能 | サムネイル、EXIF 除去、reCAPTCHA、honeypot |

### 第1段階の非目標

- DB スキーマの変更と、マイグレーションの実行
- 画像処理(サムネイル生成、EXIF 除去)。画像も他のファイルと同様に、受け取ったまま保存する。
- セッション、Web UI、メール送信、reCAPTCHA
- API キーのハッシュ化(複数のシステムが同じ列を読むため、変えるなら別段階で扱う)
- `sessions` / `jobs` / `failed_jobs` / `preferences` / `password_resets` テーブルへのアクセス(`preferences` は、第2段階の 2b で読み書きするようになった: `2026-12-20-zup-web-ui-2b-design.md`)

## 3. 前提と制約

- **Zig 0.17.1**(2026-11-02 リリースの最新安定版。1.0 前なので、版ごとに標準ライブラリ API が壊れる前提で、`build.zig.zon` の `minimum_zig_version` で版を固定する)
- DB は **MySQL**(稼働中の版は、計画書の最初の検証タスクで確認する。第12節)
- DB クライアントは **libmariadb(MariaDB Connector/C)を、`build.zig` の translate-c(`src/db/c.h`)経由で呼ぶ**(0.17.1 に `@cImport` はない)
- Zig 0.17.1 の標準ライブラリは、乱数、時刻、ファイル、ネットワーク、同期を **`std.Io` のインスタンス(`main` が受け取る `init.io`)経由**で提供する。`std.crypto.random`、`std.Thread.Mutex`、`@cImport`、配列の繰り返し演算子 `**` は存在しない。
- nginx の背後で動かす。TLS、サイズ制限、低速攻撃への対策は nginx が担う。
- 日時は **UTC**(現行の `config/app.php` の `timezone` が `UTC`)。書式は `Y-m-d H:i:s`
- 設定は現行と**同名の環境変数**で受け取る(第5節)。

## 4. 全体構成

```
client ──TLS──> nginx ──127.0.0.1 / UNIX socket──> zup (単一バイナリ) ──> MySQL
                  │                                      │
                  └── internal /uploads (x-accel) <──────┴── storage/app/uploads
```

- 並行処理は `std.Io`(`init.io` の既定は `std.Io.Threaded`)の **`Io.Group.concurrent` で、接続ごとに1タスク(スレッド)**。`libmariadb` が同期 API のため、ブロッキング IO のまま使う。MySQL 接続は小さなプール(既定8、`Io.Semaphore` と `Io.Mutex`)から借りる。
- リクエストごとに arena アロケータを使う。
- モジュール構成:

```
build.zig / build.zig.zon / mise.toml
src/
  main.zig            起動(設定、DB 接続、待ち受け)
  config.zig          環境変数 / .env の解析
  server.zig          accept ループ、ルーティング、リクエスト → ハンドラ → レスポンス
  upload.zig          POST /api/upload(DB はダックタイピングで差し替え可能)
  download.zig        GET /{name}(名前検証、ban、送出方式、Content-Type、Range)
  multipart.zig       ストリーミング multipart パーサ
  storage.zig         一時ファイルへのストリーム書き込み、配置、掃除
  storage_path.zig    uploads/<md5>/<md5>/<name> の導出
  names.zig slug.zig format.zig disposition.zig json.zig clock.zig debounce.zig model.zig
  db/mysql.zig        libmariadb ラッパー(prepared statement、接続プール、再接続)
  db/c.h              translate-c の入力
  fake_db.zig         テスト用のメモリ上の DB
  dev_main.zig        偽 DB で起動する開発用サーバー
  all_tests.zig db_tests.zig
tests/schema.sql      使い捨て MySQL 用のスキーマ(既存マイグレーションから)
scripts/              test-db.sh smoke.sh e2e.sh lib.sh
deploy/               nginx.conf.example, zup.service, zup.env.example
docs/                 ops.md, cutover.md, superpowers/(specs, plans)
```

- **HTTP 層の方針(2026-12-18 検証済み)**: Zig 0.17.1 の `std.http.Server` を `std.Io.net` の上でそのまま使う。ヘッダの上限は読み取りバッファ(16 KiB)で決まり、超えると接続を閉じる。ボディは `Content-Length` の事前チェックと `Reader.limited` で `PER_UPLOAD_LIMIT` + 64 KiB に制限する。**アプリ側には読み取りタイムアウトがない**ので、低速なクライアントは nginx(`proxy_request_buffering on`、`client_header_timeout`、`client_body_timeout`)で吸収する前提とする(`deploy/nginx.conf.example`)。 **2026-12-26 改訂: HTTP サーバーは dusty に置き換えた(`2026-12-26-zup-web-framework-design.md`)。上の `std.http.Server` の記述は、当時のもの。**
- 画像処理は第3段階で追加する。その際に別プロセスへ切り離せるよう、最初から独立したモジュールにする。

## 5. 設定

現行 `.env.example` と同名の環境変数を使う。`.env` ファイルがあれば読む(環境変数が優先)。

第1段階で使うもの:

| 変数 | 意味 | 既定 |
|---|---|---|
| `DB_CONNECTION` | `mysql` のみ受け付ける。それ以外は起動時エラー | — |
| `DB_HOST` / `DB_PORT` / `DB_DATABASE` / `DB_USERNAME` / `DB_PASSWORD` | 接続情報 | `DB_PORT` は 3306 |
| `UPLOAD_URL` | 配信 URL。**ホスト部分が配信ルートの条件になる**(第7節) | `https://a.example.com` |
| `UPLOAD_SLUG_LENGTH` | slug の初期長 | 3 |
| `PER_UPLOAD_LIMIT` | 1ファイルの上限(MB × 1,000,000 バイト) | 20 |
| `USER_STORAGE_QUOTA` | ユーザーごとの容量上限(MB × 1,000,000 バイト)。0 は無制限 | 0 |
| `REQUIRE_USER_APPROVAL` | `enabled` でないユーザーを拒否する | true |
| `REQUIRE_EMAIL_VERIFICATION` | `confirmed` でないユーザーを拒否する | false |
| `SENDFILE_METHOD` | `x-accel` / `x-sendfile` / `null` | null |
| `STORAGE_PATH` | `storage/app` の絶対パス(zup で追加) | — |
| `LISTEN` | 待ち受け先(zup で追加)。IP リテラル(`127.0.0.1`、`[::1]`、`0.0.0.0`、`[::]` など)か `localhost` と、ポート。ループバック以外では、起動時に警告を出す。UNIX ソケットは実装していない | `127.0.0.1:8080` |
| `TRUSTED_PROXIES` | 転送ヘッダ(`X-Forwarded-Proto`、`CLIENT_IP_HEADER`)を信じる接続元。CIDR のカンマ区切り(zup で追加。Docker 仕様 4.2) | `127.0.0.0/8,::1` |
| `CLIENT_IP_HEADER` | 信頼する接続元からの、クライアント IP を渡すヘッダ名(zup で追加) | `X-Forwarded-For` |

zup で追加する4つ(`STORAGE_PATH`、`LISTEN`、`TRUSTED_PROXIES`、`CLIENT_IP_HEADER`)以外は現行と同じ意味にする。それ以外の現行変数は第1段階では読まず、存在しても無視する。

## 6. DB 互換

- **スキーマは一切変更しない。** zup はマイグレーションを実行しない。スキーマの所有者は既存の Laravel マイグレーションとする。
- 触るのは `users`(読み取りのみ)と `uploads`(読み書き)。使う列:
  - `users`: `id`, `apikey`, `admin`, `enabled`, `banned`, `confirmed`
  - `uploads`: `id`, `user_id`, `hash`, `name`(unique), `size`, `original_name`, `original_hash`, `views`, `created_at`, `updated_at`
- zup 用に**別の MySQL ユーザー**を作り、`users` への `SELECT`、`uploads` への `SELECT, INSERT, UPDATE, DELETE` だけを与える。
- SQL は**すべて prepared statement**(`mysql_stmt_*`)。文字列連結で SQL を組み立てない。
- `created_at` / `updated_at` は UTC の `Y-m-d H:i:s` で書く。

## 7. エンドポイント

### 7.1 ホストによるルーティング

現行の `Route::group(['domain' => parse_url(UPLOAD_URL)['host']])` を再現する。

- `GET /{name}` は、`Host` が `UPLOAD_URL` のホストと一致するときに配信ルートとして扱う。
- `UPLOAD_URL` のホストがアプリ本体のホストと同じ場合は、**単一ドメイン**で動く。別の場合は2ドメインで動く。zup が行う判定は、この Host の比較だけである。
- 新規の slug は必ず拡張子を含む(拡張子がなければ `txt`)ので、`login` や `register` などのアプリのパスと衝突しない。

### 7.2 `POST /api/upload`

**リクエスト**: `multipart/form-data`。`key`(API キー。クエリ文字列でも受け付けて現行と互換にする)と `file`。

**認証**(現行 `ApiAuthenticate` と同じ順序。メッセージは lang ではなくコード文字列):

| 条件 | HTTP | ボディ |
|---|---|---|
| `key` なし | 401 | `["missing_api_key"]` |
| `key` に対応するユーザーなし | 401 | `["invalid_api_key"]` |
| `REQUIRE_EMAIL_VERIFICATION` かつ `confirmed` でない | 401 | `["email_not_confirmed"]` |
| `REQUIRE_USER_APPROVAL` かつ `enabled` でない | 401 | `["account_not_approved"]` |
| `banned` | 401 | `["user_banned"]` |

**アップロード処理**(現行 `Api\UploadController::post` と同じ順序):

| 条件 | HTTP | メッセージ(`resources/lang/en/messages.php`) |
|---|---|---|
| `file` パートがない | 400 | `upload_file_not_found`: "You didn't supply a file to upload." |
| 有効なアップロードでない | 400 | `invalid_file_upload`: "The file you're trying to upload isn't a valid form upload." |
| サイズ ≥ `PER_UPLOAD_LIMIT` | 413 | `upload_too_large`: "This file exceeds the max upload size of :limit." |
| クォータ超過(下記) | 403 | `upload_quota_reached`: "You have reached the per-user storage quota of :limit." |

- エラーボディは、1要素の JSON 配列(例 `["You didn't supply a file to upload."]`)。
- `:limit` は現行の `formatBytes`(1000 進、小数点以下2桁で丸め、単位は B / KB / MB / GB / TB。例 `20 MB`)で整形する。
- **現行コードの不整合**: PHP のコントローラは `messages.reached_upload_limit` を参照しているが、lang に定義されているキーは `upload_quota_reached` である。そのため現行は、キー文字列そのもの(`messages.reached_upload_limit`)をボディに返している。**zup は定義済みの文言(`upload_quota_reached`)を返す。** これは意図的な差分である。
- クォータ判定: `USER_STORAGE_QUOTA > 0` かつユーザーが特権でない(`admin` または `id = 1` でない)とき、`SUM(size) + 今回のサイズ >= USER_STORAGE_QUOTA` なら拒否する。`SUM(size)` はキャッシュせず、リクエストごとに DB から取る。同時に送られたアップロードが上限を超えないように、行を記録した後にも `SUM(size)`(今回の行を含む)を取り直し、上限以上なら行を消して拒否する。上限の近くで同時に送ると、両方とも拒否されることがある。
- サイズの比較は、現行と同じ `>=` を使う(境界値の挙動を変えない)。

**成功時**:

1. 受信ボディを、保存先と同じファイルシステムの一時ファイルへストリームしながら、sha1(`original_hash`)を計算する。
2. 同一ユーザーに同じ `original_hash` の行があれば、その行の URL を返す。`original_name` が異なる場合のみ `original_name` と `updated_at` を更新する。ステータスは新規作成と同じ 201 で、一時ファイルは削除する。
3. 新規の場合は slug を生成し(第9節)、**先に `uploads` へ INSERT して名前を確保する**(unique 制約違反なら slug を1文字伸ばして再試行)。そのあと一時ファイルを最終パスへ `rename` し、`rename` が失敗したら行を削除する。(先に `rename` すると、名前が衝突したときに他のユーザーのファイルを上書きしてしまう。)`hash` は保存後ファイルの sha1、`size` は保存後のバイト数(第1段階では再エンコードしないので `original_hash` と同じ値)。
4. 201 で次の JSON を返す(スラッシュはエスケープしない)。

multipart の補足(2026-12-18 追記):

- `key` と `file` は**順序を問わない**。`file` が先に来たときは、認証の前に一時ファイルへ書く(`PER_UPLOAD_LIMIT` で上限があり、認証に失敗したら削除する)。判定の順序は、常に認証がファイルの判定より先。
- `Content-Length` が `PER_UPLOAD_LIMIT` + 64 KiB を超えるリクエストは、ボディを読まずに 413 を返して接続を閉じる。
- ファイル名は、Symfony と同様にディレクトリ部分を除く。**有効な UTF-8 で 255 文字以内**でなければ 400(`invalid_file_upload` の文言)。列に入れられない値を、500 にしないため。**旧 uPste の本番テーブルは `utf8`(3バイト)/ `utf8_bin` の可能性が高い**(Laravel 5.2 の `config/database.php`)ので、BMP 外の文字(絵文字など)は U+FFFD に置き換えて保存する(文字数は変わらない)。
- `name` が `file` で `filename` を持たないパートは、ファイルとして扱わない。
- 起動時に、`STORAGE_PATH/tmp/` の1時間より古いファイルを削除する。

```json
{"url": "<UPLOAD_URL の末尾スラッシュ正規化後><name>", "delete_url": "<scheme>://<アプリのホスト>/u/uploads/<name>/delete"}
```

- `delete_url` は、第1段階では**エンドポイントを提供しない**。旧 PHP の `/u/uploads/{name}/delete` が処理するため、並行運用中は nginx が `/u/` を PHP へ振る(第11節)。URL の生成に使う scheme は、信頼する接続元(`TRUSTED_PROXIES`)からの `X-Forwarded-Proto` だけから取り、ホストは `Host` ヘッダから取る。

### 7.3 `GET /{name}`(配信ホストのみ)

現行 `DownloadController::get` の順序を維持する。

1. `name` を検証する(第9節)。不正なら、ファイルシステムに触れずに 404。
2. `uploads` を `name` で引く。行がなければ 404。
3. ファイル(第8節のパス)が存在しなければ 404。
4. 所有ユーザーが `banned` なら 404。
5. ビューカウンタ(7.4)。
6. ファイルを送る(7.5)。

### 7.4 ビューカウンタ

- 現行は `cached_view:<IP>:<name>` を60秒キャッシュして、`uploads.views` を `UPDATE ... SET views = views + 1` で増やしている(**Laravel 5.2 の `Cache::put` の第3引数は分なので、実際の窓は60分**。仕様の初版は60秒と誤読していた)。zup は同じ意味を、プロセス内のメモリ(`std.Io.Mutex` 付きのハッシュマップ、60分の TTL、エントリ数に上限あり、掃除は窓ごとに1回)で実現する。再起動でデバウンスの状態が消えることは許容する。
- クライアント IP は、Docker 仕様 4.2 の規則で決める。接続元が `TRUSTED_PROXIES` にないときは接続元のアドレス。あるときは `CLIENT_IP_HEADER` の値(`X-Forwarded-For` なら、右から見て信頼リストにない最初の要素。先頭要素は、クライアントが送った値が残るので使わない)。ヘッダがない、または不正なら接続元。
- **挙動の差**: 現行は「ログイン中の所有者の閲覧は数えない」が、第1段階にはセッションがないので、所有者の閲覧も数える。この処理は第2段階で入る。

### 7.5 ファイルの送出

`SENDFILE_METHOD` に従う。

| 値 | 動作 |
|---|---|
| `x-accel` | `X-Accel-Redirect: /uploads/<md5>/<md5>/<name>` を返す。`Content-Type` は、`text/plain` に固定する種類(マークアップ、SVG、JS など)のときだけ付け、それ以外は nginx の `types` に任せる(nginx がバックエンドの `Content-Type` を採用するかは未検証)。 |
| `x-sendfile` | `X-Sendfile: <絶対パス>` を返す。`Content-Type` の扱いは `x-accel` と同じ。 |
| `null` | zup 自身がストリーム配信する。`Content-Type` は拡張子の小さな表から決め、不明なら `application/octet-stream`、HTML・SVG・JS など実行され得る種類は `text/plain` に固定する。単一の `Range` に対応する(動画のシークのため)。 |

いずれの場合も付けるヘッダ:

- `Content-Disposition: inline; filename="<original_name>"`。ファイル名から `"`、`\`、CR、LF、制御文字を除去する(ヘッダインジェクション対策)。
- `X-Content-Type-Options: nosniff`

## 8. 保存レイアウト(既存ファイルとの互換)

現行 `Upload::getDir()` / `getPath()` と同じ規則を再現する。`storage/app` を `STORAGE_PATH` とする。

```
<STORAGE_PATH>/uploads/<md5(user_id の10進文字列)>/<md5(name の先頭1文字(UTF-8))>/<name>
```

- 先頭1文字は UTF-8 のコードポイント単位。新規の slug は ASCII だが、既存の行に対しても現行と同じ結果になるようにする。
- `md5` は互換性のためだけに使う(セキュリティ用途ではない)。
- 第1段階ではサムネイル(`thumbnails/` 以下の同構造のパス)を作らない。既存のサムネイルは触らない。
- ファイルの削除は第2段階で入る。第1段階では、INSERT 失敗時の自分が作ったファイルの後始末だけを行う。

## 9. slug と拡張子

- slug は `[A-Za-z0-9]` の 62 文字から `std.Io` の `random`(`init.io`)で生成し、`name = <slug>.<ext>` とする。
- 長さは `UPLOAD_SLUG_LENGTH` から始め、衝突するたびに 1 ずつ伸ばして再試行する。現行は「存在確認してから INSERT」で競合に弱いので、**`uploads.name` の unique 制約違反を検知して再試行**する形にする。
- 拡張子は、クライアントのファイル名の拡張子を使う。**`[A-Za-z0-9]` のみ、長さ 1〜10 の許可リスト**で検証し、通らなければ破棄して `txt` にする(現行は空のときのみ MIME から推測するが、zup は第1段階では推測せず `txt` にする。MIME 推測は第3段階で検討する)。大文字小文字や `jpeg` などの表記は、現行と同じくクライアントの値のまま保存する(`jpeg` から `jpg` への正規化は、現行では MIME から推測した場合にしか行われないので、第1段階では行わない)。
- `name` は DB とファイルパスに入るので、配信時(7.3)にも `[A-Za-z0-9.]` のみ、長さ上限つきで検証し、`/`、`..`、NUL などを含むものはファイルシステムに触れる前に 404 にする。

## 10. セキュリティ

1. **信頼境界は、リバースプロキシとアプリの間**。zup の既定の待ち受け先はループバックで、ループバック以外で待ち受けるときは、起動時に警告を出す。転送ヘッダ(`X-Forwarded-Proto`、`CLIENT_IP_HEADER`)は、接続元が `TRUSTED_PROXIES` にあるときだけ信じる。
2. 多層防御として、アプリ側にも**ヘッダ上限(読み取りバッファ 16 KiB)とボディ上限(`PER_UPLOAD_LIMIT` + 64 KiB)**を持つ。**読み取りタイムアウトと同時接続数の上限はアプリ側に実装しない**(`std.http.Server` にタイムアウトの仕組みがなく、接続ごとのタスクを数える仕組みもまだ作っていない)。これらは nginx(`client_header_timeout`、`client_body_timeout`、`proxy_request_buffering on`、`limit_conn`)が担う。**アップロードへの応答は常に接続を閉じる**(multipart パーサが本文の末尾を読み切らないので、接続を再利用すると、未読の本文が次のリクエストとして解釈される)。zup をリバースプロキシなしでインターネットに公開してはならない(ループバック以外で待ち受けると起動時に警告するのはこのため)。
3. **multipart パーサ**は、パート数、ヘッダ長、`file` パートは先頭のみ、という上限をかける。ボディはメモリに載せず、一時ファイルへストリームする。失敗時は一時ファイルを必ず削除する。
4. **SQL は prepared statement のみ**(第6節)。
5. **ビルドは本番も `ReleaseSafe`**(境界チェックと整数オーバーフロー検出を残す)。`zig build` だけでは Debug になるので、`zig build --release=safe` を使う。`ReleaseFast` は使わない。テストでは leak 検出つきのアロケータを使う。
6. **ログ**には API キーとクエリ文字列を出さない。DB のパスワードは環境変数から読み、ログに出さない。
7. **配信ドメインの隔離**:
   - 配信ホストをアプリ本体と別にする2ドメイン構成を**推奨の既定**とし、`deploy/nginx.conf.example` もこの構成で書く。理由は、アップロードされたコンテンツがアプリ本体と同じオリジンで動くことを避けるため。
   - 単一ドメインも許可する(第7.1節)。そのため、**ドメイン構成に関係なく常に**、配信レスポンスに `X-Content-Type-Options: nosniff` を付け、セッション Cookie(第2段階)は `HttpOnly` と `SameSite` を付ける。
   - 配信レスポンスには `Content-Security-Policy: sandbox` も付ける。zup 自身が付ける(2a 仕様 第18節。`X-Accel-Redirect` を使う構成では、nginx が応答を作るので nginx が付ける)。ただし PDF・動画・音声は除く(Chrome 159 では、除外しなくても PDF と動画は表示・再生できた。Firefox、Safari、古い Chrome は未検証のため、除外は保険として残す)。除外は nginx の `map $sent_http_content_type` で行い、`X-Accel-Redirect` の後でも効くことを nginx 1.30.9 で確認した(`deploy/nginx.conf.example`)。
8. 成果物として、`deploy/nginx.conf.example`(`limit_req` による `/api` のブルートフォース対策、`client_max_body_size`、`internal` の `/uploads` を含む)と、`deploy/zup.service`(`NoNewPrivileges`、`ProtectSystem=strict`、`PrivateTmp`、書き込み許可は storage のみ、`Restart=always`)を用意する。
9. 画像などの信頼できない入力をパースする C ライブラリは、第3段階で導入するときに、プロセス分離を含めて別途設計する。第1段階には含まれない。

## 11. エラー処理、テスト、切り替え

### エラー処理

- ハンドラは Zig の error union でエラーを返す。HTTP ステータスと互換 JSON への対応づけは `server.zig` の `isMalformedBody`(400)と `isDbUnavailable`(503)、それ以外は 500 の1か所で行う(`errors.zig` は作らない)。
- 想定外の内部エラーは、汎用の 500 JSON を返し、詳細はログにだけ残す。
- DB の接続断は、そのリクエスト内で1回だけ再接続を試み、失敗したら 503 にする(**2026-12-18 検証済み**: `scripts/e2e.sh` が DB コンテナを止めて 503、再開後の 201 を確認する)。
- Zig では panic がプロセス全体を落とすので、入力に依存する経路で `unreachable` を使わない。`Restart=always` と組み合わせる。

### テスト(TDD で進める)

- **単体テスト**(`zig test`): slug 生成、保存パス導出、拡張子の許可リスト、`name` の検証、multipart パーサ(壊れた入力を含む)、`Content-Disposition` のサニタイズ、設定の解析、ビューのデバウンス、`formatBytes`
- **互換性テスト**: 保存パス導出は、PHP の実装と同じ入力から得た期待値(`md5(user_id)` など)を固定して照合する。
- **結合テスト**: 使い捨ての MySQL コンテナに、既存マイグレーションと同じスキーマを入れ、zup を起動して HTTP で API の契約(成功時とエラー時の JSON、ステータス)を検証する。スキーマ SQL は既存マイグレーションから起こすので、Laravel 側とずれるリスクがある。対策は計画書で決める。

### 切り替えと戻し

- **並行運用**: nginx で `POST /api/upload` と配信ホストの `GET /{name}` を zup へ、それ以外(`/u/`、`/a/`、`/login` など)を旧 PHP へ振る。DB とストレージは共有する。
- **ファイルの権限**: zup、旧 PHP、nginx が同じファイルに触れるので、共有グループと `UMask=0007` が必要(`docs/ops.md`)。
- **既存データの名前の監査**: 許可リスト(第9節)に収まらない既存の行は 404 になる。切り替え前に監査クエリで確認する(`docs/cutover.md`)。
- **既知の問題**: 旧 PHP は `uploads_total_size`、`uploads_size:{id}`、`uploads_count:{id}` を `Cache::rememberForever` で保持し、zup はこれを無効化しない。並行運用中、旧 PHP の画面の集計値が古くなる。対策として、並行運用の間は旧 PHP の `CACHE_DRIVER` を `array` にし、キャッシュを永続させない。
- **戻し**: スキーマを変えないので、nginx の振り分けを旧 PHP のみに戻すだけでよい。zup が作った行とファイルは、旧 PHP がそのまま読める。

## 12. 計画書の最初に行う検証タスク

仕様の前提に関わるため、実装より先に確認し、結果をこの仕様書へ反映する。いずれも、結果に応じた決定を下記のとおり決めてある。

1. **稼働中の MySQL の版と認証方式**: **2026-12-18 検証済み**: libmariadb 3.4 系と `mysql:latest`(26.7.0)で、`caching_sha2_password` による接続と全クエリが動いた。実行環境に**クライアントプラグインのディレクトリが必要**(`docs/ops.md`)。本番は MariaDB 10.8.3、`mysql_native_password`(Docker 仕様 第1節)で、手元の 10.8.3 との接続は確認済み(2026-12-20)。接続できない認証プラグインの場合は、DB ユーザーの認証方式を変えるか、接続ライブラリを変える。
2. **`std.http.Server` の適合**: **2026-12-18 検証済み**(第4節)。アプリ側のタイムアウトがないことだけが残る制約で、nginx に任せる。
3. **CSP `sandbox` の影響**: **2026-12-18 採用**(PDF・動画・音声を除く)。nginx で、`.xhtml` などは `sandbox`、PDF・動画・音声は付かないことを確認した。**ブラウザでの表示を Chrome 159 で確認した**(2026-12-18): `.html` `.xhtml` `.svg` はスクリプトが実行されずテキスト表示、`.png` は `sandbox` 付きで表示、`.pdf` `.mp4` `.mp3` は表示・再生できた(PDF と動画に `sandbox` を付けても同じ)。Firefox と Safari は未検証。
4. **bcrypt の `$2y$`**(**解決済み**: 2a 仕様の第7節。`$2y$` は `$2b$` に読み替えて検証し、72 バイトで切り詰め、書き込みは `$2y$`。PHP 8.5.13 と双方向に確認した)。元の記述: Zig 0.17.1 の `std.crypto.pwhash.bcrypt` の `strVerify` が `$2y$` を受け付けるかを、標準ライブラリのソースで確認する。公式の一次情報はまだ見つかっていない。サードパーティの記事は、`$2y$` を受け付けない場合に接頭辞を `$2b$` へ読み替えれば同じハッシュが得られるとしている。受け付けない場合はこの読み替えを採用し、PHP が生成した実際のハッシュをテストベクタにする。
