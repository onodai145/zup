# zup 運用メモ

## ビルドと依存

- Zig **0.17.1**(`mise install` で `mise.toml` の版が入る)
- MariaDB Connector/C(ヘッダ `mysql.h` と `libmariadb.so`、**認証プラグイン**)
  - Debian / Ubuntu: `libmariadb-dev`(ビルド用)と `libmariadb3`(実行用。プラグインを含む)。この構成で検証済み。
  - Arch 系: `mariadb-libs`。ヘッダとプラグインの場所は未検証。次で確認する。
    `pacman -Ql mariadb-libs | grep -E 'mysql\.h|caching_sha2_password'`
- `zig build --release=safe -Dmariadb-include=<mysql.h のあるディレクトリ> -Dmariadb-libdir=<libmariadb.so のあるディレクトリ>`
  既定は `/usr/include/mariadb` とシステムの検索パス。
  **本番用バイナリは必ず `--release=safe`(ReleaseSafe)でビルドする。** 引数なしの `zig build` は Debug になる
  (`build.zig` の既定の最適化モードは `--release` を付けたときだけ効く)。ReleaseSafe は境界チェックなどの安全検査を残す。
  `--release=fast` / `--release=small` は検査を外すので使わない。

### 認証プラグイン(重要)

MySQL 8 以降の既定の認証は `caching_sha2_password` で、MySQL 9 系は `mysql_native_password` を廃止している。
libmariadb はこれをクライアントプラグインとして**実行時に読み込む**ので、プラグインのディレクトリが実行環境にないと、
起動時に次のエラーで接続に失敗する。

```
connect failed: Plugin caching_sha2_password could not be loaded: .../caching_sha2_password.so: cannot open shared object file
```

プラグインが別の場所にある場合は `MARIADB_PLUGIN_DIR=<dir>` で指定する(systemd なら `zup.env` に書く。`deploy/zup.env.example` にコメント行がある)。

## 設定

`deploy/zup.env.example` を `/etc/zup/zup.env`(0640、root:zup)として置く。変数名は uPste の `.env` と同じ。
`DB_CONNECTION` は `mysql` のみ。

- `LISTEN` は IP リテラル(`127.0.0.1`、`[::1]`、`0.0.0.0`、`[::]` など)か `localhost` の `host:port`。IPv6 は `[::1]:8080` と書く。
  ホスト名(`localhost` 以外)は起動時に拒否される。ループバック以外では、起動時に警告が出る(リバースプロキシの背後に置き、直接公開しない)。
  **nginx の `upstream zup` のポートは `LISTEN` のポートと同じにする**(`deploy/nginx.conf.example` は 8080)。
- `TRUSTED_PROXIES`(CIDR のカンマ区切り。既定 `127.0.0.0/8,::1`)は、`X-Forwarded-Proto` と `CLIENT_IP_HEADER` を信じる接続元。ここにない接続元のヘッダは無視する。
  `CLIENT_IP_HEADER` の既定は `X-Forwarded-For`(右から見て、信頼リストにない最初の要素を使う)。Docker と Cloudflare の構成は `docs/docker.md`。
- zup は**作業ディレクトリの `.env`** も読む(実環境の変数が優先)。`deploy/zup.service` は `WorkingDirectory=/` を指定するので、
  systemd で動かすときに効くのは `EnvironmentFile`(`/etc/zup/zup.env`)だけ。手元で動かすときは、起動するディレクトリに `.env` を置ける。
- 次の 2 組は手で揃える(自動では検査されない)。
  - unit の `ReadWritePaths=` は `STORAGE_PATH` と同じパスにする。存在するディレクトリでなければ unit が起動しない(`ProtectSystem=strict`)。
  - nginx の `client_max_body_size`(例では `21m`)は `PER_UPLOAD_LIMIT` に合わせて決める(`PER_UPLOAD_LIMIT` MB + 少しの余裕)。
    zup の上限と nginx の上限のあいだの大きさのボディは、nginx ではなく zup が JSON の 413 で断る。
    nginx の上限のほうが小さいと、nginx の 413(HTML)になる。
- unit は `LimitNOFILE=65536` を指定している。同時接続が多いと fd が尽きて `accept` が失敗する(zup は 100 ms 待って再試行する)ので、この値を下げない。

## DB ユーザー

zup を別のホスト(Docker のコンテナを含む)から接続させるときは、下の `'zup'@'127.0.0.1'` を、MariaDB から見た接続元のアドレスに読み替える(`docs/docker.md`)。

zup は専用ユーザーで動かす(スキーマは変更しない)。

```sql
CREATE USER 'zup'@'127.0.0.1' IDENTIFIED BY '<password>';
GRANT SELECT ON upste.users TO 'zup'@'127.0.0.1';
GRANT SELECT, INSERT, UPDATE, DELETE ON upste.uploads TO 'zup'@'127.0.0.1';
```

## ファイルの権限(旧 PHP と共存するために必須)

- zup が作るファイルとディレクトリは、PHP(UI からの削除)と nginx(x-accel)からも触れる必要がある。
- 共有グループ `upste` を作り、zup、PHP-FPM のユーザー、nginx のユーザーを入れる。
- `deploy/zup.service` の `UMask=0007` により、zup が作るディレクトリは 0770、ファイルは 0660 になる。
- 既存のディレクトリも `chgrp -R upste` と `chmod -R g+rwX`、`find -type d -exec chmod g+s {} +` で揃える。

## 一時ファイル

アップロードは `STORAGE_PATH/tmp/` に書いてから所定の場所へ `rename` する。クラッシュで残った一時ファイルは、
zup が起動時に、1時間より古いものを削除する。

## テスト

```
mise install
# DB 層と本番バイナリのビルドには、いずれも -Dmariadb-include / -Dmariadb-libdir が要る場合がある(上の節)。
zig build test                       # 単体テスト(DB 不要)
zig build dev-build && scripts/smoke.sh     # HTTP 層(メモリ上の偽 DB)
scripts/test-db.sh start             # 使い捨ての MySQL(docker)
zig build test-db                    # DB 層
zig build --release=safe && scripts/e2e.sh   # 本番と同じ ReleaseSafe のバイナリ + 実 MySQL
scripts/test-db.sh stop
```

`ZUP_TEST_MYSQL_IMAGE=mariadb:11.4 scripts/test-db.sh start` のように、ほかのサーバーでも試せる。

## 配信レスポンスのヘッダ(実測、nginx 1.30.9)

- `Content-Type` が `text/plain` に固定される拡張子は、zup(`src/download.zig` の `contentTypeFor`)と nginx の `types`(`deploy/nginx.conf.example`)の**両方**に同じ一覧がある。片方に足したら、もう片方にも足す。
- nginx は、`X-Accel-Redirect` への応答の `Content-Type` を、バックエンド(zup)の値のまま採用する(zup が付けた場合)。zup が付けない拡張子は、nginx の `types` で決まる。`mime.types` と `types` の重複は、nginx の警告(`duplicate extension`)が出るだけで、後の定義が優先される。
- `Content-Security-Policy: sandbox` は、PDF・動画・音声以外に付く(`map $zup_csp`)。Chrome 159 では、`.html` `.xhtml` `.svg` のスクリプトは実行されず、`.png` `.pdf` `.mp4` `.mp3` は表示・再生できた(PDF と動画に付けても同様。除外は他のブラウザへの保険)。Firefox と Safari は未検証。確認:
  `curl -k -sD - -o /dev/null --resolve a.example.com:443:127.0.0.1 https://a.example.com/<name>.xhtml | grep -i -E 'content-type|content-security'`
