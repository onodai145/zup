# zup 運用メモ

## ビルドと依存

- Zig **0.17.1**(`mise install` で `mise.toml` の版が入る)
- MariaDB Connector/C(ヘッダ `mysql.h` と `libmariadb.so`、**認証プラグイン**)
  - Debian / Ubuntu: `libmariadb-dev`(ビルド用)と `libmariadb3`(実行用。プラグインを含む)。この構成で検証済み。
  - Arch 系: `mariadb-libs`。ヘッダとプラグインの場所は未検証。次で確認する。
    `pacman -Ql mariadb-libs | grep -E 'mysql\.h|caching_sha2_password'`
- `zig build -Dmariadb-include=<mysql.h のあるディレクトリ> -Dmariadb-libdir=<libmariadb.so のあるディレクトリ>`
  既定は `/usr/include/mariadb` とシステムの検索パス。

### 認証プラグイン(重要)

MySQL 8 以降の既定の認証は `caching_sha2_password` で、MySQL 9 系は `mysql_native_password` を廃止している。
libmariadb はこれをクライアントプラグインとして**実行時に読み込む**ので、プラグインのディレクトリが実行環境にないと、
起動時に次のエラーで接続に失敗する。

```
connect failed: Plugin caching_sha2_password could not be loaded: .../caching_sha2_password.so: cannot open shared object file
```

プラグインが別の場所にある場合は `MARIADB_PLUGIN_DIR=<dir>` で指定する(systemd なら `zup.env` に書く)。

## 設定

`deploy/zup.env.example` を `/etc/zup/zup.env`(0640、root:zup)として置く。変数名は uPste の `.env` と同じ。
`DB_CONNECTION` は `mysql` のみ。`LISTEN` はループバックのみ受け付ける(`X-Forwarded-*` を信頼するため)。

## DB ユーザー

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
zig build test                       # 単体テスト(DB 不要)
zig build dev-build && scripts/smoke.sh     # HTTP 層(メモリ上の偽 DB)
scripts/test-db.sh start             # 使い捨ての MySQL(docker)
zig build test-db                    # DB 層
zig build && scripts/e2e.sh          # 本番バイナリ + 実 MySQL
scripts/test-db.sh stop
```

`ZUP_TEST_MYSQL_IMAGE=mariadb:11.4 scripts/test-db.sh start` のように、ほかのサーバーでも試せる。
