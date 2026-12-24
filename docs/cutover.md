# 旧 uPste(PHP)から zup(コア段階)への切り替え

コア段階の zup は `POST /api/upload` と配信だけを受け持つ。切り替えの最初は、Web UI(管理画面を含む)とログインを旧 PHP のまま動かす(並行運用)。zup の画面(第 2 段階の 2a〜2d、第 3 段階のサムネイルとキャプチャ)は、`UI_BASE_PATH=/z` の下で使い始められる。使い始めるときは、`docs/ops.md` の「Web UI」を読む。
画面の入口(`/`、`/login`、`/register`、`/password/…`、`/u/…`、`/a/…`)を旧 PHP から zup に移す最終の切り替えは、第 8 節に書く(それまでは、zup の画面は `UI_BASE_PATH=/z` の下に置く)。
スキーマを変えないので、いつでも nginx の振り分けを戻すだけで元の状態になる。

## 0. 準備(ホスト、DB ユーザー、環境ファイル)

次をこの順で済ませる。手順の中身は `docs/ops.md` の各節にあるので、そちらを見る(ここでは重複させない)。

1. **バイナリ**: zup を `zig build --release=safe`(ReleaseSafe。引数なしの `zig build` は Debug)でビルドし、`/usr/local/bin/zup` に置く。ビルドの依存は `docs/ops.md` の「ビルドと依存」。
2. **ユーザーとグループ**: ユーザー `zup` を作り、共有グループ `upste` を作って、zup、PHP-FPM のユーザー、nginx のユーザーを入れる。`docs/ops.md` の「ファイルの権限」。
3. **環境ファイル**: `deploy/zup.env.example` を `/etc/zup/zup.env` として置き、値を設定する。モードは 0640、所有者は root、グループは zup。`docs/ops.md` の「設定」。
4. **DB ユーザー**: `docs/ops.md` の「DB ユーザー」の `CREATE USER` と `GRANT` を実行する。パスワードは手順 3 の `DB_PASSWORD` と一致させる。
5. **unit の配置**: `deploy/zup.service` を `/etc/systemd/system/zup.service` に置き、`systemctl daemon-reload` する。
6. **保存先**: `STORAGE_PATH`(既定は `/srv/upste/storage/app`)のディレクトリを作り、zup が書き込めるようにする。unit の `ReadWritePaths=` と同じパスにする。

## 1. 事前確認(本番 DB に対して、読み取りだけ)

1. **スキーマの一致**: 本番とテスト用 DB で、同じ問い合わせの結果を比べる。

   ```sql
   SELECT TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, CHARACTER_SET_NAME, COLLATION_NAME
   FROM information_schema.COLUMNS
   WHERE TABLE_SCHEMA = 'upste' AND TABLE_NAME IN ('users', 'uploads')
   ORDER BY TABLE_NAME, ORDINAL_POSITION;

   SELECT TABLE_NAME, TABLE_COLLATION
   FROM information_schema.TABLES
   WHERE TABLE_SCHEMA = 'upste' AND TABLE_NAME IN ('users', 'uploads');
   ```

   文字セットと照合順序も比べる。Laravel 5.2 の既定(`charset` が `utf8`、`collation` が `utf8_bin`)なら、列は `utf8mb3` / `utf8mb3_bin`(MySQL 8 では `utf8` は `utf8mb3` の別名)で、
   `tests/schema.sql` はこれに合わせてある。本番が `utf8mb4` なら、4バイト文字(絵文字)が入る点だけが違う(下の「旧実装との挙動の差」。zup は常に `U+FFFD` に置き換える)ので、
   差をそのまま記録して判断する。

   テスト側は `scripts/test-db.sh start` のあと `scripts/test-db.sh sql "<上の問い合わせ>"`。差があれば `tests/schema.sql` を直してから進む。

   パスワードのリセットを zup で使うときは、`password_resets` も、上の 2 つの問い合わせの `IN (...)` に足して比べる(`email`、`token`、`created_at`。`token` は 64 文字以上)。

2. **既存の名前が許可リストに収まるか**(収まらない行は、移行後に 404 になる):

   ```sql
   SELECT id, name FROM uploads
   WHERE name NOT REGEXP BINARY '^[A-Za-z0-9][A-Za-z0-9.]*$' OR name LIKE '%..%' OR CHAR_LENGTH(name) > 32;
   ```

   0 行ならそのまま進める。行があれば、名前を直す(ファイルの移動を伴う)か、許可リストを広げるかを、先に判断する。

   なお、**ドットを含まない名前**は、単一ドメインの振り分け(`docs/docker.md`)で zup に届かず、PHP が配信し続ける:

   ```sql
   SELECT id, name FROM uploads WHERE name NOT LIKE '%.%';
   ```

   0 行であること。行があれば、zup だけに切り替える段階の前に、名前を直すか、振り分けの条件を広げるかを判断する。

3. **MySQL の版と認証方式**: `SELECT VERSION();` と `SELECT plugin FROM mysql.user WHERE user = 'zup';`
   (`docs/ops.md` の認証プラグインの節を参照)。

4. **ファイルの権限**: `docs/ops.md` の共有グループを設定し、zup のユーザーで `STORAGE_PATH` に書き込めることを確認する。

5. **Web UI(2b)の前提**(画面を使う場合):

   ```sql
   SELECT @@global.time_zone, @@system_time_zone;
   SHOW CREATE TABLE preferences;
   SELECT COUNT(*) FROM users u LEFT JOIN preferences p ON p.user_id = u.id WHERE p.user_id IS NULL;
   SELECT user_id, COUNT(*) FROM preferences GROUP BY user_id HAVING COUNT(*) > 1;
   SELECT DISTINCT timezone FROM preferences;
   SELECT MIN(pagination_items), MAX(pagination_items) FROM preferences;
   ```

   `preferences` の列が `tests/schema.sql` と違えば、直してから進む。行がない利用者、重複、知らないタイムゾーン名、範囲外の件数があっても、zup は動く。
   1行目は、アップロード日時の読み方の確認。`created_at` は `TIMESTAMP` で、DB のセッションのタイムゾーンを通して読み書きされる。zup も旧 PHP もこれを変えないので、書いたときと同じ値が読める。サーバーのタイムゾーンに夏時間がある場合は、時刻を戻す1時間の値が区別できない。

6. **管理画面(2c)の前提**(ユーザーの削除を使う場合):

   ```sql
   SELECT TABLE_NAME, CONSTRAINT_NAME, REFERENCED_TABLE_NAME, DELETE_RULE
   FROM information_schema.REFERENTIAL_CONSTRAINTS
   WHERE CONSTRAINT_SCHEMA = 'upste' AND REFERENCED_TABLE_NAME = 'users';
   ```

   `uploads` と `preferences` の両方が、`DELETE_RULE = CASCADE` で出ること。`preferences` の行が出ないと、削除したユーザーの設定が残る。`RESTRICT` だと、削除が失敗し、相手は BAN されたまま残る。違っていたら、ユーザーの削除を使う前に直す。

## 2. 旧 PHP 側の設定(並行運用中のみ)

旧 PHP は `uploads_size:{id}` などの集計を `Cache::rememberForever` で保持し、zup はそれを無効化できない。
zup の画面で削除した分も、旧 PHP の集計には反映されない。管理画面の BAN と、ユーザーの削除も同じで、旧 PHP が持つユーザー数(`users`)と、ユーザーごとの件数は、古いままになる。
画面の集計値が古くなるのを避けるため、並行運用の間は旧 PHP の `.env` を `CACHE_DRIVER=array` にして `php artisan config:cache` を再実行する。
ファイルキャッシュを使っていた場合は、`php artisan cache:clear` も実行する。

キャッシュに Redis を使っている場合(Docker 構成など)は、`CACHE_DRIVER=array` にしたうえで、Redis に残った古い集計(`uploads_size:{id}` など)も消す。
`php artisan cache:clear` は、Redis のキャッシュストアの接続に対して `FLUSHDB` を実行する実装のはずだが、**手元では未確認**。
セッションやキューを同じ Redis の DB に置いていると、それらも消える。実行する前に、Laravel 5.2 のソース(`Illuminate\Cache\RedisStore::flush`)と、`.env` の `REDIS_*` と `config/database.php` を確認する。

## 3. zup を起動する

`systemctl enable --now zup`。ログに `listening on 127.0.0.1:8080` が出て、エラーが出ていないこと。`removed N stale temp file(s)` は起動時の情報メッセージで、異常ではない。

## 4. nginx の振り分けを切り替える

`deploy/nginx.conf.example` を参考に、次の2つだけを zup に向ける(それ以外は旧 PHP のまま)。

- アプリ側のホストの `= /api/upload`
- 配信側のホストの `/`(`/uploads/` は `internal`)

`nginx -t` で設定を確認してから `systemctl reload nginx`。

## 5. 動作確認

- 既存のファイル(旧 PHP でアップロードしたもの)が配信側のホストで見られる。
- ShareX または `curl -F key=... -F file=@... https://u.example.com/api/upload` が 201 を返し、返された URL が開ける。
- 返された `delete_url` が旧 PHP の画面で動く(ログイン後)。
- 同じファイルを再度アップロードすると、同じ URL が返る。
- `SELECT name, views FROM uploads ORDER BY id DESC LIMIT 5;` で、行と `views` が増えている。
- 本番の MySQL を再起動した直後のリクエストが、成功するか、短時間 503 になって自動的に回復する(テスト用 DB では `scripts/e2e.sh` が確認済み。本番の再起動は、並行運用の初日に一度だけ試す)。

## 6. 旧実装との挙動の差(意図的)

- 容量超過の文言は、定義済みの `You have reached the per-user storage quota of N.` を返す(旧 PHP はキー文字列そのものを返していた)。
- コア段階では、所有者本人の閲覧も `views` に数える(セッションがないため)。
- JPEG と PNG の EXIF などの付加情報の除去は、zup のアップロードが行う(`STRIP_EXIF`。旧 PHP と同じ名前と既定)。旧 PHP は画像を作り直して除去したが、zup は画像を作り直さず、付加情報の領域だけを落とす(画質は変わらず、向き(Orientation)だけは残す)。構造を読めない JPEG と PNG は 400 で断る(旧 PHP は 500)。サムネイルは、一覧で初めて表示されるときに、隔離した画像ワーカーが作る(`THUMBNAILS`。`docs/ops.md`)。旧 PHP が作った JPEG と PNG のサムネイルは、そのまま使う。作れない画像(`webp` など)は、元の画像へ 302 する。
- 拡張子は英数字のみ(1〜10 文字)を受け付け、それ以外は `txt` になる。
- `multipart/form-data` でない(boundary がない)`POST /api/upload` は、400(`You didn't supply a file to upload.`)を返して接続を閉じる。旧 PHP はキーの検査が先で、キーがなければ 401 を返していた。
- 空の `key=` は `invalid_api_key`(401)になる。旧 PHP は `missing_api_key` だった。
- ファイル名(`original_name`)の 4 バイト文字(U+FFFF より上の絵文字など)は、`U+FFFD`(�)に置き換えて保存する。旧 PHP のテーブルは `utf8`(3 バイト)で、
  厳格モードの MySQL は 4 バイト文字の `INSERT` を拒否して 500 になるため。文字数(255 文字まで)は変わらない。ダウンロード時のファイル名にも置き換え後の文字が出る。
- 閲覧数の重複抑止(同じ IP と名前は 1 回だけ数える)の時間は 60 分。旧 PHP の `Cache::put($key, 1, 60)` は Laravel 5.2 では分単位なので同じ。
  zup の記録はプロセス内だけで、再起動すると消える。最大 65536 組を覚え、満杯のときは重複抑止せずに数える。
- アップロードの応答は成功時も `Connection: close` を付けて接続を閉じる(multipart の終端のあとに読み残しがあると、次のリクエストとして解釈されるのを避けるため)。
- 管理画面(2c): 旧 PHP は番号 1 の BAN と削除だけを断り、ほかの管理者や自分自身には、BAN も削除もできた。zup は、ほかの管理者への BAN・解除・削除を番号 1 だけに限り、自分自身の BAN と削除も断る(403)。
- 管理画面(2c): ユーザーの一覧は、旧 PHP が常に「承認済みかつ確認済み」だけを出した。zup は、`REQUIRE_USER_APPROVAL` と `REQUIRE_EMAIL_VERIFICATION` が有効な分だけ、その条件で隠す。
- 管理画面(2c): ユーザーの削除と、1件のアップロードの削除は、確認の画面を挟む(GET は何も変えない)。BAN と解除は、確認なしで即時。

- 登録とメール(2d): メールのリンクは `APP_URL` と `UI_BASE_PATH` だけで作る(旧 PHP はリクエストの `Host` から作る)。
- 登録とメール(2d): 承認待ちの人と BAN 中の人には、ログインさせてから断るのではなく、セッションを作らない。確認のリンクは GET だけで、2 回目は 404。
- 登録とメール(2d): 名前は ASCII の英数字だけ(旧は Unicode の文字と数字。既存のユーザーの名前は、そのまま使える。制限は新しい登録だけ)。新しく決めるパスワードは 8 文字以上、72 バイト以下(旧は 6 文字以上)。
- 登録とメール(2d): 登録の画面に、honeypot、5 秒以上の入力時間、接続元ごとに 1 分 5 回の上限がある(旧にはない)。
- キャプチャ(3b): 旧は reCAPTCHA v2 だけ。zup は、reCAPTCHA v2、Cloudflare Turnstile、hCaptcha から `CAPTCHA_PROVIDER` で選ぶ。旧の `RECAPTCHA_PUBLIC_KEY` と `RECAPTCHA_PRIVATE_KEY` は、`CAPTCHA_PROVIDER` が未設定で、両方が設定されていれば、そのまま reCAPTCHA v2 のキーとして読む(旧 PHP と `.env` を共有している間は、書き換えなくてよい)。付ける場所は旧と同じ登録とパスワードリセットの依頼で、文言も `A valid captcha is required.`。違うのは、提供元に届かない、遅い、想定外の応答のときに、**通さずに 503** を返すこと(提供元が止まると、登録とリセットの依頼ができなくなる)。登録とリセットの依頼のページは、zup ではメールが有効なときだけある。
- パスワードのリセット(2d): アカウントがあってもなくても、同じ画面と文面を返す(旧は「見つからない」と返す)。トークンは SHA-256 のハッシュで保存する(旧は生の値。旧 PHP が出したトークンは zup では使えず、逆も同じ。有効期間は 60 分)。
- 承認と却下(2d): 却下は、申請中の人だけを削除する(旧 PHP は、相手が申請中かも番号 1 かも確かめずに削除した)。

## 7. 戻す

nginx の振り分けを旧 PHP のみに戻して reload する。zup が作った行とファイルは、旧 PHP がそのまま読める。
旧 PHP の `CACHE_DRIVER` を元に戻す場合は、`php artisan cache:clear` も実行する。

## 8. 最終の切り替え(画面を `/` に移す)

前提: 第 0〜5 節が済み、`UI_BASE_PATH=/z` の下で、zup の画面(2a〜2d)を使えている。この節は、画面の入口を旧 PHP から zup に移す手順で、**実行するかどうかと時期は、運用者が決める**(この節を書いたことは、実行したことではない)。

### 8.1 移すと変わること

- 画面の経路は、zup が受け持つ: `/`、`/login`、`/logout`、`/register`、`/register/verify/…`、`/password/…`、`/u`、`/u/…`、`/a`、`/a/…`、`/assets/…`(`/` は、ログイン前は `/login` へ 303、ログイン後はアカウントのトップ)。旧 PHP の同じ経路は使われなくなる。
- **zup を再起動するので、zup のセッションは全部消え、全員がログインし直す。** 旧 PHP のセッション(`upste_session`)は、もう使われない。
- メールが旧 PHP から zup に移る。旧 PHP のメールは `Host` からリンクを作る弱点がある(第 6 節)。zup は `APP_URL` だけで作る。**この弱点は、旧 PHP が画面を受け持つ間は残り、zup に移すと、PHP からは出なくなる。**
- コードとトークン: PHP が出した確認コードは zup でも使える(列の形が同じ)。パスワードのリセットのトークンは PHP と zup で互換がなく、切り替えの時点で未使用のものは使えなくなる(有効期間 60 分。もう一度申請する)。
- `/z/…` の URL は、切り替え後は zup が受け持たない(経路を外す)。旧 PHP に届いても、経路がないので 404 になるはず(**未確認**)。ブックマークや、`/z` で出したメールのリンクは切れる。
- サムネイルの経路(`/u/uploads/{番号}/thumbnail`)は、zup が受け持つ(ログインした本人の画像だけ。初めて表示されるときに作り、作れない画像は元の画像へ 302。`docs/ops.md`)。旧 PHP が作った JPEG と PNG のサムネイルは、同じ場所にあるので、そのまま使われる。
- 旧 PHP に残るもの: 名前にドットがないファイルの配信。旧 PHP は、戻せるように、動かしたままにする。

### 8.2 切り替えの前に確かめること

1. **2d が `/z` の下で動いている**: 実際のメールで、パスワードのリセット(自分宛)と、登録 → 確認のメール → (承認が要るなら)承認 → ログインを、一度通す。ログに `mail: … failed` がない。
2. **DB の権限**: `docs/ops.md` の「DB ユーザー」の 2d の `GRANT`(`password_resets`、`users` の `INSERT` と `UPDATE`。`INSERT` に `id` が入っている)が実行済みで、`SHOW GRANTS FOR 'zup'@'…';` に出る。`password_resets` の列は、第 1 節の問い合わせで確かめ済み。
3. **設定が旧 PHP と揃っている**: `PASSWORD_HASH_ROUNDS`(違うと、片方でログインするたびに、もう片方がハッシュを書き直す)、`REQUIRE_USER_APPROVAL`、`REQUIRE_EMAIL_VERIFICATION`(旧 PHP の `.env` の値と同じにする)。`OWNER_EMAIL`(新規登録の通知の宛先)と、`IRC_CHANNEL` / `IRC_SERVER`(却下のメールの連絡先)も確かめる。旧 PHP でキャプチャを使っているなら、`RECAPTCHA_PUBLIC_KEY` と `RECAPTCHA_PRIVATE_KEY`(または `CAPTCHA_*`)が zup の環境にもあり、zup から提供元へ HTTPS(443)で出られること、キーに登録したドメインに zup の画面のホストが含まれること(提供元の管理画面で確かめる。ホストが旧 PHP と同じなら、変更は要らない)も確かめる。
4. **`TRUSTED_PROXIES`** が前段のプロキシを指し、起動ログに `not in TRUSTED_PROXIES` の警告がない(漏れると、ログインの制限が全員を同じ接続元として数える)。
5. **配信ファイルが画面と同じオリジンで動かない守り**(`text/plain` への固定、`nosniff`、`Content-Security-Policy: sandbox`。nginx の `x-accel` では、`deploy/nginx.conf.example` の `add_header`)。画面は、配信と同じホストに出る(`docs/ops.md` の「Web UI」)。
6. 申請中の人の数を控える(切り替え後の画面と見比べる): `SELECT COUNT(*) FROM users WHERE enabled = 0 AND banned = 0;`
7. **いまの振り分けの設定(compose のラベルか、nginx の設定)の写しを取る**。戻すときに使う。

### 8.3 手順

1. 環境ファイルで、`UI_BASE_PATH` を空にする(行を消すか、`UI_BASE_PATH=`)。`APP_URL` は、`https://ホスト` のまま(`/z` を含めない。リンクは `APP_URL` に `UI_BASE_PATH` を足して作るので、ここを変える必要はない)。
2. zup を再起動する(`systemctl restart zup`、または `docker compose up -d`)。起動ログにエラーと `not in TRUSTED_PROXIES` の警告がない。
3. 前段の振り分けに、画面の経路を足し、`/z` の経路を外す:
   - Traefik(単一ドメイン): `docs/docker.md` の「最終の切り替え」の規則。`deploy/docker/compose.example.yml` に例がある。
   - nginx: `deploy/nginx.conf.example` の「最終の切り替え」の `location`。
   設定を反映する(`nginx -t` のあと `systemctl reload nginx`、または `docker compose up -d`)。
   確かめた範囲(2026-12-23): Traefik v3.7(ファイルプロバイダ)で、どの経路がどちらに届くか。nginx は、例の `location` を有効にして `nginx -t` を通し、zup の前に置いて、`/`、`/login` の GET と POST(ログイン成功)、`/assets/…`、`/password/email`、`/register`、`POST /api/upload` が zup に届くこと。**未検証**: TLS を通した経路、旧 PHP の `location` との組み合わせ(`include` する php-fpm の設定との優先順位)、Docker プロバイダのラベルの読み込み。
4. 旧 PHP は止めない(戻すため)。旧 PHP の画面に直接つながる経路が残っていないか、第 8.4 節で確かめる。

### 8.4 確認

前段を通して(本番のホストで)、次を確かめる。先頭の数字は期待する応答。

```
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' https://files.example.com/             # 303 …/login
curl -s -o /dev/null -w '%{http_code}\n' https://files.example.com/login                         # 200
curl -s -o /dev/null -w '%{http_code}\n' https://files.example.com/register                      # 200(メールが有効なとき。無効なら 404)
curl -s -o /dev/null -w '%{http_code}\n' https://files.example.com/password/email                # 200(同上)
curl -s -o /dev/null -w '%{http_code}\n' https://files.example.com/assets/app.css                # 200
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' https://files.example.com/a             # 303 …/login(ログイン前)
curl -s -o /dev/null -w '%{http_code}\n' https://files.example.com/z/login                       # 404(zup が受け持たない。旧 PHP に届けば 404 のはず)
```

- 応答が zup のものであって、旧 PHP の画面ではない(zup のログインの画面には、`Forgot Password · Register` のリンクが出る。`/register` は、メールが有効なときだけ)。
- ブラウザで: ログインして、アカウントのトップ、アップロード、一覧と削除、(管理者で)ユーザーの一覧と申請の一覧(`Requests (N)` が第 8.2 節の 6 の数と合う)が出る。
- メール: パスワードのリセットを自分宛に申請し、届いたリンクが `APP_URL` の直下(`https://files.example.com/password/reset/…`)で、開ける。
- キャプチャを有効にしているなら、登録とパスワードリセットの依頼のページにウィジェットが出て、解いて通せる。
- 既存のファイルの配信と `POST /api/upload`(第 5 節)が、これまでどおり。
- 旧 PHP の画面に届く経路が残っていないこと(例: `/login` の応答が旧 PHP のものでない)。

### 8.5 戻す

1. 前段の振り分けを、第 8.2 節の 7 の写しに戻す(画面の経路を外し、`/z` の経路を戻す)。反映する。
2. 環境ファイルの `UI_BASE_PATH` を `/z` に戻して、zup を再起動する(zup のセッションは、また全部消える)。
3. 旧 PHP のセッション(`upste_session`)は、残っていれば使える。切り替え中に zup で登録、承認、リセットしたものは、同じ `users` の行なので、旧 PHP でも有効(zup は、ログインのときに、コストの違うハッシュを `$2y$` で書き直すだけ)。zup が出した確認コードは PHP でも使える。zup が出したリセットのトークンは PHP では使えない。
4. 旧 PHP が画面を受け持つ間は、第 2 節の `CACHE_DRIVER` の注意が、また当てはまる。

### 8.6 切り替えのあと

- 旧 PHP を止めるのは、名前にドットがないファイルの配信が不要と確かめてからにする(止めるのは、この文書の範囲外)。
- 第 2 節の旧 PHP の `CACHE_DRIVER` の設定は、旧 PHP の画面を使わなくなれば、意味がなくなる。
