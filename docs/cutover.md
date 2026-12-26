# 旧 uPste(PHP)から zup への切り替え

zup は、旧 uPste の画面、管理画面、アップロードの API、ファイル配信のすべてを受け持つ。切り替えは、**同じホストの振り分けを旧 PHP から zup に一度に移す**。
スキーマを変えず、保存先も同じなので、振り分けを戻せば旧 PHP に戻る(第 5 節)。旧 PHP は、しばらく止めずに残す。

本番の DB への接続、NFS、利用環境の前段のプロキシは、切り替えた時点で初めて本番で使われる。第 1〜2 節を先に済ませる。

## 0. 準備(ホスト、DB ユーザー、環境ファイル)

Docker で動かす場合は、この節の代わりに `docs/docker.md` の手順で、環境ファイルと DB ユーザーを用意する(zup の起動は第 3 節)。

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

## 2. 旧 PHP と設定を揃える

1. **DB の権限**: `docs/ops.md` の「DB ユーザー」の `GRANT` を、Web UI の分も含めてすべて実行し、`SHOW GRANTS FOR 'zup'@'…';` で確かめる。`password_resets` の列は、第 1 節の問い合わせで確かめる。
2. **同じ値にするもの**: `UPLOAD_URL`、`PASSWORD_HASH_ROUNDS`、`REQUIRE_USER_APPROVAL`、`REQUIRE_EMAIL_VERIFICATION`、`UPLOAD_SLUG_LENGTH`、`PER_UPLOAD_LIMIT`、`USER_STORAGE_QUOTA`。`UI_BASE_PATH` は空のまま。
3. **メール**: `APP_URL`(`UPLOAD_URL` と同じホストの `https://ホスト`。画面はこのホストにだけある)と `MAIL_HOST` などを設定する。設定しないと、登録とパスワードのリセットが使えない。`OWNER_EMAIL`(新規登録の通知の宛先)と、`IRC_CHANNEL` / `IRC_SERVER`(却下のメールの連絡先)も確かめる。
4. **キャプチャ**: 旧 PHP で使っているなら、`RECAPTCHA_PUBLIC_KEY` と `RECAPTCHA_PRIVATE_KEY`(または `CAPTCHA_*`)を zup にも渡し、zup から提供元へ HTTPS(443)で出られるようにする。
5. **`TRUSTED_PROXIES`** が前段のプロキシを指すこと(漏れると、ログインの制限が全員を同じ接続元として数える)。
6. **配信ファイルが画面と同じオリジンで動かない守り**(`docs/ops.md` の「Web UI」)。画面は配信と同じホストに出る。
7. 申請中の人の数を控える: `SELECT COUNT(*) FROM users WHERE enabled = 0 AND banned = 0;`
8. **いまの振り分けの設定(compose のラベルか、nginx の設定)の写しを取る**。戻すときに使う。

余裕があれば、切り替えの前に、別のホスト名と別のルーターで zup を起動して、ログインとメールを試す(`UPLOAD_URL` と `APP_URL` をそのホストにする)。本番の DB と保存先を使うので、登録や削除は本物になる。

## 3. 切り替える

切り替えると変わること:

- 全員がログインし直す。旧 PHP のセッションは使われない。
- 未使用のパスワードリセットのリンク(有効期間 60 分)は使えなくなる。確認のコードは zup でもそのまま使える。
- サムネイルは、旧 PHP が作った JPEG と PNG をそのまま使い、なければ初めて表示されるときに作る。
- 旧 PHP の `public/` の静的ファイル(`/favicon.ico`、`/robots.txt` など)は出なくなる(nginx の例は `robots.txt` を返す)。自分で足したファイルがあれば、前段で配る。

手順:

- **Traefik**: `deploy/docker/compose.example.yml` を自分の値にして、`docker compose up -d` する。zup のルーター(`Host` だけ、`priority=100`)が、旧 PHP の `Host` のルーターより優先される。旧 PHP のルーターにもっと高い `priority` があるなら、先に下げる。
- **nginx**: `deploy/nginx.conf.example` を自分の値にする。systemd なら `systemctl enable --now zup` のあと、`nginx -t` と `systemctl reload nginx`。

確かめた範囲(2026-12-24): Traefik v3.7 の Docker プロバイダで、compose の例の振り分けと、`stop` で旧アプリに戻ること。nginx 1.30.9 で、例の振り分けとヘッダ(どちらも zup の代わりの応答サーバーを使用)。**未検証**: 利用環境の版と証明書、旧 PHP の実物との切り替え。

起動ログに `listening on …` が出て、エラーと `not in TRUSTED_PROXIES` の警告がないことを確かめる。

## 4. 確認

前段を通して、次を確かめる(先頭の数字は期待する応答。`files.example.com` は `UPLOAD_URL` のホスト)。

```
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' https://files.example.com/             # 303 …/login
curl -s -o /dev/null -w '%{http_code}\n' https://files.example.com/login                         # 200
curl -s -o /dev/null -w '%{http_code}\n' https://files.example.com/register                      # 200(メールが有効なとき。無効なら 404)
curl -s -o /dev/null -w '%{http_code}\n' https://files.example.com/assets/app.css                # 200
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' https://files.example.com/a             # 303 …/login(ログイン前)
```

- 既存のファイル(旧 PHP でアップロードしたもの)が見られる。
- ShareX か `curl -F key=... -F file=@... https://files.example.com/api/upload` が 201 を返し、返された URL と `delete_url` が使える。同じファイルをもう一度送ると、同じ URL が返る。
- **ブラウザで**: ログインして、アップロード、一覧と削除、(管理者で)ユーザーの一覧と申請の一覧(件数が第 2 節の 7 と合う)が動く。フォームが送れることを確かめる。
- メール: パスワードのリセットを自分宛に申請し、届いたリンクが開ける。
- キャプチャを有効にしているなら、登録とリセットの依頼のページにウィジェットが出て、解いて通せる。
- `SELECT name, views FROM uploads ORDER BY id DESC LIMIT 5;` で、行と `views` が増えている。
- DB を再起動した直後のリクエストが、成功するか、短時間 503 になって回復する。

## 5. 戻す

1. 振り分けを旧 PHP に戻す。Traefik は `docker compose stop zup`(旧 PHP のルーターが受けるようになる)。nginx は、第 2 節の 8 の写しに戻して reload する。
2. 旧 PHP の集計を消す。旧 PHP は `uploads_size:{id}` などを `Cache::rememberForever` で持つので、zup で行った追加と削除が反映されていない。`php artisan cache:clear` を実行する。
   Redis のキャッシュストアでは `FLUSHDB` になるはず(**未確認**)。セッションやキューが同じ Redis の DB にあると消えるので、先に `.env` と `config/database.php` を確認する。
3. zup が作った行とファイルは、旧 PHP がそのまま読める。zup が出したリセットのリンクは、旧 PHP では使えない。

## 6. 旧実装との挙動の差(意図的)

- 容量超過の文言は、定義済みの `You have reached the per-user storage quota of N.` を返す(旧 PHP はキー文字列そのものを返していた)。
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
- 登録とメール(2d): 承認待ちの人と BAN 中の人には、ログインさせてから断るのではなく、セッションを作らない。確認のリンクは GET だけで、2 回目は 404。確認のリンクを開いてもログインはしない(ログイン画面からログインする)。
- 登録とメール(2d): 名前は ASCII の英数字だけ(旧は Unicode の文字と数字。既存のユーザーの名前は、そのまま使える。制限は新しい登録だけ)。新しく決めるパスワードは 8 文字以上、72 バイト以下(旧は 6 文字以上)。
- 登録とメール(2d): 登録の画面に、honeypot、5 秒以上の入力時間、接続元ごとに 1 分 5 回の上限がある(旧にはない)。
- キャプチャ(3b): 旧は reCAPTCHA v2 だけ。zup は、reCAPTCHA v2、Cloudflare Turnstile、hCaptcha から `CAPTCHA_PROVIDER` で選ぶ。旧の `RECAPTCHA_PUBLIC_KEY` と `RECAPTCHA_PRIVATE_KEY` は、`CAPTCHA_PROVIDER` が未設定で、両方が設定されていれば、そのまま reCAPTCHA v2 のキーとして読む(旧 PHP の設定のままでよい)。付ける場所は旧と同じ登録とパスワードリセットの依頼で、文言も `A valid captcha is required.`。違うのは、提供元に届かない、遅い、想定外の応答のときに、**通さずに 503** を返すこと(提供元が止まると、登録とリセットの依頼ができなくなる)。登録とリセットの依頼のページは、zup ではメールが有効なときだけある(無効なときも、ログイン画面の `Forgot Password` と `Register` のリンクは出るので、押すと 404 になる)。
- パスワードのリセット(2d): アカウントがあってもなくても、同じ画面と文面を返す(旧は「見つからない」と返す)。トークンは SHA-256 のハッシュで保存する(旧は生の値。旧 PHP が出したトークンは zup では使えず、逆も同じ。有効期間は 60 分)。
- 承認と却下(2d): 却下は、申請中の人だけを削除する(旧 PHP は、相手が申請中かも番号 1 かも確かめずに削除した)。

## 7. 切り替えのあと

問題なく使えることを確かめたら、旧 PHP を止める。止めるまでは、zup のコンテナが落ちると(Traefik の場合)旧 PHP に振り分けが戻ることに注意する。
