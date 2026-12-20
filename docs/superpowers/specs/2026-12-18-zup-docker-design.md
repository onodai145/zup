# zup: Docker 運用への対応 設計(第1段階の運用形態)

- 日付: 2026-12-18
- 親の仕様: `2026-12-18-zup-core-design.md`(以下「コア仕様」)。この文書は、コア仕様の第5節(設定)、第7.4節(ビューカウンタ)、第10節(セキュリティ)の一部を**置き換える**。
- 状態: 草案(利用者のレビュー待ち)

## 1. 目的と背景

zup を、Docker コンテナとして、次の構成で動かす。

- 前段に Cloudflare、その内側に Traefik(Docker のラベルでルーティング)がある。nginx はない。
- 旧 uPste は、`php:7.2-apache` のコンテナ(mod_php + `mod_xsendfile`)で、Traefik から直接つながっている。第1段階の並行運用のあいだ、動き続ける。
- アップロードのストレージは NFS(NFSv4)で、PHP のコンテナの `storage/app` にマウントされている。
- ドメインは**単一**。アプリ本体と配信が、同じホストにある(コア仕様 7.1)。すでに配布した URL を守るため、変えない。
- DB は別ホストの MariaDB 10.8.3。既存ユーザーはすべて `mysql_native_password`。文字セットは `utf8mb3` / `utf8mb3_bin`(`tests/schema.sql` と一致。2026-12-18 に本番で確認済み)。

このため、コア仕様の「nginx + ループバック」という前提のうち、次の4点が合わなくなる。

1. zup は、起動時にループバック以外の `LISTEN` を拒否する。コンテナの中では、他のコンテナから届かない。
2. クライアント IP と `X-Forwarded-Proto` は、「ループバックの接続元」のヘッダだけを信じる。Docker では、接続元は Traefik のコンテナで、ループバックではない。
3. `X-Accel-Redirect` は、Traefik にない。
4. タイムアウト、本文のバッファリング、レート制限は、nginx の設定に頼っていた。

## 2. スコープ

**対象**: zup 本体の2つの変更、コンテナ化(`Dockerfile`、compose の例)、Traefik と Cloudflare の運用ドキュメント、DB・Redis・NFS の運用上の注意、テストと CI でのイメージのビルド。

**非目標**:

- 第2・3段階。
- イメージの公開(レジストリへの push)。CI は、ビルドの検証だけをする。
- 利用者のサーバー側の設定の変更(Traefik の設定ファイル、Cloudflare の設定、compose の本番ファイル)。例とドキュメントだけを出す。
- zup 自身の直接公開(TLS、HTTP/2、接続数の上限、タイムアウト、レート制限)。標準ライブラリがサーバー側の TLS を提供するかは未確認で、仮にできても、上記を全部作るのは別のプロジェクトになる。リバースプロキシは、第2段階の PHP のためにも、必要。

## 3. 決定事項

| 項目 | 決定 |
|---|---|
| `LISTEN` | 任意の IP リテラル(`0.0.0.0`、`[::]`、特定のアドレス)と `localhost` を許可する。ループバック以外のときは、起動時に警告をログへ出す。既定は `127.0.0.1:8080`。UNIX ソケットは対象外。別の「許可」フラグは設けない(アドレスそのものが公開範囲を決める、一般的な作法に合わせる)。 |
| 信頼するプロキシ | `TRUSTED_PROXIES`(CIDR のカンマ区切り。既定 `127.0.0.0/8,::1`)。 |
| クライアント IP のヘッダ | `CLIENT_IP_HEADER`(既定 `X-Forwarded-For`)。 |
| 配信方式 | `SENDFILE_METHOD=null`(zup が直接配信)。Traefik には `X-Accel-Redirect` 相当がない。 |
| ドメイン | 単一ドメインのまま(コア仕様 7.1)。 |
| 実行ユーザー | 数値の UID:GID を compose の `user:` で指定する。PHP のコンテナの `www-data`(Debian の標準では 33:33)と同じ値にするのが最も単純。実際の値は、デプロイ時に確認する。 |

## 4. zup 本体の変更

### 4.1 `LISTEN`

- `src/listen.zig` の「ループバック限定」の検査を、「IP リテラルまたは `localhost` の解釈」に置き換える。`[::1]` のように括弧つきの IPv6 も、括弧なしも、受け付ける。名前解決はしない(IP リテラル以外は、`localhost` を除いて、起動時にエラー)。
- 解釈した結果がループバック以外なら、`warn` で次の趣旨を出す。「非ループバックで待ち受けている。リバースプロキシの背後に置き、インターネットに直接公開しないこと」。
- 既定値は、従来どおり `127.0.0.1:8080`。

### 4.2 信頼するプロキシとクライアント IP(コア仕様 7.4 と 10 の置き換え)

**設定**

- `TRUSTED_PROXIES`: CIDR(IPv4 と IPv6)のカンマ区切り。空白は許す。解釈できない要素があれば、起動時にエラー。既定は `127.0.0.0/8,::1`。
- `CLIENT_IP_HEADER`: ヘッダ名(大文字小文字は区別しない)。既定は `X-Forwarded-For`。

**規則**

1. 接続元(TCP の相手のアドレス)が `TRUSTED_PROXIES` に**含まれないとき**、`X-Forwarded-For`、`X-Forwarded-Proto`、`CLIENT_IP_HEADER` のヘッダは、すべて**無視する**。クライアント IP は、接続元のアドレスにする。
2. 含まれるとき:
   - ヘッダが `X-Forwarded-For` なら、要素をカンマで分け、**右から見て、最初の `TRUSTED_PROXIES` に含まれない要素**を、クライアント IP とする。すべての要素が信頼リストにあるなら、最も左の要素を使う。
   - それ以外のヘッダ(例: `CF-Connecting-IP`)なら、値を1つの IP として読む。
   - ヘッダが無い、または IP として不正なときは、接続元のアドレスにする。
3. `X-Forwarded-Proto` は、接続元が信頼リストにあるときだけ、スキームの判定(`delete_url` などの `http` / `https`)に使う。
4. 接続元のアドレスが取れないとき(想定外)は、`unknown` とする。
5. 同じヘッダが複数行で届いたときは、カンマでつないで1つのリストとして読む(RFC 9110 5.3)。最後の行だけを見ると、信頼リストの中身だけの行で、前の行の本当のクライアントが消える。
6. コア仕様の「先頭要素」は、この規則に置き換える。nginx が `X-Forwarded-For` を上書きして1要素だけを渡す従来の構成では、結果は同じ。

**クライアント IP の用途**: ビューカウンタの重複排除(同じ IP から同じファイルを60分に1回だけ数える)と、ログだけ。レート制限は、Cloudflare と Traefik が受け持つ。偽装できても、影響は閲覧数の増減にとどまる。

### 4.3 影響するファイルと、変えないこと

- 変える: `src/listen.zig`、`src/config.zig`(2項目と検証)、`src/server.zig`(ヘッダの取り出しと、接続元の判定)、`src/main.zig`(起動時の検査と警告)、`deploy/zup.env.example`、コア仕様の第5・7.4・10節の参照先。
- 変えない: アップロードと配信のロジック、DB 層、保存レイアウト。

## 5. コンテナ

### 5.1 `Dockerfile`(複数段)

- ビルド段: Zig 0.17.1 を、公式のダウンロードから取得し、**チェックサムを検証してから**使う(チェックサムは、実装時に公式の一覧から取る)。`libmariadb-dev` を入れ、`zig build --release=safe` でビルドする。
- 実行段: `debian:bookworm-slim` に `libmariadb3` を入れ、バイナリだけを置く。プラグインのディレクトリは、既定の場所にある(`MARIADB_PLUGIN_DIR` は不要)。`mysql_native_password` は libmariadb に組み込み。
- `ENTRYPOINT` は zup のバイナリ。`WORKDIR` は `/`(`.env` を読まないようにする。コア仕様の実装どおり)。
- `.dockerignore`: `.git`、`zig-out`、`.zig-cache`、`docs`、`.superpowers` を除く。
- PID 1 の注意: Zig のプロセスが SIGTERM のハンドラを持たないと、コンテナの PID 1 では、SIGTERM が無視される。compose の例では `init: true`(tini)を使う。

### 5.2 compose の例(`deploy/docker/compose.example.yml`)

- `user: "<UID>:<GID>"`、`init: true`、`read_only: true`、`tmpfs: /tmp`、`cap_drop: [ALL]`、`security_opt: [no-new-privileges:true]`。
- ストレージは、PHP のコンテナと同じ NFS ボリュームを、`STORAGE_PATH` にマウントする。
- ネットワークは、Traefik と同じ外部ネットワークに参加する。ポートは、ホストに公開しない。
- 環境変数は `env_file` で渡す。`LISTEN=0.0.0.0:8080`、`SENDFILE_METHOD=null`、`TRUSTED_PROXIES`(Traefik のネットワークの CIDR)。`CLIENT_IP_HEADER=CF-Connecting-IP` は、6.3 の前提条件を満たすまで、既定のままにする(例ではコメントアウトして、理由を書く)。
- ドメインと NFS のアドレスは、ダミー(`example.com`)にする。実際の値は、リポジトリに書かない。

## 6. 運用ドキュメント

### 6.1 ルーティング(Traefik、単一ドメイン)

zup のルーターは、同じ `Host` で、次だけを受ける。

- `POST /api/upload`
- 拡張子を含む1階層のパス(新規の名前は必ず拡張子を持つので、`login` などと衝突しない。コア仕様 7.1)。

PHP 側が返す静的ファイル(`/robots.txt`、`/favicon.ico` など)は、zup に取られないよう、PHP のルーターの優先度を上げる。優先度の値と書式は、Traefik の版による(**未検証**)。切り替え前に、既存の名前に拡張子のないものがないか確認する(コア仕様の許可リストの検査に、`name NOT LIKE '%.%'` を加える)。

### 6.2 nginx に任せていた守りの置き換え(Traefik)

エントリポイントのタイムアウト、リクエスト本文のバッファリング(`buffering` ミドルウェア。スロークライアントを Traefik が吸収する)、`rateLimit`(`sourceCriterion` で `CF-Connecting-IP` を見る)、`inFlightReq`、`headers`(`X-Content-Type-Options`、`Content-Security-Policy: sandbox`)。**設定の書式と既定値は、Traefik の版に依存し、未検証。** 例は、版を確認してから書く。

### 6.3 Cloudflare とオリジンの認証(重要)

- Cloudflare は、既存の `X-Forwarded-For` の**末尾に**、接続元を足す(クライアントが送った値は消えない。Cloudflare の公式ドキュメントで確認済み)。そのため、先頭を信じる規則は使えない。
- `CF-Connecting-IP` は、Cloudflare に接続したクライアントの IP を渡す。ただし、公式ドキュメントには、クライアントが送った値を上書きするという明示的な記述が**ない**(未確認)。
- 公式ドキュメントは、これらのヘッダを信頼する前に、**Cloudflare からオリジンへの接続を認証する**ことを求めている。Cloudflare の IP からの接続だけでは、リクエストがあなたのゾーンを経由した証明にならない。推奨は、Authenticated Origin Pulls(mTLS)か、Cloudflare Tunnel でオリジンへの直接アクセスを遮断すること。
- よって、`CLIENT_IP_HEADER=CF-Connecting-IP` を使うなら、これらのいずれかを**前提条件**とする。満たせないなら、クライアント IP は信頼できないものとして扱い、既定の接続元(Traefik)のままにする(閲覧数が不正確になるだけ)。

### 6.4 DB、Redis、NFS

- DB ユーザー: `CREATE USER` と `GRANT` のホストは、zup が動く Docker ホストのアドレス(MariaDB から見た接続元。Docker の既定の NAT では、ホストのアドレス)にする。`DB_HOST` は、MariaDB のアドレス。両方とも、旧 PHP の `.env` と同じ値を使う。
- Redis: 旧 PHP が `Cache::rememberForever` で持つ集計(`uploads_size:{id}` など)を、並行運用のあいだ、zup は無効化できない。切り替え前に、Redis のそのキャッシュをクリアするか、旧 PHP のキャッシュドライバを `array` にする。`docs/cutover.md` の第2節を、Redis 向けに書き直す。
- NFS: 一時ファイルは `STORAGE_PATH` の下(同じファイルシステム)に置くので、`rename` の原子性は保たれる(コア仕様 7.2)。NFS サーバーと zup のコンテナの時計がずれると、古い一時ファイルの掃除の判定が狂うので、時刻同期を確認する。UID の対応(`root_squash` や NFSv4 の idmapping)は、実機で確認する。

## 7. テストと CI

- 単体テスト: `TRUSTED_PROXIES` の解釈(IPv4、IPv6、不正な要素、空白)、CIDR の包含判定、`X-Forwarded-For` の「右から信頼リストにない最初」(Cloudflare + Traefik の3要素の例、すべて信頼リスト、不正な値、ヘッダなし)、信頼されない接続元でヘッダが無視されること、`LISTEN` の解釈(`0.0.0.0`、`[::]`、`localhost`、IP 以外の拒否)。
- 実バイナリの end-to-end(`scripts/e2e.sh`): 既定、信頼されない接続元、`CLIENT_IP_HEADER=CF-Connecting-IP`、複数行のヘッダ、`X-Forwarded-Proto` の扱い、非ループバックの `LISTEN` の警告、IP でない `LISTEN` の拒否。
- コンテナのスモークテスト(`scripts/docker-smoke.sh`): compose の例と同じ設定(非 root、読み取り専用、`cap_drop: ALL`、`init`)で、アップロードと配信、Docker のゲートウェイからの偽の `X-Forwarded-For` が閲覧者を増やさないこと、`TRUSTED_PROXIES` に入れると効くこと、`docker stop` が速いこと。
- CI: 既存の統合ジョブ(ジョブ名は変えない)に、`scripts/docker-smoke.sh`(イメージのビルドを含む)を足す。

## 8. 未検証とリスク

| 項目 | 状況 |
|---|---|
| Traefik の版、ルーティングの優先度の書式、タイムアウトの既定値、`buffering` の挙動 | 優先度の書式は v3.7 で確認済み(2026-12-20)。利用環境の版、タイムアウト、`buffering` は未検証 |
| `CF-Connecting-IP` が、クライアントが送った値を上書きするか | 公式ドキュメントに明記なし。未確認 |
| Authenticated Origin Pulls / Tunnel の導入 | 利用者側の作業。この仕様の前提条件 |
| Docker の NAT 越しで、MariaDB から見た接続元が、ホストのアドレスになること | 一般的な挙動だが、実機で未確認 |
| NFS 上での `rename` の置換、`mtime`、UID の対応 | 実機で未確認 |
| `debian:bookworm-slim` の `libmariadb3` と、MariaDB 10.8.3 への接続 | 手元の 10.8.3 で確認済み(2026-12-20。DB 結合、e2e、`scripts/docker-smoke.sh`)。本番のサーバーへの接続は未確認 |
| PID 1 の SIGTERM(`init: true` で回避) | 測定済み: `init` なしの `docker stop` は 10 秒(SIGKILL)、ありは 5 秒以内 |
| Zig 0.17.1 のサーバー側 TLS | 未確認(使わない) |

## 9. 検討して採らなかった案

- 別の「許可」フラグ(`LISTEN_ALLOW_NON_LOOPBACK`): アドレスそのものが公開範囲を決めるのが一般的で、`0.0.0.0` は打ち間違いにくいため、採らなかった。
- `network_mode: service:<proxy>` でプロキシとネットワークを共有する案: コードは変わらないが、プロキシのコンテナを作り直すたびに zup も作り直す必要があるため、採らなかった。
- 何も変えずに、全員を Traefik の IP とみなす案: 閲覧数が、ファイルごとに60分に1回しか増えなくなるため、採らなかった。
- zup を直接インターネットに公開する案: 第2節のとおり、範囲外。
