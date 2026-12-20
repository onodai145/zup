# zup 第2b段階(アップロードの一覧と削除、API キー、設定、リソース、FAQ)設計仕様書

- 日付: 2026-12-20
- 対象: 第2段階(Web UI)のうち 2b。
- 親の仕様: `2026-12-18-zup-web-ui-2a-design.md`(2a 仕様)、`2026-12-18-zup-core-design.md`(コア仕様)。この文書は、コア仕様の「`preferences` テーブルへアクセスしない」と、2a 仕様の DB の権限を**拡張**する。
- 状態: 承認済み(実装計画: `docs/superpowers/plans/2026-12-20-zup-web-ui-2b.md`)

## 1. 目的と範囲

旧 PHP に残っている利用者向けの画面を zup に移し、最終的に PHP を止められるようにする。成功の条件は、**メールと管理画面を除いて、旧 uPste の `/u/…` でできたことが zup でできる**こと。

### 範囲

アップロードの一覧、削除(1件と全件)、API キーの再発行と API の説明、設定(タイムゾーン、1ページの件数)、リソース(設定例と bash スクリプト)、FAQ。

### 含めないもの

- API キー再発行の通知メール(2d)
- 管理者が他人のファイルを一覧・削除する操作(2c。旧 uPste は、管理者なら他人の削除 URL も使えた)
- サムネイルの生成、EXIF の除去(第3段階)
- ログイン後に元のページへ戻る動作(`next`)。未ログインで削除の URL を開いた場合は、ログインしてから開き直す
- `delete_url` の変更(第5節)
- DB スキーマの変更

## 2. 決定事項

| 項目 | 決定 | 理由 |
|---|---|---|
| 一覧の画像 | **元の画像を小さく表示**し、`loading="lazy"` で遅延読み込み。PHP のサムネイルは使わない | 画像を解析するコードと配信経路を増やさない。代わりに、大きい画像は転送量が多い |
| 日時の表示 | **zup がタイムゾーンを変換**する(コンテナの `tzdata`) | 旧 uPste と同じくサーバー側で表示が完成し、JavaScript が要らない |
| `delete_url` | **変えない**(`<scheme>://<Host>/u/uploads/<名前>/delete`) | 共存の間は PHP、切り替え後は zup が同じパスで受けるので、保存済みの URL がすべて使える |
| 削除の方式 | **POST だけ**。GET は確認画面 | 旧 uPste は `GET` で削除し、CSRF で他人のファイルを消させることができた |
| 完了メッセージ | リダイレクト先の URL の**固定コード**(`?done=…`) | セッションの仕組みを変えない。コードは許可リストで、入力値は表示しない |
| ファイルの分割 | 新しい画面は `ui.zig` に足さず、別のファイルにする | `ui.zig` はすでに約1400行 |

`delete_url` を変えないので、**共存の間は、PHP の `GET` で削除される弱点が残る**(今の本番と同じで、悪化はしない)。

## 3. 画面と経路

すべて `UI_BASE_PATH` の下。

| メソッドとパス | 内容 |
|---|---|
| `GET /u` | `/` へ 303(旧のアカウントのトップ) |
| `GET /u/uploads?page=N` | 一覧 |
| `GET /u/uploads/delete`、`POST /u/uploads/delete` | 全件削除の確認、実行 |
| `GET /u/uploads/{name}/delete`、`POST /u/uploads/{name}/delete` | 1件削除の確認、実行 |
| `POST /u/resetkey` | API キーの再発行 |
| `GET /u/preferences`、`POST /u/preferences` | 設定 |
| `GET /u/resources` | 設定例とスクリプトの説明 |
| `GET /u/resources/scripts/bash` | スクリプト本体(`text/plain; charset=utf-8`) |
| `GET /u/faq` | FAQ |

- すべて認証が必要。未ログインは `/login` へ 303。認証の条件は 2a 仕様 第5節のまま(毎回 DB で引き直す)。
- `POST` は、認証、`Origin`、CSRF トークン(2a 仕様 第8節)の順に検査し、失敗は 403。本文の上限は 8 KiB(超えたら 413)。
- 上の表にないメソッドは 405(`Allow`)。`GET` の経路は `HEAD` も受ける。
- `UI_BASE_PATH` が空のとき、zup が画面として扱うパスに `/u` と `/u/…` を足す。ファイルの URL は1階層で、旧 uPste でも `/u` は画面が優先だった。
- 応答のヘッダ(CSP、`no-store` など)は 2a 仕様 第10節のまま。インラインの `style` と `script` は使わない。

### 共通のヘッダ

ログイン後の画面の上部に、サイト名(`/` へのリンク)、「My Uploads」「Resources」「FAQ」「Preferences」のリンク、`Uploads: N (使用量)`、ログアウトを置く。`USER_STORAGE_QUOTA` が 0 より大きく、利用者が特権ユーザー(`admin`、または id 1)でないときは、`使用量 / 上限` にする。バイト数の書式は、既存の `format.formatBytes`(旧 uPste と同じ)。

アカウントのトップ(`/`)には、次を足す。

- API キーの「Reset Key」ボタン
- API の説明(`<details>`): `POST /api/upload`、パラメータ `key` と `file`、自分のキーを入れた `curl` の例。URL は `UPLOAD_URL` のオリジンから作る
- リソース画面への案内

## 4. 一覧

- 並びは `created_at` の降順、同じなら `id` の降順。
- 1ページの件数は、設定の `pagination_items`(第7節)。`page` は 1 から数え、数でないか 1 未満なら 1、最後のページより大きければ(整数に収まらない数字の並びも含む)最後のページ。前後のページへのリンクと、現在のページ番号を出す。
- 1行の内容: 画像の小さな表示、元のファイル名(ファイルの URL へのリンク)、サイズ、閲覧数、アップロード日時、削除ボタン。
- 画像の小さな表示は、拡張子が `jpg`、`jpeg`、`png`、`gif`、`webp`(大文字小文字を区別しない)のものだけ。`<img src="/{name}" loading="lazy">` で、大きさは `app.css` で制限する(縦横 128px まで)。所有者本人の読み込みなので、閲覧数は増えない(2a 仕様 第11節)。画面の CSP は `img-src 'self'` なので、`UPLOAD_URL` のオリジンではなく、同じオリジンの相対パスにする。
- 長いファイル名は CSS で省略表示する(文字列は切らない)。
- `names.isValidName` を通らない名前の行は、リンク、画像、削除ボタンを出さない。
- 1件もなければ「アップロードはありません」を表示する。あれば、全件削除の確認画面へのリンクを出す。

## 5. 削除

### 1件

1. 認証、`Origin`、CSRF。
2. `{name}` が `names.isValidName` でなければ 404。
3. `user_id` と `name` で行を引く。なければ 404(他人のファイルと、存在しない名前は区別しない)。
4. **行を先に消す**(`id` と `user_id` の両方で指定)。配信は行を引いてから行うので、この時点で zup は配信しなくなる(CDN のキャッシュは別。下の「CDN のキャッシュ」)。
5. ファイル(`uploads/…`)と、PHP が作ったサムネイル(`thumbnails/…` の同じ構造のパス)を消す。ないファイルは無視する。ほかの失敗は警告を記録し、応答は成功にする(行はないので配信されない)。
6. `/u/uploads?done=deleted` へ 303。

`GET` は、手順 2、3 のあと、ファイル名を示した確認画面(削除ボタンと、一覧へ戻るリンク)を出すだけで、何も変えない。一覧の削除ボタンは、旧 uPste と同じく、確認を挟まず直接 `POST` する。

### 全件

`GET` は件数を示した確認画面(旧 uPste の JavaScript の確認ダイアログの代わり)。`POST` は、開始時点の最大の `id` を控え、それ以下の自分の行を 100 件ずつ、1件ずつ手順 4、5 で消す。実行中に増えた行は対象にしない。途中で DB が失敗したらエラー(DB に届かないときは、ほかの画面と同じ 503。それ以外は 500)で、残りはそのまま(もう一度実行できる)。終われば `/u/uploads?done=deleted_all` へ 303。

### CDN のキャッシュ

配信の応答には `Cache-Control` がない。本番は Cloudflare の背後にあり、Cloudflare は既定で、拡張子(`jpg`、`png`、`gif`、`webp`、`pdf`、`mp4`、`mp3`、`zip`、`svg` など)を見てキャッシュし、`Cache-Control` のない 200 は 120 分保持する(<https://developers.cloudflare.com/cache/concepts/default-cache-behavior/>、2026-12-20 に確認)。**削除したファイルが、Cloudflare からしばらく配られ続けることがある。** ゾーンの設定しだいで時間は変わり、利用者のブラウザのキャッシュにも残りうる(どちらも本番では未確認)。すぐに止めるには、Cloudflare でその URL を消去する。

2b は配信のヘッダを変えない(閲覧数の数え方と転送量に影響するため)。`docs/docker.md` の Cloudflare の節にこの注意を足し、確認画面と完了メッセージでは「公開が直ちに止まる」とは書かない。

### ディレクトリと権限

- **空になったディレクトリは残す。** 消すと、同じディレクトリへのアップロードと競合して、そのアップロードが失敗することがある(旧 PHP は消していた)。
- 削除には、親ディレクトリへの書き込み権限が要る。compose の例のように、旧 PHP と同じ UID:GID で動かせば足りる。

### 旧 PHP のキャッシュ

旧 PHP は件数と使用量を Redis に持ち続けるので、zup の削除は反映されない(アップロードと同じ既知の問題)。`docs/docker.md` と `docs/cutover.md` の注意に、削除の場合を足す。

## 6. API キーの再発行

- 64 文字の英数字(`[A-Za-z0-9]`。旧 uPste の `str_random(64)` と同じ字種と長さ。Laravel 5.2 の `Str::random` は、base64 から `/`、`+`、`=` を除く)を、`io.randomSecure` から偏りなく作る。
- `users` の `apikey` と `updated_at` を更新する。一意制約に当たったら、作り直す(3 回まで)。
- `/?done=apikey` へ 303。古いキーは、その時点で使えなくなる。ログインのセッションはそのまま。
- 旧 uPste と同じく、確認は挟まない。通知メールは 2d。

## 7. 設定

対象は `preferences` テーブル(`user_id`、`timezone`、`pagination_items`、`created_at`、`updated_at`)。

- **読み方**: `user_id` の行がなければ、既定値 `UTC` と 6 件。行が重複していれば、`updated_at` が新しい行を読む。件数が 4〜50 の外なら、この範囲に丸める。
- **画面**: タイムゾーンの選択欄と、件数の入力欄(`type="number"`、4〜50)。
- **検査**: タイムゾーンは、候補の一覧(第8節)にある名前か、保存されている値と同じ。件数は 4〜50 の整数。違えば 400 でフォームを再表示し、何が違うかを示す(両方違えば両方)。
- **保存**: 行があるかを先に引き、あれば `UPDATE … WHERE user_id = ?`、なければ `INSERT`。マイグレーション上、`user_id` に一意キーがないため。`INSERT` は `created_at` と `updated_at`、`UPDATE` は `updated_at` を書く。「更新が 0 件なら追加」はしない(値が変わらない更新は 0 件と報告され、行が重複する)。行が重複していても、更新はすべての行に効く。
- 終われば `/u/preferences?done=saved` へ 303。

## 8. タイムゾーン

新しいモジュール `src/web/tz.zig`。

- **候補**: `/usr/share/zoneinfo/zone.tab` の名前と `UTC`。起動時に読む。読めなければ `UTC` だけ。`zone1970.tab` は、国ごとの名前(`Europe/Amsterdam` など)をまとめているので使わない。保存されている値が候補になくても、選択欄にはその値を出して選んだ状態にする(保存し直しで勝手に変わらないように)。
- **ファイルを開く前の検査**: 使える文字は英数字と `_`、`+`、`-`、`/` だけ、64 バイトまで、先頭が `/` でなく、`..` を含まない。通らない名前は開かない(パストラバーサルの対策)。
- **変換**: `std.tz.Tz` でファイルを解析し、時刻以前で最後の切り替えを探して、その時差と略称を使う。最初の切り替えより前は、最初の標準時。切り替えのないファイルは、唯一の時差。
- **最後の切り替えより後**の時刻で、ファイル末尾の規則に夏時間がある場合は、**UTC で表示する**。zup は末尾の規則を解釈しないため、誤った時刻を出さない。コンテナ(Debian 12)の `tzdata` は 2037 年まで切り替えを列挙しているので、通常は起きない。
- ファイルがない、解析できない場合も UTC。
- **表示**: `YYYY-MM-DD HH:MM:SS 略称`(例 `2026-12-20 21:00:00 JST`)。UTC に落ちた場合は `UTC` と出るので区別できる。`created_at` が NULL の行は `-`。
- **前提**: DB の日時は UTC の値。旧アプリの設定は `'timezone' => 'UTC'` で、zup は UTC で書き込み、DB セッションの `time_zone` を変えない(変えると、PHP が書いた行の読み方がずれる)。

## 9. リソースと FAQ

### リソース

- 設定例(`~/.config/pstepw`。自分の API キー入り)と、スクリプト本体の表示、プレーンテキスト版へのリンク。
- スクリプトは、旧 uPste の `pstepw` を移す(作者の表記は残す)。必要なコマンド(`curl`、`maim`、`slop`、`xclip`、`notify-send`、`wget`)も同じ。
- **直す点**: 引数なしで実行すると `desktop` が2回呼ばれ、撮影が2回走る。
- 埋め込む URL(アップロードの API)は、**設定の `UPLOAD_URL` から作る**。リクエストの `Host` は使わない。
- 埋め込む値は、スクリプトの**先頭で1回だけシェル変数に代入**し(単一引用符で囲んでエスケープ)、使う場所では `"$変数"` で参照する。元のスクリプトは URL を二重引用符の中に直接書いているので、その場で単一引用符を足すと、引用符が値の一部になって動かない。
- **直す点**: 返ってきた URL は、JSON の `url` の値から取り出す(`grep -o '"url":"[^"]*"' | cut -d'"' -f4`)。元の `grep -o -i "<UPLOAD_URL>*.[a-z0-9._-]*"` は、ファイルと画面が同じドメインだと、`delete_url` の中の `https://ホスト/u` にも一致して、結果が2行になる(2026-12-20 に `grep` で確認)。

### FAQ

- **EXIF**: 旧の「EXIF を除去します」は載せない。「ファイルは受け取ったまま保存し、写真の位置情報などの EXIF は除去しない」と書く。
- **容量**: `USER_STORAGE_QUOTA` が 0 なら上限なし、そうでなければ上限の値。
- **不具合の報告先**: `https://github.com/onodai145/zup/issues`
- **脆弱性の報告先**: `OWNER_EMAIL`。`OWNER_GPG` があれば、その鍵へのリンク。

### 設定(新規)

| 変数 | 既定 | 内容 |
|---|---|---|
| `OWNER_GPG` | 空(出さない) | 脆弱性報告用の公開鍵の URL。`https://` で始まるものだけ |

`deploy/zup.env.example`、`deploy/docker/zup.env.example`、`docs/ops.md` にも足す。

## 10. DB 層と権限

### DB 層に足す操作

`fake_db.zig` にも実装する。

- 利用者の件数と合計サイズ
- 一覧の取得(`user_id`、件数、開始位置)
- `user_id` と `name` で1件
- `id` と `user_id` で削除
- 全件削除用の、最大の `id` と、それ以下の行の取得
- `preferences` の読み込みと保存
- API キーの更新

### 権限

本番の zup ユーザーに、次を足す。**2b をデプロイする前に、利用者が実行する。**

```sql
GRANT UPDATE (apikey, updated_at) ON upste.users TO 'zup'@'<host>';
GRANT SELECT, INSERT, UPDATE ON upste.preferences TO 'zup'@'<host>';
```

忘れると、一覧、設定、キーの再発行がエラーになる。アップロードと配信には影響しない。

`docs/ops.md`、`docs/docker.md`、`tests/schema.sql` を更新する。`tests/schema.sql` には、旧マイグレーションに合わせた `preferences` テーブルを足す。

### デプロイ前の確認(本番、読み取りだけ)

本番の `preferences` は確認していない。`docs/cutover.md` に、次の確認を足す。`preferences` は、どの結果でも動くように作る。1行目は第8節の前提の確認で、`created_at` は `TIMESTAMP` なので、DB のセッションのタイムゾーンを通して読み書きされる。zup も PHP もこれを変えないので、書いたときと同じ値が読める。サーバーのタイムゾーンに夏時間がある場合は、時刻を戻す1時間の値が区別できない。

```sql
SELECT @@global.time_zone, @@system_time_zone;
SHOW CREATE TABLE preferences;
SELECT COUNT(*) FROM users u LEFT JOIN preferences p ON p.user_id = u.id WHERE p.user_id IS NULL;
SELECT user_id, COUNT(*) FROM preferences GROUP BY user_id HAVING COUNT(*) > 1;
SELECT DISTINCT timezone FROM preferences;
SELECT MIN(pagination_items), MAX(pagination_items) FROM preferences;
```

## 11. 構成

| ファイル | 内容 |
|---|---|
| `src/web/ui.zig` | 経路の振り分け、認証、共通の検査(新しい経路を足すだけ) |
| `src/web/uploads_ui.zig`(新) | 一覧と削除のハンドラ |
| `src/web/account_ui.zig`(新) | API キー、設定、リソース、FAQ のハンドラ |
| `src/web/pages.zig` | 共通のヘッダ。新しい画面の HTML は、長くなるので `uploads_pages.zig` と `account_pages.zig` に分ける |
| `src/web/tz.zig`(新) | 第8節 |
| `src/web/pstepw.sh`(新) | スクリプトのひな型(`@embedFile`) |

## 12. テスト

- **単体**(偽 DB): 経路とメソッド、未ログイン、CSRF と `Origin`、他人のファイルの 404、`GET` で消えないこと、全件削除が 100 件を超えても分割して終わること、実行中に足された(`id` の大きい)行が残ること、ページ番号の丸め、設定の検査と保存(行なし、重複)、ファイル名と設定値のエスケープ、タイムゾーンの変換(夏時間の前後、固定の時差、夏時間の規則が切れた場合、不正な名前)。
- **実 DB**: 新しい操作。権限を絞った `zup` ユーザーで動かすので、権限の漏れはここで失敗する。
- **e2e**: ログインして一覧、一覧の画像をセッションの Cookie つきで取得しても `views` が増えないこと、削除でファイルと行が消えて配信が 404、他人の削除は 404、全件削除、キー再発行で古いキーが 401。
- **配布するスクリプト**(e2e): 配信されたスクリプトをそのまま、一時的な `HOME`(`clipboard`、`notify`、`browser`、`log` は `false`)でファイル指定で実行し、`UPLOAD_URL` と API が同じホストの構成(本番と同じ)で、標準出力がちょうど1行で URL と一致すること。
- **コンテナのスモーク**: タイムゾーンの変換(イメージの `tzdata`)、PHP と同じ構造で置いたファイルの削除。
- **ブラウザ**(Chromium と Firefox): 画面の表示、CSP の違反がないこと。

## 13. 未検証とリスク

- 本番の `preferences` の定義と中身(第10節の確認で解消する)。
- NFS 上の削除(開かれているファイルを消すと `.nfs…` が残ることがある)。実機で未確認。
- Safari。
- 削除後の Cloudflare とブラウザのキャッシュ(第5節)。本番のゾーンの設定は未確認。
- `zone.tab` に、旧 PHP の一覧にだけある名前(古い別名)があると、選び直せない。保存されている値は保たれる。

## 14. 検討して採らなかった案

- **ブラウザでの日時の変換**(`Intl.DateTimeFormat`): コードは少ないが、JavaScript がないと UTC になる。
- **PHP のサムネイルを使う**: 過去の画像は軽くなるが、配信経路が増え、zup がアップロードした画像には結局ない。
- **共存の間の `delete_url` を `/z/…` にする**: 発行した URL が、切り替え後に使えなくなる。
- **セッションに一回限りのメッセージを持つ**: 固定コードで足りる。
