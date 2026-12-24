# zup の Docker 運用

設計: `docs/superpowers/specs/2026-12-18-zup-docker-design.md`。この文書は、その運用側の手引き。
ドメイン、アドレス、UID は例(`example.com` など)。自分の値に置き換える。

## 構成

```
クライアント → Cloudflare → Traefik → zup(コンテナ。Traefik と同じ Docker ネットワーク)
                                    └→ 旧 uPste(PHP、Apache のコンテナ。第1段階の並行運用のあいだ)
zup と旧 PHP は、同じ NFS のエクスポートを同じ中身で見る(zup は `STORAGE_PATH`、PHP は `storage/app`)
DB は別ホストの MariaDB。nginx はないので、zup が `SENDFILE_METHOD=null` でファイルを直接配信する
```

## ビルドと起動

```sh
cp deploy/docker/zup.env.example deploy/docker/zup.env      # 編集する。git には入れない(.gitignore 済み)
docker compose -f deploy/docker/compose.example.yml up -d --build
```

- イメージは複数段。ビルド段が Zig を公式サイトから取得し、**SHA-256 を検証してから**使う(`Dockerfile` の `ZIG_SHA256_*`。
  値は https://ziglang.org/download/index.json のもの。Zig の版を上げるときは `ZIG_VERSION` と一緒に更新する)。
  linux/amd64 でビルドと動作を確認済み。linux/arm64 はチェックサムを載せているが、**未検証**。
- ベースイメージ `debian:bookworm-slim` は、マルチアーキテクチャのインデックスの digest で固定している(`Dockerfile` の `DEBIAN_IMAGE`。更新手順は同じ場所のコメント)。
- 実行段は `debian:bookworm-slim` + `libmariadb3`(`mysql_native_password` は組み込み。`MARIADB_PLUGIN_DIR` は不要)+ `libcurl4` と `ca-certificates`(メールの送信、キャプチャの検証、TLS の検証)+ `libjpeg62-turbo`、`libpng16-16`、`libgif7`(サムネイルの画像ワーカー)。
- 画像ワーカーは、コンテナの既定の seccomp の下で、`read_only`、`cap_drop: [ALL]`、`no-new-privileges`、非 root のままで、自分のフィルタを入れられる(`scripts/docker-smoke.sh` が、起動ログの `thumbnails are on` で確かめる)。`/proc` が見えること(`/proc/self/exe` で自分を起動する)が、前提。サムネイルを作って保存するところまで(アップロードした JPEG の `/u/uploads/{番号}/thumbnail` が 200 `image/jpeg` で、`thumbnails/` に保存されること)も、同じスクリプトが確かめる。
- 既定のユーザーは `65534:65534`。compose の例は `user:` で、旧 PHP コンテナの `www-data` と同じ UID:GID にする
  (確認: `docker exec <php のコンテナ> id`)。NFS 上のファイルの所有者をそろえるのが目的。
- `init: true` が必要。zup は SIGTERM を処理しないので、PID 1 のままだと `docker stop` が 10 秒待って SIGKILL になる
  (測定: `init` なしで 10 秒、ありで 5 秒以内)。
- `read_only: true` + `tmpfs: /tmp` + `cap_drop: [ALL]` + `no-new-privileges` で動くことを確認済み。
  zup が書くのは `STORAGE_PATH` の中だけ(一時ファイルもその下の `tmp/`)。

## 設定の要点

| 変数 | この構成での値 | 理由 |
|---|---|---|
| `LISTEN` | `0.0.0.0:8080` | コンテナの中では、Traefik からつながる必要がある。起動時に「ループバックではない」警告が出る(正常) |
| `SENDFILE_METHOD` | `null` | nginx がないので `X-Accel-Redirect` は使えない。zup が NFS から直接ストリームする |
| `STORAGE_PATH` | `/data` | NFS ボリュームのマウント先 |
| `TRUSTED_PROXIES` | Traefik のネットワークの Subnet(できれば Traefik のコンテナのアドレスだけ) | `docker network inspect traefik_traefik` で確認する。同じネットワークの他のコンテナ(旧 PHP など)も範囲に入るとクライアント IP を偽装できるので、広い範囲(`172.16.0.0/12` など)にしない。ここにない接続元の転送ヘッダは無視される。**値が外れていてもログインは成功する**が、Cookie から `Secure` と `__Host-` が落ち、全員が同じ接続元になる。起動後にログの `not in TRUSTED_PROXIES` を確認する |
| `CLIENT_IP_HEADER` | 既定(`X-Forwarded-For`)。条件を満たせば `CF-Connecting-IP` | 次の「Cloudflare とクライアント IP」 |
| `DB_HOST` | MariaDB のアドレス | 旧 PHP の `.env` と同じ |
| `CAPTCHA_PROVIDER`、`CAPTCHA_SITE_KEY`、`CAPTCHA_SECRET_KEY` | 使うときだけ | 登録とリセットの依頼にキャプチャを付ける(`docs/ops.md` の「キャプチャ」)。コンテナから、提供元へ HTTPS(443)で出られること。イメージは変えない(libcurl は、メールで入っている) |

zup のポートは、ホストに公開しない(`ports:` を書かない)。Traefik とのあいだは Docker ネットワークだけでつなぐ。

## ルーティング(単一ドメイン)

URL を変えられないので、旧 PHP と同じドメインで振り分ける。zup が受けるのは次の2つだけ。

- `POST /api/upload`
- 拡張子を含む1階層のパス(`^/[A-Za-z0-9]+\.[A-Za-z0-9.]+$`)。zup が作る名前は必ず拡張子を持つので、`/login` などと衝突しない。

compose の例は、この条件を zup のルーター(`priority=100`)に書いている。残りは、これまでの PHP のルーターが受ける。

- **拡張子つきの1階層のパスを PHP が返しているもの**(`/robots.txt`、`/favicon.ico` など)は、zup のルーターに取られる。
  旧 PHP の `public/` を確認し(`ls public | grep '\.'`)、該当するものは、zup より高い `priority` を持つ別のルーターで PHP に振る。
- 切り替え前に、既存の名前に拡張子のないものがないか確認する(`docs/cutover.md` の事前確認)。

**利用環境の Traefik の版は確認していない。** `PathRegexp`、`priority`、ラベルの書式は、使っている版の公式ドキュメントで確認する。
compose の例は、Traefik v3.7 で確認した(範囲は次の節の末尾)。

## Traefik 側で補うもの(nginx が担っていた守り)

zup は、タイムアウトと同時接続数の上限を持たない(コア仕様 第10節)。nginx がなくなるので、Traefik 側で補う。

- エントリポイントの読み取り・書き込みのタイムアウト(スロークライアント対策)。
- リクエスト本文のバッファリング(`buffering` ミドルウェア)と、本文の上限(`PER_UPLOAD_LIMIT` に合わせる)。
- 同時接続数の制限(`inFlightReq`)。
- `/api/upload` のレート制限(`rateLimit`)。

次の2つは **zup が行うので、Traefik の設定は要らない**。

- 配信レスポンスの `Content-Security-Policy: sandbox`(PDF・動画・音声を除く)。zup は、あわせて HTML、SVG、JS などを `text/plain` に固定し、`X-Content-Type-Options: nosniff` を付ける。
- ログインのレート制限(接続元ごと。`docs/ops.md` の「Web UI」)。**`TRUSTED_PROXIES` に Traefik のネットワークを正しく指定する**こと。漏れると全員が同じ接続元になる。

**ミドルウェアの名前、オプション、既定値は、Traefik の版で異なる。** 版を確認して、公式ドキュメントから設定する。
確認済みなのは、`compose.example.yml` のルーターだけ(Traefik v3.7 の Docker プロバイダにラベルを変えずに読ませ、振り分け、zup が付けるヘッダ、`__Host-` の Cookie、偽装した `X-Forwarded-For` でログイン制限を回避できないことを確認した。2026-12-20。他の版、証明書の設定、上のミドルウェアは未検証)。

## Cloudflare とクライアント IP

クライアント IP は、ビューカウンタの重複排除(同じ IP から同じファイルを60分に1回だけ数える)、Web UI のログインの制限(接続元ごとと、メールと接続元の組ごと)、ログに使う。
偽装されると、閲覧数が増減するだけでなく、**ログイン試行の制限を回避して、パスワードを何度も試せる**。Web UI を出すときは、下の条件を守る。

Cloudflare のドキュメント(https://developers.cloudflare.com/fundamentals/reference/http-headers/ )で確認した点:

- `X-Forwarded-For` は、既存の値の**末尾に**、Cloudflare に接続したクライアントの IP を足す。クライアントが送った値は消えない。
  zup が「右から見て、信頼リストにない最初の要素」を使うのは、このため(先頭の要素は偽装できる)。
- `CF-Connecting-IP` について、クライアントが送った値を上書きするという**明示的な記述は、見つからなかった**。
- ドキュメントは、これらのヘッダを信頼する前に、**Cloudflare からオリジンへの接続を認証する**ことを求めている
  (Authenticated Origin Pulls(mTLS)、または Cloudflare Tunnel でオリジンへの直接アクセスを遮断する)。
  Cloudflare の IP からの接続だというだけでは、あなたのゾーンを経由した証拠にならない。

したがって:

- **Authenticated Origin Pulls か Tunnel を導入していないあいだ**は、`CLIENT_IP_HEADER` を既定(`X-Forwarded-For`)のままにする。
  `TRUSTED_PROXIES` には Traefik のネットワークだけを入れる。クライアント IP は Cloudflare のエッジのアドレスになり、
  閲覧数は、エッジごとに60分に1回しか増えない(不正確になるだけで、安全側)。
  ログイン試行の制限もエッジの単位になるので、同じエッジを通る第三者が失敗を重ねると、そのメールのログインが60秒の間止まることがある。
- 導入したあとは、`CLIENT_IP_HEADER=CF-Connecting-IP` にできる。Traefik が `CF-Connecting-IP` を書き換えないこと(通過させること)を、
  実機で確認する。

**削除とキャッシュ**: zup の配信は `Cache-Control` を付けない。Cloudflare は既定で、拡張子(`jpg`、`png`、`gif`、`webp`、`pdf`、`mp4`、`mp3`、`zip`、`svg` など)を見てキャッシュし、`Cache-Control` のない 200 は 120 分保持する(https://developers.cloudflare.com/cache/concepts/default-cache-behavior/ )。
削除したファイルが、しばらく配られ続けることがある。ゾーンの設定しだいで時間は変わる(本番では未確認)。すぐに止めるには、Cloudflare でその URL を消去(Purge)する。

## DB

- DB ユーザーのホスト部は、**zup のコンテナが動く Docker ホストを、MariaDB から見たアドレス**にする。`127.0.0.1` ではない。
  Docker の既定のネットワークでは、コンテナからの接続はホストのアドレスに変換されて見える(一般的な挙動。手元の実機では未確認)。
  確認: MariaDB 側で `SELECT USER(), @@hostname;` を zup と同じ接続で実行するか、接続の失敗ログの `'zup'@'<アドレス>'` を見る。

```sql
CREATE USER 'zup'@'<Docker ホストのアドレス>' IDENTIFIED BY '<password>';
GRANT SELECT ON upste.users TO 'zup'@'<Docker ホストのアドレス>';
GRANT SELECT, INSERT, UPDATE, DELETE ON upste.uploads TO 'zup'@'<Docker ホストのアドレス>';
-- Web UI(2a): ログイン時のパスワードの再ハッシュ。
GRANT UPDATE (password, updated_at) ON upste.users TO 'zup'@'<Docker ホストのアドレス>';
-- Web UI(2b): API キーの再発行と、設定の画面。
GRANT UPDATE (apikey, updated_at) ON upste.users TO 'zup'@'<Docker ホストのアドレス>';
GRANT SELECT, INSERT, UPDATE ON upste.preferences TO 'zup'@'<Docker ホストのアドレス>';
-- Web UI(2c): 管理画面の BAN と削除。users で書けるのは、ここまでの列(password、apikey、banned、updated_at)と、行の削除だけ。
GRANT UPDATE (banned, updated_at) ON upste.users TO 'zup'@'<Docker ホストのアドレス>';
GRANT DELETE ON upste.users TO 'zup'@'<Docker ホストのアドレス>';
-- Web UI(2d): パスワードのリセットのトークン。
GRANT SELECT, INSERT, DELETE ON upste.password_resets TO 'zup'@'<Docker ホストのアドレス>';
-- Web UI(2d): リセットの新しいパスワードは、remember_token を作り直して一緒に書く。
GRANT UPDATE (remember_token) ON upste.users TO 'zup'@'<Docker ホストのアドレス>';
```

- 既存の `upste` ユーザー(旧 PHP 用)を流用してもつながるが、権限が広いので、専用ユーザーを勧める。

## Web UI の振り分け(2a〜2d。Traefik の書式は版に依存する。v3.7 で確認)

共存の間は `UI_BASE_PATH=/z`(`docs/ops.md` の「Web UI」)。zup のルーターとは別に、画面用のルーターを足す(`deploy/docker/compose.example.yml` に例):

```
traefik.http.routers.zup-ui.rule=Host(`files.example.com`) && (PathPrefix(`/z/`) || Path(`/z`))
traefik.http.routers.zup-ui.priority=100
```

- 画面の `/z/...` は、2階層以上のパス(と、拡張子を持たない `/z`)なので、ファイルの URL(拡張子を含む1階層)とは衝突しない。
- セッションの Cookie は `Path=/` で、ファイルの URL にも付く(所有者の閲覧を数えないため)。
- 画面は、ファイルと同じホストにある。配信ファイルを画面と同じオリジンで実行されないように、`docs/ops.md` の「Web UI」の守りを必ず入れる。
- ログインの制限は、zup が持つ(接続元ごとと、メールと接続元の組ごと。`docs/ops.md`)。Cloudflare の背後では、`CLIENT_IP_HEADER` の設定がないと接続元がエッジの IP になる(下の「Cloudflare とクライアント IP」)。Cloudflare のレート制限(ルール)の併用は任意(**未検証**)。

### 最終の切り替え(`UI_BASE_PATH` を空にした後。手順は `docs/cutover.md` の第 8 節)

画面の入口を `/` に移すときは、`zup-ui` の規則を、次に替える(`/z` の経路は外す):

```
traefik.http.routers.zup-ui.rule=Host(`files.example.com`) && PathRegexp(`^/((login|logout|register|u|a)(/.*)?|password/.*|assets/.*)?$$`)
traefik.http.routers.zup-ui.priority=100
```

- `$$` は、compose のラベルでの `$`(コンテナには `$` が入る。`docker inspect` で確かめた。`docker compose config` の出力は `$$` のままで、確認にならない)。
- zup に振るのは、`/`、`/login`、`/logout`、`/register…`、`/password/…`、`/u…`、`/a…`、`/assets/…`。`/loginx`、`/about`、`/api/other` のような近い名前は、旧 PHP に残る。ファイルの URL(拡張子を持つ1階層)と、`POST /api/upload` は、これまでの `zup` ルーターのまま。
- **確かめたこと(2026-12-23)**: Traefik v3.7 のファイルプロバイダで、この規則(ホストは `files.localhost`)と、上の `zup` ルーターの規則、優先度 1 の「それ以外は PHP」のルーターを置き、`/`、`/login`、`/logout`、`/register`、`/register/verify/…`、`/password/…`、`/assets/…`、`/u…`、`/a…`、`/file.png`、`POST /api/upload` が zup に、`/loginx`、`/user`、`/about`、`/administrator`、`/ab`、`/api/other`、`/uploads/x`、`/noext`、`/z/login`、`/passwordx` が PHP に届いた。
  **未検証**: Docker プロバイダでこのラベルを読ませること(ラベルの値が `$` になることは確かめた)、利用環境の Traefik の版、TLS を通した経路。

## Redis(旧 PHP のキャッシュ)

旧 PHP は、`uploads_size:{id}` などの集計を `Cache::rememberForever` で持つ。zup はこれを無効化できない。
アップロードだけでなく、zup の画面での削除も、旧 PHP の件数と使用量には反映されない(容量の上限がある場合、削除した分も使用中と数えられる)。管理画面の BAN と、ユーザーの削除も、旧 PHP が持つユーザー数と、ユーザーごとの件数には反映されない。
並行運用のあいだ、旧 PHP の `CACHE_DRIVER` を `array` にするか、Redis のそのキーを消す(`docs/cutover.md` の第2節)。

## NFS

- 一時ファイルは `STORAGE_PATH` の下(同じファイルシステム)に置くので、`rename` の置き換えは同じ NFS の中で完結する。
  NFS 上で原子的に置き換わるかは、**手元では未確認**。
- 古い一時ファイルの掃除(`sweepTemp`)は、ファイルの `mtime` と現在時刻の差で判定する。
  NFS サーバーと zup のコンテナの時計がずれていると判定が狂うので、時刻同期を確認する。
- UID:GID の対応(`root_squash`、NFSv4 の idmapping)は、実機で確認する。zup のコンテナの UID が、旧 PHP が作ったファイルを読め、
  新しいファイルを旧 PHP が読み書きできることを確認する。旧 PHP と同じ UID:GID なら、権限の問題は起きにくい(実機で未確認)。

## 公開イメージ(ghcr.io)

ビルドせずに、公開したイメージを使える: `ghcr.io/onodai145/zup:<版>`(`linux/amd64` と `linux/arm64`)。
compose の例では、`build:` の代わりに `image:` を書く(例の中のコメントを見る)。本番は、完全な版(`0.1.0`)か digest で固定する。
出し方、取得と検証(`gh attestation verify`)、失敗したときの直し方は、`docs/release.md`。

## 検証済みと未検証

| 項目 | 状況 |
|---|---|
| イメージのビルド、Zig のチェックサム検証、linux/amd64 | 手元で検証済み(`scripts/docker-smoke.sh`)。BuildKit での `TARGETARCH` の経路は、CI で確認する |
| 非 root・読み取り専用・`cap_drop: ALL`・`init` での動作、アップロードと配信、`docker stop` の速さ | 検証済み(同上) |
| 信頼リストによる転送ヘッダの扱い | 単体テストと `scripts/e2e.sh` で検証済み |
| linux/arm64 | 未検証 |
| Traefik での振り分けと優先度 | v3.7 の Docker プロバイダで、compose の例を確認済み。利用環境の版は未確認 |
| Traefik のミドルウェア | 未検証 |
| 最終の切り替えの規則 | v3.7 のファイルプロバイダで、振り分けを確認済み。Docker プロバイダのラベルと TLS は未検証 |
| `CF-Connecting-IP` の上書き | ドキュメントに明記なし。実機で未確認 |
| NFS 上の `rename`、`mtime`、UID | 実機で未確認 |
| Docker の NAT 越しの MariaDB から見た接続元 | 実機で未確認 |
| MariaDB 10.8.3 との接続 | 手元の 10.8.3 で確認済み(`mysql_native_password`、`utf8mb3_bin`。DB 結合、e2e、`scripts/docker-smoke.sh`)。本番のサーバーへの接続は未確認 |
| PHP 7.2 とのパスワードハッシュの互換 | `php:7.2-apache`(7.2.34)と双方向で確認済み |
| Firefox 162 での画面と配信ファイル | 確認済み。Safari は未検証 |
| キャプチャ(reCAPTCHA v2、Turnstile、hCaptcha)のウィジェットと検証 | 各提供元の公式のテスト用キーで、headless の Chromium 159 を使い、登録とリセットの依頼を通した(ウィジェットが出る、解ける、検証が通る、CSP の違反なし、400 px の幅に収まる)。Firefox は、ページとウィジェットの表示だけ確認(解く操作と検証は未確認)。**本番のキーと、本物の課題の画面は未確認**。イメージでの起動、ウィジェットの出力、CSP は `scripts/docker-smoke.sh` で確認済み(提供元には送らない) |
| キャプチャのトークンの長さ | テスト用キーで、reCAPTCHA が約 1700〜1750 文字、Turnstile が 21 文字、hCaptcha が 36 文字(上限 4096 に余裕)。本番のキーでの長さは未確認 |
| キャプチャの `style-src`(reCAPTCHA、Turnstile) | 足さなくても、テスト用キーでは CSP の違反が出なかった。本物の課題の画面は未確認 |
