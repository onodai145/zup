# 旧 uPste(PHP)から zup(コア段階)への切り替え

コア段階の zup は `POST /api/upload` と配信だけを受け持つ。Web UI、管理画面、ログインは旧 PHP のまま動かす(並行運用)。
スキーマを変えないので、いつでも nginx の振り分けを戻すだけで元の状態になる。

## 0. 準備(ホスト、DB ユーザー、環境ファイル)

次をこの順で済ませる。手順の中身は `docs/ops.md` の各節にあるので、そちらを見る(ここでは重複させない)。

1. **バイナリ**: zup をビルドし、`/usr/local/bin/zup` に置く。ビルドの依存は `docs/ops.md` の「ビルドと依存」。
2. **ユーザーとグループ**: ユーザー `zup` を作り、共有グループ `upste` を作って、zup、PHP-FPM のユーザー、nginx のユーザーを入れる。`docs/ops.md` の「ファイルの権限」。
3. **環境ファイル**: `deploy/zup.env.example` を `/etc/zup/zup.env` として置き、値を設定する。モードは 0640、所有者は root、グループは zup。`docs/ops.md` の「設定」。
4. **DB ユーザー**: `docs/ops.md` の「DB ユーザー」の `CREATE USER` と `GRANT` を実行する。パスワードは手順 3 の `DB_PASSWORD` と一致させる。
5. **unit の配置**: `deploy/zup.service` を `/etc/systemd/system/zup.service` に置き、`systemctl daemon-reload` する。
6. **保存先**: `STORAGE_PATH`(既定は `/srv/upste/storage/app`)のディレクトリを作り、zup が書き込めるようにする。unit の `ReadWritePaths=` と同じパスにする。

## 1. 事前確認(本番 DB に対して、読み取りだけ)

1. **スキーマの一致**: 本番とテスト用 DB で、同じ問い合わせの結果を比べる。

   ```sql
   SELECT TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT
   FROM information_schema.COLUMNS
   WHERE TABLE_SCHEMA = 'upste' AND TABLE_NAME IN ('users', 'uploads')
   ORDER BY TABLE_NAME, ORDINAL_POSITION;
   ```

   テスト側は `scripts/test-db.sh start` のあと `scripts/test-db.sh sql "<上の問い合わせ>"`。差があれば `tests/schema.sql` を直してから進む。

2. **既存の名前が許可リストに収まるか**(収まらない行は、移行後に 404 になる):

   ```sql
   SELECT id, name FROM uploads
   WHERE name NOT REGEXP BINARY '^[A-Za-z0-9][A-Za-z0-9.]*$' OR name LIKE '%..%' OR CHAR_LENGTH(name) > 32;
   ```

   0 行ならそのまま進める。行があれば、名前を直す(ファイルの移動を伴う)か、許可リストを広げるかを、先に判断する。

3. **MySQL の版と認証方式**: `SELECT VERSION();` と `SELECT plugin FROM mysql.user WHERE user = 'zup';`
   (`docs/ops.md` の認証プラグインの節を参照)。

4. **ファイルの権限**: `docs/ops.md` の共有グループを設定し、zup のユーザーで `STORAGE_PATH` に書き込めることを確認する。

## 2. 旧 PHP 側の設定(並行運用中のみ)

旧 PHP は `uploads_size:{id}` などの集計を `Cache::rememberForever` で保持し、zup はそれを無効化できない。
画面の集計値が古くなるのを避けるため、並行運用の間は旧 PHP の `.env` を `CACHE_DRIVER=array` にして `php artisan config:cache` を再実行する。
ファイルキャッシュを使っていた場合は、`php artisan cache:clear` も実行する。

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
- 画像のサムネイル作成と EXIF 除去は、第3段階まで行わない。この間にアップロードされた画像は、サムネイルが作られない。
- 拡張子は英数字のみ(1〜10 文字)を受け付け、それ以外は `txt` になる。

## 7. 戻す

nginx の振り分けを旧 PHP のみに戻して reload する。zup が作った行とファイルは、旧 PHP がそのまま読める。
旧 PHP の `CACHE_DRIVER` を元に戻す場合は、`php artisan cache:clear` も実行する。
