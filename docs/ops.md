# zup 運用メモ

## ビルドと依存

- Zig **0.17.1**(`mise install` で `mise.toml` の版が入る)
- MariaDB Connector/C(ヘッダ `mysql.h` と `libmariadb.so`、**認証プラグイン**)
  - Debian / Ubuntu: `libmariadb-dev`(ビルド用)と `libmariadb3`(実行用。プラグインを含む)。この構成で検証済み。
  - Arch 系: `mariadb-libs`。ヘッダとプラグインの場所は未検証。次で確認する。
    `pacman -Ql mariadb-libs | grep -E 'mysql\.h|caching_sha2_password'`
- libcurl(SMTP の送信と、キャプチャの検証。どちらも使わなくても、ビルドと実行に要る)
  - Debian / Ubuntu: `libcurl4-openssl-dev`(ビルド用)と `libcurl4`(実行用)。メールとキャプチャの TLS の検証は、システムの CA(`ca-certificates`)を使う。CI と Docker のイメージで確かめている。
  - ヘッダ `curl/curl.h` は、コンパイラの標準の場所から探す。Debian と Ubuntu は、`/usr/include/<アーキテクチャ>-linux-gnu/curl/` に置くので、`-Dcurl-include=/usr/include/x86_64-linux-gnu`(arm64 は `aarch64-linux-gnu`)を付ける(Dockerfile と CI は付けている)。別の場所なら `-Dcurl-include=<ディレクトリ>` と `-Dcurl-libdir=<ディレクトリ>`。
- libjpeg(libjpeg-turbo)、libpng、giflib(サムネイルの画像ワーカー。サムネイルを使わなくても、ビルドと実行に要る)
  - Debian / Ubuntu: `libjpeg-dev`、`libpng-dev`、`libgif-dev`(ビルド用)と、`libjpeg62-turbo`(Debian bookworm)、`libpng16-16`、`libgif7`(実行用)。
  - `jpeglib.h` が読む `jconfig.h` は、Debian と Ubuntu では `/usr/include/<アーキテクチャ>-linux-gnu/` にあるので、`-Dimage-include=/usr/include/x86_64-linux-gnu`(arm64 は `aarch64-linux-gnu`)を付ける(Dockerfile と CI は付けている)。別の場所なら `-Dimage-include=<ディレクトリ>` と `-Dimage-libdir=<ディレクトリ>`。
  - ビルドした環境と、動かす環境の、libjpeg の ABI(Debian は 62、Arch などは 8)は、そろえる。違うと、zup は起動しない(zup 本体が 3 つのライブラリを動的にリンクしているので、ローダーが `libjpeg.so.62` などを見つけられない)。ビルドした環境で動かすか、動かす環境でビルドする。ヘッダと、動かすライブラリの版が食い違う場合(同じ ABI の別の版)だけ、起動時の自己検査が `jpeg` の画像で失敗し、サムネイルが無効になる(zup は、起動を続ける)。
- HTTP サーバーは Zig のパッケージ dusty v0.6.0(解析は llhttp)。初回の `zig build` が取得し、`build.zig.zon` のハッシュで検証する(取得にはネットワークが要る)。
- 画面のテンプレートは zt v0.2.1(取得と検証は dusty と同じ)。`zig build` が `src/web/views/*.zt` から隣に `.zig` を作る(コミットしない)。そのため、ビルドするソースの木は、書き込めること。
- 画像ワーカーのテスト(C のライブラリと、実カーネルの seccomp を使う): `zig build test-image`(Debian と Ubuntu では `-Dimage-include=…` を付ける)。`zig build test` は、これを含まず、C の画像ライブラリを要らない。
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
- `STRIP_EXIF`(旧と同じ名前。既定 `true`)は、アップロードされた JPEG と PNG から EXIF、XMP、コメントなどの付加情報を取り除く(判定は拡張子ではなく、中身の先頭のバイト列)。画像は作り直さず、付加情報の領域だけを落とすので、画素と画質は変わらない。向き(Orientation)だけは、最小の EXIF として残す。`false` なら、受け取ったまま保存する。構造を読めない JPEG と PNG は、400(`The file you're trying to upload isn't a valid image.`)で断り、何も保存しない。過去にアップロードしたファイルは書き換えない。詳細は `docs/superpowers/specs/2026-12-23-zup-image-3a-design.md` の第 3 節。
- `THUMBNAILS`(既定 `true`)と `THUMBNAIL_WORKERS`(同時に動かす画像ワーカーの数。既定 2、1〜8)。画像ワーカーは、zup 自身を `image-worker` の引数で起動した別のプロセスで、画像のデコードだけをする(環境変数は空、ファイルを開かず、ネットワークも、`fork` も使えない。seccomp、`RLIMIT_AS` 768 MiB、CPU 10 秒で閉じ込める)。zup は、起動のたびに、JPEG、PNG、GIF の小さな画像で、ワーカーを試す。どれかで失敗したら、警告 `thumbnail: disabled: the image worker failed its check on a <形式> picture: <理由>` を出して、サムネイルを無効にする(zup の起動は続く)。理由は、`exit`、`signal`(閉じ込めに引っかかると `SIGSYS`)、`timeout`、`too_large`、`bad_output`、`wrong_type`、`busy`、`spawn`。ほかの起動時の行: `thumbnails are on (N image workers)`、`thumbnail: disabled: THUMBNAILS is false`、`thumbnail: disabled: no sandbox for the image worker on this platform`(Linux の x86_64 と aarch64 以外)。サムネイルの経路は、次の項。
- **サムネイル**(3a-2b): 一覧の画像は、`GET /u/uploads/{番号}/thumbnail`(ログインした本人の画像だけ。他人、ない番号、数でないものは 404)の、128×128 のサムネイルで表示する(JPEG は JPEG、PNG と GIF は PNG。写真の向き(EXIF の Orientation)は、サムネイルの画素に適用して、サムネイルには書かない)。初めて表示されるときに、画像ワーカーが作り、`STORAGE_PATH/thumbnails/{md5(利用者番号)}/{md5(名前の先頭 1 文字)}/{名前}` に、`tmp/` 経由の `rename` で置く(旧 PHP のサムネイルと同じ場所。旧が作った JPEG と PNG は、そのまま使う)。応答は `Cache-Control: private, max-age=3600`。作れないとき(`webp` など画像でないもの、CMYK の JPEG、壊れた画像、`THUMBNAILS=false`、起動時の検査に落ちた、ワーカーが満杯のまま 5 秒待った)は、元の画像へ 302 する(同じオリジンの `/{名前}`)。`THUMBNAILS=false` のときは、保存済みのサムネイルがあっても、302。管理画面の一覧は、他人の画像を見せるので、サムネイルを使わず、元の画像を表示する。
  壊れた画像は、(利用者番号、名前)の組を 4096 件まで、メモリに覚えて(古いものから捨てる。再起動で消える)、ワーカーを再び起動しない。ログには、`thumbnail: worker failed for user N image M: <理由>`(warn。理由は `exit`、`signal`、`timeout`、`too_large`、`bad_output`、`not_a_picture`、`io`)が、`io` 以外は、覚えるときに 1 回だけ出る(画像の名前は出さない)。`signal` は、閉じ込めの違反(`SIGSYS`)のほかに、CPU 上限(10 秒。`SIGKILL`)でも出る。満杯、ファイルがない、画像でない、ワーカーを起動できない、は、覚えない。同じ画像への同時の要求は、1 つのワーカーにまとめる。サムネイルを保存できなかったとき(権限、空き容量)は、警告を出して(保存が直るまで、1 回だけ。直ると `thumbnail: storing thumbnails works again`)、作ったものは返す。書きかけの一時ファイルは消す。ワーカーとの読み書きの失敗(`io`。リクエストの取り消しなど)は、画像のせいではないので、覚えない。サムネイルの作成は、`THUMBNAIL_WORKERS` の数までが同時で、一覧の 1 ページ(最大 50 枚)を開くと、最初は、その数ずつ作られる。カレンダー(`/u/uploads/calendar`)は、最大 124 枚のサムネイルを、2 枚ずつ読み込む。60 秒で応答がない画像は、打ち切って次に進む。サムネイルが無効なときは、画像を出さず、件数だけを出す。
- systemd の単位(`deploy/zup.service`)の制限(`NoNewPrivileges`、`MemoryDenyWriteExecute`、`SystemCallArchitectures=native`、`RestrictAddressFamilies` など)の下でも、ワーカーは動く(`systemd-run` で、同じ性質を付けて確かめた)。
- Web UI(第2段階。`docs/ops.md` の「Web UI」の節)の設定: `UI_BASE_PATH`(既定は空。画面を `/` に置く)、`PASSWORD_HASH_ROUNDS`(bcrypt のコスト。既定 10、4〜31)、
  `SESSION_LIFETIME`(セッションのアイドル期限、分。既定 120、1〜1440)、`LOGIN_RATE_LIMIT`(1つの接続元が 60 秒に送れる `POST /login` の回数。既定 20、1〜10000)、`SITE_NAME`(既定 `uPste`)、`OWNER_NAME` / `OWNER_EMAIL`(アカウントのトップと FAQ の連絡先)、`OWNER_GPG`(脆弱性報告用の公開鍵の URL。`https://` のみ。未設定なら出さない)、`IRC_CHANNEL` / `IRC_SERVER`(却下のメールに書く連絡先。両方あるときだけ書く。未設定、空、`null` は「なし」。各 100 / 255 文字まで)。
- メール(第2段階の 2d)の設定。**`APP_URL` と `MAIL_HOST` の両方**を設定したときだけ、メールを送る(片方だけなら、`MailSettingIncomplete` で起動しない)。
  `APP_URL`(`https://host[:port]`。メールのリンクの根拠。リクエストの `Host` は使わない。`http://` でループバック以外だと、起動時に警告する)、
  `MAIL_HOST`(IPv6 のリテラルは `[::1]` と書く。送信は確かめた)、`MAIL_PORT`(既定 587)、
  `MAIL_ENCRYPTION`(`tls` = STARTTLS を必須にする(既定。使えないサーバーには送らない)、`ssl` = 465 などの暗黙の TLS、`null` または空 = 暗号化なし(起動時に警告))、
  `MAIL_USERNAME` / `MAIL_PASSWORD`(ユーザー名が空なら認証しない。パスワードだけがあるのは設定の誤りとして拒否する)、`MAIL_FROM`(必須。送信元のアドレス)、`MAIL_CA_FILE`(任意。検証に使う CA 証明書のファイル。既定はシステムの CA)。
  証明書とホスト名の検証は常に有効で、無効にする設定はない。`all_proxy` などのプロキシの環境変数は、メールには使わない。
  メールは待ち行列(64 通)に入れ、別のスレッドが送る。画面の応答は SMTP を待たない。
  **満杯のとき、SMTP が落ちているとき、プロセスが止まるときは、メールが失われる**(保存も再送もしない。zup は SIGTERM を処理しないので、止めるときに待ち行列にあるメールは送られない)。
  失敗は `warn` で、`mail: <種類> to user <番号> failed (curl <コード>)`(コードは libcurl の `CURLcode`。例: 6 = 名前が引けない、7 = 接続できない、60 = 証明書の検証に失敗、64 = STARTTLS が使えない、67 = ログインに失敗)。
  いま送るのは、API キーの再発行の通知、パスワードのリセット、登録の確認、新規登録の通知(`OWNER_EMAIL` 宛て)、承認と却下の通知。メールが有効なとき、`OWNER_EMAIL` がアドレスの形でなければ、起動を止める(でなければ、登録の通知がすべて捨てられる)。`APP_URL` は、zup の画面が見える側を指す(本文のリンクは `{APP_URL}{UI_BASE_PATH}/password/...`、`/register/verify/...`、`/login`、`/a/users/requests`)。
- キャプチャ(第 3 段階の 3b)の設定。`CAPTCHA_PROVIDER`(`none`(既定)、`recaptcha`(Google reCAPTCHA v2 のチェックボックス)、`turnstile`(Cloudflare Turnstile)、`hcaptcha`。大文字小文字は区別しない。それ以外は `InvalidSetting` で起動しない)、
  `CAPTCHA_SITE_KEY`(画面に出す公開キー)、`CAPTCHA_SECRET_KEY`(検証に使う秘密キー。ログにも画面にも出さない)。`none` 以外でどちらかがなければ、`MissingSetting` で起動しない。
  `CAPTCHA_VERIFY_URL`(任意。検証の URL の差し替え。テスト用の偽の提供元と、Turnstile の中国向けのエンドポイントのため。`https://` が普通。`http://` は起動時に警告する)。
  旧 uPste の `RECAPTCHA_PUBLIC_KEY` と `RECAPTCHA_PRIVATE_KEY` は、**`CAPTCHA_PROVIDER` が未設定で、両方が設定されているときだけ**、reCAPTCHA v2 のキーとして読む(旧の `.env` の値をそのまま使える。片方が `null` なら無効。旧と同じ)。
  **`CAPTCHA_PROVIDER` を書かずに、キーだけを設定すると、キャプチャは無効のまま**(起動時に `captcha: CAPTCHA_SITE_KEY or CAPTCHA_SECRET_KEY is set but CAPTCHA_PROVIDER is not: the captcha is OFF` と警告する)。
  キャプチャが出るのは、登録(`/register`)と、パスワードリセットの依頼(`/password/email`)の 2 つのフォームだけ。この 2 つのページは、メールが有効なときだけあるので、**メールなしでキャプチャだけを設定しても、守る対象がない**(起動時に警告する)。ログインには付けない。
  検証は libcurl で、`https` だけ(証明書とホスト名は常に検証。リダイレクトは追わない。`all_proxy` などのプロキシの環境変数は使わない)。接続 3 秒、全体 5 秒、応答は 16 KiB まで。
- zup は**作業ディレクトリの `.env`** も読む(実環境の変数が優先)。`deploy/zup.service` は `WorkingDirectory=/` を指定するので、
  systemd で動かすときに効くのは `EnvironmentFile`(`/etc/zup/zup.env`)だけ。手元で動かすときは、起動するディレクトリに `.env` を置ける。
- 次の 2 組は手で揃える(自動では検査されない)。
  - unit の `ReadWritePaths=` は `STORAGE_PATH` と同じパスにする。存在するディレクトリでなければ unit が起動しない(`ProtectSystem=strict`)。
  - nginx の `client_max_body_size`(例では `21m`)は `PER_UPLOAD_LIMIT` に合わせて決める(`PER_UPLOAD_LIMIT` MB + 少しの余裕)。
    zup の上限と nginx の上限のあいだの大きさのボディは、nginx ではなく zup が JSON の 413 で断る。
    nginx の上限のほうが小さいと、nginx の 413(HTML)になる。
- unit は `LimitNOFILE=65536` を指定している。同時接続が多いと fd が尽きて `accept` が失敗する(zup は、5 ms から倍にしながら、最大 1 秒待って再試行する)ので、この値を下げない。

## ログ

設計: `docs/superpowers/specs/2026-12-27-zup-access-log-design.md`。

zup のログは、標準エラー出力に、1 行 1 記録で出る。この形式の外は、起動に失敗したときの Zig の `error: …` と、異常終了のスタックトレースだけ。

ログの行は、1 行ずつ同期して書く。標準エラー出力を読む側が止まると、パイプが詰まり、行を書くリクエストはそこで待たされる(`ACCESS_LOG=true` では、zup が処理するすべてのリクエストが行を書く)。

- `LOG_FORMAT`: `logfmt`(既定)か `json`(1 行が 1 つのオブジェクト)。ほかの値では起動しない。
- `ACCESS_LOG`: `true`(既定)か `false`。`false` は `access` の行(下の「断った接続とリクエスト」を含む)だけを止める。`audit` とほかの行は止まらない。

```
time=2026-12-27T04:03:26.474Z level=info scope=access ip=203.0.113.5 user=3 method=POST path=/api/upload status=201 bytes=112 ms=48 ua=ShareX/17.0
time=2026-12-27T04:03:27.010Z level=warn scope=audit event=login_failed reason=bad_credentials user=3 ip=203.0.113.5
```

どの行も、`time`(UTC、ミリ秒まで)、`level`、`scope` で始まる。`access` と `audit` 以外の行は、文を `msg` に持つ(この文書が引用するログの文は、`msg` の中身)。値の中の改行や制御文字、行と段落の区切り(U+2028、U+2029)、双方向制御文字(U+202E など)はエスケープし、UTF-8 でないバイトは U+FFFD にする。長い値は切る(`path` は 1024、`ua` は 256、`msg` は 4096、ほかは 1024 バイトまで)。

### `access`

処理まで届いたリクエストごとに、応答を送り終えたとき(送信に失敗したときも)に 1 行。

| 項目 | 内容 |
|---|---|
| `ip` | 接続元(`TRUSTED_PROXIES` と `CLIENT_IP_HEADER` の規則) |
| `user` | 利用者が分かったときだけ(画面はセッション、`/api/upload` は API キー)。認証の後で失敗した 500、503 にも付く。認証の途中で失敗した行(DB の障害など)には付かない。ファイルの配信には付かない |
| `method`、`path` | `path` はクエリ文字列を落とし、`/password/reset`、`/register/verify`、`key=` の後ろを `-` にする。`%` の二重のエンコード、`\`、`;`、`.`、`..` を使った書き方も同じ。伏せるときは、受け取ったままではなく、解いた後のパスを出す(`.`、`..`、`;` は、残ることも除かれることもある)。`;` の読み方で結果が分かれる書き方では、前の部分も出さず、`/password/reset/-` か `/register/verify/-` だけを出す |
| `status` | 応答の番号 |
| `bytes` | zup が送る予定の本文の長さ(実際に届いた量ではない)。`HEAD` は 0。`SENDFILE_METHOD` が `x-accel`、`x-sendfile` のときのダウンロードも 0(ファイルは前段が送る) |
| `ms` | 処理の開始から、送信が終わる(失敗する)まで |
| `ua` | `User-Agent`(あるときだけ) |
| `error` | 送信などに失敗したときだけ |

#### 断った接続とリクエスト

処理に渡す前に断ったものは、`refused=` の付いた `access` の行になる。

```
time=2026-12-27T04:03:28.120Z level=info scope=access refused=invalid peer=203.0.113.5 status=431
time=2026-12-27T04:04:28.200Z level=info scope=access refused=header_timeout suppressed=990
```

| `refused` | どんなとき |
|---|---|
| `invalid` | HTTP のライブラリ(dusty)が、エラー応答(`status`)で断った。壊れた行やヘッダと知らないメソッド(400)、大きすぎるヘッダや URL(431、414)、対応していない版や符号化(505、501)、`100-continue` でない `Expect`(417)、32 個を超えるクエリのパラメータ(400) |
| `incomplete` | ヘッダの途中で、相手が接続を切った |
| `header_timeout` | ヘッダが `HEADER_TIMEOUT` までに届き終わらず、zup が切った |
| `no_data_timeout` | 新しい接続が何も送らないまま `HEADER_TIMEOUT` に達し、zup が切った。ブラウザの先行接続やヘルスチェックでも出る |
| `max_connections` | `MAX_CONNECTIONS` で、新しい接続を閉じた |
| `max_connections_per_ip` | `MAX_CONNECTIONS_PER_IP` で、新しい接続を閉じた |
| `evicted` | 上限で場所を空けるため、次のリクエストを待っていた接続を閉じた |

- `peer` は TCP の相手。ヘッダを読み切っていないので、`TRUSTED_PROXIES` と `CLIENT_IP_HEADER` は通らず、リバースプロキシの後ろではプロキシのアドレスになる。
- URL とヘッダは出さない。
- 理由ごとに、60 秒につき 10 行まで出し、超えた分は `suppressed=N` の 1 行にまとめる(超えた分の相手は残らない)。これらの行は最大 1 秒遅れて出る。件数はメモリ上にあり、止める前にまだ出していない分と、ログの読み手が長く詰まった間にあふれた分は失われる。
- 行が出ないもの: 何も送らずに相手が閉じた接続と、keep-alive の待ちで閉じた接続。本文の受信や応答の送信の時間切れは、普通の `access` の行に残る。前のリクエストに続けて届いた途中のヘッダは、記録されないことがある。

`MAX_REQUESTS_PER_IP` の 429 と、`PROPFIND` のような zup が使わないメソッドの 400 は、zup が答えるので、普通の行が出る。

### `audit`

| event | level | 項目(`ip` はすべてに付く) |
|---|---|---|
| `login` | info | `user`、`via`(`password`、`password_reset`、`register`) |
| `logout` | info | `user` |
| `session_revoked` | warn | `reason`(`banned`、`account_deleted`、`password_hash_changed`、`not_approved`、`not_confirmed`)、`user` |
| `login_failed` | warn | `reason`(`bad_credentials`、`banned`、`not_approved`、`not_confirmed`、`rate_limited`、`address_rate_limited`、`busy`、`origin`、`csrf`)、分かれば `user` |
| `upload` | info | `user`、`file` |
| `upload_refused` | warn | `reason`(`missing_api_key`、`invalid_api_key`、`banned`、`not_approved`、`not_confirmed`、`quota`、`rate_limited`)、分かれば `user` |
| `delete` | info | `user`、`file`(全件削除は、1 件に 1 行) |
| `apikey_reset` | info | `user` |
| `preferences_changed` | info | `user` |
| `register`、`register_confirmed`、`password_reset_requested`、`password_reset` | info | `user` |
| `register_refused` | warn | `reason`(`rate_limited`、`honeypot`、`form`、`form_too_early`、`form_expired`、`captcha`、`captcha_unavailable`、`origin`、`csrf`) |
| `password_reset_refused` | warn | `reason`(`rate_limited`、`address_rate_limited`、`captcha`、`captcha_unavailable`、`token_expired`、`token_unknown`、`origin`、`csrf`) |
| `user_banned`、`user_unbanned`、`user_accepted`、`user_rejected`、`user_deleted` | info | `user`(管理者)、`target`、`target_name` |
| `upload_deleted` | info | `user`(管理者)、`target`、`target_name`、`file` |
| `admin_refused` | warn | `user`(管理者)、`target`、`action`(`ban`、`unban`、`delete`、`delete_upload`、`accept`、`reject`) |

理由の読み方:

- `rate_limited` は接続元の上限。`address_rate_limited` は、ログインではアドレスと接続元の組の上限(1 つの接続元が同じアドレスを繰り返し試した)、パスワードの再設定ではアドレスの 1 時間 3 通の上限(画面の応答は変わらない)。複数の接続元から 1 つのアカウントを狙う試みは、ログインの理由だけでは分からない。
- `form_too_early` は表示から 5 秒未満(未来の時刻を含む)、`form_expired` は 24 時間超。`form` は時刻の署名がないか不正で、zup の再起動より前に開いた画面の送信もここに入る。
- `captcha` はトークンがないか拒否された、`captcha_unavailable` は提供元に問い合わせられないか、応答が使えない。
- `origin` は、サインインしていない人の投稿の `Origin` ヘッダが別のホストを指していた(別のサイトからの投稿が疑われる)。`csrf` は、フォームの Cookie かトークンがないか一致しない(古い画面や、zup の再起動をまたいだ画面でも出る)。回数制限より前の確認なので、送られた数だけ行が出る(`ACCESS_LOG=false` でも止まらない)。サインインした後の投稿を断った場合は、`audit` の行がない。
- `token_expired` は zup が発行して 1 時間を過ぎたリンク、`token_unknown` はそれ以外(未発行、使用済み、新しいリンクで置き換わった、形式違い、アカウントがない)。リンクを開く GET には回数制限がないので、叩かれた数だけ行が出る。

記録と実際の操作:

- `user_banned` / `user_unbanned` は状態が変わったとき、`delete` は行を消したときだけ記録する。
- BAN、解除、承認、却下、ユーザーとファイルの削除は、文の実行中に DB の接続が切れて再試行した場合、0 件でも、行が目的の状態になっていれば行ったものとして記録する。先に行った操作でその状態になっていたときも区別できないので、記録と通知メールが 2 回になることがある。
- 登録、メールの確認、パスワードの再設定は、DB の反映の直後に接続が切れると、記録が残らないことがある。

セッションの失効(`session_revoked`):

- BAN、BAN の解除、ユーザーの削除、パスワードの再設定で消したセッションは、その Cookie が次にページかログアウトに届いたときに 1 回記録する。`ip` は Cookie を送ってきた接続元。Cookie が届かなければ行はない。
- PHP 版や DB の直接の操作で変えた場合は、次のリクエストの確認で記録する。
- `password_hash_changed` は、パスワードの変更のほか、zup か PHP 版がコストの違いでハッシュを書き直したときにも出る。
- zup はこの控えをメモリに持つので、再起動すると失われる(元のセッションの作成から 24 時間、4096 件まで)。ログアウト、時間切れ、上限で追い出されたセッションは記録しない。BAN されていないユーザーへの解除でも、セッションは終わるが記録しない。

アップロードの記録の注意:

- 同じ内容をもう一度送ったとき、前に保存したファイルが残っていれば、同じ名前を返して `upload` を記録する(残っていなければ、新しく保存して記録する)。ただし、保存量の上限(`USER_STORAGE_QUOTA`)の判定は重複の確認より先で、送ったファイルの大きさも足して数える。上限に届くときは、同じ内容でも `upload_refused`(`reason=quota`)になる(管理者と #1 は上限の対象外)。
- 次の場合は、`audit` の行がない(`access` の行には状態の番号が残る)。
  - API キーを調べる前に断るもの: `MAX_REQUESTS_PER_IP` の 429、multipart でないもの(400)、`Content-Length` が上限を超えるもの(413)。
  - キーが通ったあとで断るもの: ファイルがない、名前が不正、画像が壊れている(400)、ファイルが大きすぎる(413)。
  - 失敗したもの: 本文が壊れている(400)、DB が使えない(503)、内部の失敗(500)。

**ログを読める人は、ファイルも開ける。** `file` と `path` に公開名が残り、zup のファイルは URL を知っていれば開ける。ログには、IP アドレス、User-Agent、管理の操作の対象のユーザー名も入る。閲覧できる人を絞り、保管の期間は Docker や journald の設定で決める。`access` と `audit` の行は、クエリ文字列、本文、Cookie を記録せず、メールアドレス、パスワード、API キー、セッション、トークン、確認コードの項目もない。ただし、`path` と `ua` には、送られてきた文字列が(上の伏せる箇所を除いて)そのまま入る。DB のエラーの行は、サーバーが返した文をそのまま含む。

## 接続の守り

設計: `docs/superpowers/specs/2026-12-24-zup-connection-guard-design.md`。HTTPS は終端しないので、前段のリバースプロキシは引き続き必要。

| 環境変数 | 既定 | 範囲 | 意味 |
|---|---|---|---|
| `HEADER_TIMEOUT` | 10 秒 | 1〜86400 | ヘッダを受け取り終えるまでの合計 |
| `KEEPALIVE_TIMEOUT` | 120 秒 | 1〜86400 | 次のリクエストを待つ時間。プロキシ側の放置期限(nginx 60 秒、Traefik 90 秒)より短くしない |
| `IO_TIMEOUT` | 30 秒 | 1〜86400 | 本文の受信と応答の送信が、まったく進まない時間 |
| `BODY_TIMEOUT` | 600 秒 | 1〜86400 | 本文の受信の合計 |
| `MAX_CONNECTIONS` | 256 | 0〜65535(0 は無制限) | 同時接続の全体の上限。0 にすると、`MAX_REQUESTS_PER_IP` を調べる手間が接続の数に比例して増え、閉じるのを待つ接続の数も抑えない |
| `MAX_CONNECTIONS_PER_IP` | 32 | 0〜65535(0 は無制限) | `TRUSTED_PROXIES` にない相手の、1 接続元あたりの上限(IPv6 は /64) |
| `MAX_REQUESTS_PER_IP` | 64 | 0〜65535(0 は無制限) | `TRUSTED_PROXIES` の後ろの利用者 1 人あたりの、同時に処理中の接続の上限(IPv6 は /64) |
| `UPLOAD_RATE_LIMIT` | 60 | 0〜10000(0 は無制限) | 1 接続元が 1 分に送れる `POST /api/upload` の回数 |
| `UPLOAD_FAILURE_LIMIT` | 10 | 0〜10000(0 は無制限) | 同じく、401 になった回数。超えると正しいキーでも 429 |

- 期限はソケットを待っている間だけ働く。DB への問い合わせやサムネイルの作成は数えない。精度は約 1 秒。時間切れは応答を返さずに閉じ、`debug` でログに残す。
- 進行中の `POST /api/upload` も、終わるまで `UPLOAD_FAILURE_LIMIT` に数える。同時に送れるのは、この値から直近 1 分の失敗を引いた数までで、超えると 429。画面のアップローダは 1 件ずつ送る。API を並列に呼ぶスクリプトは注意する。
- ダウンロードの合計時間に上限はない。受け取る側が少しずつでも受け取っていれば切れない(送信待ちの量の変化で判定する)。ただし遅すぎると切れる。30 秒の期限では、ループバックの実測で毎秒 5 KB は切れず、3 KB は切れた(下限は期限に反比例する。インターネット経由はもっと低いはずだが、未確認)。
- `BODY_TIMEOUT` は、`PER_UPLOAD_LIMIT` と合わせて決める。上限いっぱいのファイルを送るには、`PER_UPLOAD_LIMIT` ÷ `BODY_TIMEOUT` 以上の速さが要る(既定の 20 MB と 600 秒なら毎秒約 34 KB。512 MB なら毎秒約 850 KB、約 6.8 Mbps)。上限を大きくするときは延ばす。本文をためるプロキシ(nginx の既定)の後ろでは、プロキシから zup への速さで足りる。
- 接続数が全体の上限に達すると、次のリクエストを待っているだけの接続を古いものから閉じて、新しい接続を受ける(接続元ごとの上限では、同じ接続元のものだけを閉じる)。上限に当たると `warn` を出す(1 分に 1 回まで)。
- 本文が残ったまま閉じる接続(断ったリクエストなど)は、相手が応答を受け取れるように、1 秒待ってから閉じる。待てるのは同時に `MAX_CONNECTIONS` の 1/8(既定 32)までで、超える分は待たずに閉じる。このときは、429 などの代わりに、接続の切断(Traefik 越しでは 502)になることがある。
- **リバースプロキシが `TRUSTED_PROXIES` にないと、32 本で頭打ちになる**(プロキシ側の 502 になる)。ログの `a source reached MAX_CONNECTIONS_PER_IP` を確認する。
- プロキシの後ろでは、利用者(`CLIENT_IP_HEADER` のアドレス)ごとに、本文の受信中から応答を送り終えるまでの接続を `MAX_REQUESTS_PER_IP` 件までにする。超えると 429。送り終えて待っているだけの接続は数えない。**プロキシが利用者のアドレスを渡さないと、全員が 1 人として数えられる。** ログの `a client behind the proxy reached MAX_REQUESTS_PER_IP` を確認する。続けて `no client address in` が出たら、プロキシが `CLIENT_IP_HEADER` のヘッダを送っていない。同じグローバルアドレスを使う人(NAT の内側)は、上限を共有する。本文を送り終えていないリクエストを断ると、Traefik は 429 の代わりに 502 を返すことがある(v3.7 で確認)。
- アップロードの回数は、`TRUSTED_PROXIES` を通したクライアント IP ごとに、メモリで数える(再起動で消える)。失敗の分は始めるときに数えて成功したら戻すので、1 接続元が同時に進められるアップロードは `UPLOAD_FAILURE_LIMIT` 件まで。Cloudflare の背後で `CLIENT_IP_HEADER` を設定していないと、同じエッジを通る人がまとめて数えられる。
- リクエストのヘッダは 16 KiB・100 個まで(超えると 431)、クエリのパラメータは 32 個まで(超えると 400)。`Host` のない HTTP/1.1 のリクエストと、`Host` が複数あるリクエストは 400。前段の死活監視などで手書きのリクエストを送るときは、`Host` を付ける。

## DB ユーザー

zup を別のホスト(Docker のコンテナを含む)から接続させるときは、下の `'zup'@'127.0.0.1'` を、MariaDB から見た接続元のアドレスに読み替える(`docs/docker.md`)。

zup は専用ユーザーで動かす(スキーマは変更しない)。

```sql
CREATE USER 'zup'@'127.0.0.1' IDENTIFIED BY '<password>';
GRANT SELECT ON upste.users TO 'zup'@'127.0.0.1';
GRANT SELECT, INSERT, UPDATE, DELETE ON upste.uploads TO 'zup'@'127.0.0.1';
-- Web UI(2a): ログイン時のパスワードの再ハッシュ。
GRANT UPDATE (password, updated_at) ON upste.users TO 'zup'@'127.0.0.1';
-- Web UI(2b): API キーの再発行と、設定の画面。
GRANT UPDATE (apikey, updated_at) ON upste.users TO 'zup'@'127.0.0.1';
GRANT SELECT, INSERT, UPDATE ON upste.preferences TO 'zup'@'127.0.0.1';
-- Web UI(2c): 管理画面の BAN と削除。users で書けるのは、ここまでの列(password、apikey、banned、updated_at)と、行の削除だけ。
GRANT UPDATE (banned, updated_at) ON upste.users TO 'zup'@'127.0.0.1';
GRANT DELETE ON upste.users TO 'zup'@'127.0.0.1';
-- Web UI(2d): パスワードのリセットのトークン。
GRANT SELECT, INSERT, DELETE ON upste.password_resets TO 'zup'@'127.0.0.1';
-- リセットの新しいパスワードは、remember_token を作り直して一緒に書く。
GRANT UPDATE (remember_token) ON upste.users TO 'zup'@'127.0.0.1';
-- Web UI(2d-3): 登録(列は、ここに挙げたものだけ。banned や remember_token は書けない)と、メールの確認と承認。
GRANT INSERT (id, name, email, apikey, password, admin, enabled, confirmed, confirmation_code, created_at, updated_at) ON upste.users TO 'zup'@'127.0.0.1';
GRANT UPDATE (confirmed, confirmation_code, enabled) ON upste.users TO 'zup'@'127.0.0.1';
```

承認待ちの却下(行の削除)と、登録のときの `preferences` への行の追加は、2c と 2b の `DELETE ON users`、`INSERT ON preferences` でできる。

既存の環境で、Web UI を使い始めるときは、`-- Web UI` の `GRANT` をすべて足す。2b の分を忘れると、アップロードの一覧、設定、API キーの再発行が、2c の分を忘れると、管理画面の BAN と削除がエラーになる(アップロードと配信には影響しない)。
2d-3 の分を忘れると、登録が 500 になる(`INSERT` の分)、確認のリンクと承認が 500 になる(`UPDATE` の分)。2d の `password_resets` の分を忘れると、リセットの依頼は、どのアドレスにも同じ応答を返すのにメールが届かない(ログに `password reset: the token for user <番号> was not stored`)。`remember_token` の分だけを忘れると、新しいパスワードの保存が 500 になる(パスワードは変わらない)。

## Web UI(第2段階の 2a〜2d。サムネイルとキャプチャの画面は第3段階)

設計: `docs/superpowers/specs/2026-12-18-zup-web-ui-2a-design.md`、`docs/superpowers/specs/2026-12-20-zup-web-ui-2b-design.md`、`docs/superpowers/specs/2026-12-20-zup-web-ui-2c-design.md`、`docs/superpowers/specs/2026-12-21-zup-web-ui-2d-design.md`。

- できること: ログイン、ログアウト、アカウントのトップ(API キーの表示と再発行、API の説明、ブラウザからのアップロード)、アップロードの一覧と削除、設定(タイムゾーン、1ページの件数)、bash スクリプトの配布、FAQ、所有者の閲覧を数えない処理。
  管理画面は、ユーザーの一覧、BAN と解除、削除、ユーザーごとのアップロードの一覧と削除(下の「管理画面」)。
  メールの設定(上の `APP_URL` と `MAIL_HOST`)があれば、パスワードのリセット(下の「パスワードのリセット」)、登録、メール確認、承認と却下(下の「登録、メール確認、承認と却下」)、API キーの再発行の通知。
- 画面は `/` にある。`UI_BASE_PATH`(例: `/z`)は、別のアプリと同じホストで並べるときだけ使う(画面が `/z/…` に出る)。旧 uPste からは、並べずに一度に切り替える(`docs/cutover.md`)。
- **セッションはプロセスのメモリにある。再起動すると、全員がログインし直す。** 同時に持てるセッションは、1ユーザーあたり 16 件(超えると、そのユーザーの最も長く使っていないものが消える)、全体で 4096 件(満杯なら期限切れを消し、それでも満杯なら、誰のものでも最も長く使っていないものが消える)。
  ログインしていない訪問者の状態は持たない。ログインフォームは、専用の Cookie(HTTPS では `__Host-zup_login`)から作ったトークンを使う。
  期限はアイドル `SESSION_LIFETIME` 分と、絶対 24 時間。旧 PHP のセッション(`upste_session`)とは共有しない(Cookie 名は、HTTPS では `__Host-zup_session`、HTTP では `zup_session`)。
- ログインは、メールと接続元の組ごとに、60 秒に 5 回まで失敗できる(超えると 429 と `Retry-After`)。接続元は `TRUSTED_PROXIES` の規則で決まる(`docs/docker.md`)。
- **`POST /login` は、接続元ごとに 60 秒に `LOGIN_RATE_LIMIT` 回(既定 20)まで**(成功も数える。超えると 429)。接続元は IPv4 アドレスか IPv6 の /64。
  パスワードの検証の順番待ちが 32 を超えると、503 で断る。
- **前段にプロキシを置くときは、`TRUSTED_PROXIES` を必ず正しく設定する。** 漏れると全員が同じ接続元になり、誰か1人の大量送信で全員がログインできなくなる。ログインは普通に通るので気づきにくい。
  `X-Forwarded-Proto` も無視されるので、HTTPS でも Cookie に `Secure` と `__Host-` が付かず、アップロードの応答の `delete_url` は `http` になる。
  信頼していない接続元から `X-Forwarded-*` か `CLIENT_IP_HEADER` が届くと、zup は起動後に1回だけ、`not in TRUSTED_PROXIES` を含む警告を接続元のアドレス付きで出す。**設定したら、ログにこの警告がないことを確認する。**
- これらはメモリ上の制限で、数百以上の接続元に分散した総当たりは止めきれない。前段のレート制限(Traefik、Cloudflare など)は、あれば併用する(必須ではない)。
- パスワードは bcrypt。旧 PHP の `$2y$` をそのまま検証し、`PASSWORD_HASH_ROUNDS` と違うコストのハッシュは、ログイン時に `$2y$` で書き直す(PHP に戻しても検証できる)。
- **PHP と zup の `PASSWORD_HASH_ROUNDS` は、同じ値にする**(どちらも既定は 10)。違うと、片方でログインするたびに、もう片方がハッシュを書き直す。zup のセッションは保存されたハッシュに結び付くので、そのたびに、そのユーザーの zup の他のセッションが失効する。
  両方の値を変えたときも、次のログインで1回失効する。コストが設定と違うアカウントは、応答時間の差で、存在を推測されうる(ログインすると解消する)。
- パスワードの検証を同時に実行するのは、CPU の数(最低2)まで。超える分は順番を待つ(待てるのは 32 まで)。
- 画面は、配信するファイルと**同じホスト**にある(`UPLOAD_URL` のホスト)。同じオリジンのため、配信するファイルが画面の Cookie を読めないことが前提になる:
  配信ファイルを `text/plain` に固定する、`nosniff`、`Content-Security-Policy: sandbox`(PDF・動画・音声を除く)の3つが、**画面を出す環境では必須**。zup が付けるので、前段の設定は要らない。
  ただし **`SENDFILE_METHOD=x-accel` では、nginx が応答を作り直して zup のヘッダを落とす**ので、`deploy/nginx.conf.example` の `add_header` が必要(`x-sendfile` は未検証)。
  セッション Cookie は `HttpOnly; SameSite=Lax`。信頼する接続元が `X-Forwarded-Proto: https` を付けるときは `Secure` も付く。
- 画面の応答には、`Content-Security-Policy: default-src 'none'; style-src 'self'; script-src 'self'; ...` などを付ける。画面は外部のスクリプトや CDN を使わない。**例外は、キャプチャを有効にしたときの、登録とリセットの依頼の 2 つのページだけ**(エラーの出し直しを含む)。そのページの CSP にだけ、設定した提供元のホストを足す(`script-src`、`frame-src`、`connect-src`。hCaptcha は `style-src` も。`'unsafe-inline'` は足さない)。ほかのページは変わらない。
- **前段のプロキシで、画面の応答の `Referrer-Policy` を `no-referrer` に書き換えない。** ブラウザがフォーム送信に `Origin: null` を付け、zup が 403 で断るので、ログインもログアウトもできなくなる。
- 削除は、行を消してから、ファイルと旧 PHP のサムネイルを消す。空になったディレクトリは残す。ファイルを消せなくても応答は成功になり、ログに `could not delete` の警告が出る。zup が開かない形の名前の行は、全件削除で行だけが消え、`left the file of a deleted upload` の警告(利用者の ID と名前)が出る。
- 件数が非常に多い全件削除は、前段のプロキシのタイムアウトで、エラー画面になることがある。接続が切れても zup は削除を続ける(5000 件の削除中に接続を切り、全件が消えることを確認)。一覧を開き直して確認し、残っていれば、もう一度実行する。
- アップロードの日時は、システムの tzdata(`/usr/share/zoneinfo`)で変換する。将来の切り替えを列挙しない形式(`zic -b slim`)の tzdata では、夏時間のある地域の日時が UTC で表示される(Debian 系と、配布している Docker イメージは、列挙する形式)。

### 管理画面(`/a`)

- 使えるのは、`admin = 1` のユーザーと番号 1 のユーザー。ほかの人には、どのメソッドでも 404(ログインしていなければログインへ)。
- ほかの管理者への BAN・解除・削除と、管理者のアップロードの削除は、番号 1 だけができる。番号 1 の BAN と削除、自分自身の BAN と削除は、誰もできない(403)。自分のアップロードの削除はできる。
  この規則は、画面の処理と、更新する SQL の条件の両方にある。後者は zup の処理の誤りへの備えで、乗っ取られたプロセスへの備えではない(同じ DB ユーザーが `banned` と `DELETE` の権限を持つ)。
- メール確認と承認を待つ申請中のアカウントは、ユーザーの一覧に出ず、そこでは操作できない。承認と却下は、「Requests」の画面(下の「登録、メール確認、承認と却下」)でする。
- ユーザーの削除は、アカウント、設定、全アップロードとファイルを消し、元に戻せない。途中で DB が失敗したら、相手は BAN されたまま残る。もう一度削除すると、続きから終わる。
  行を消したあとで、ディレクトリ(`uploads/<md5(id)>`、`thumbnails/<md5(id)>`)を丸ごと消すので、行のないファイルも消える。ディレクトリを消せなくても応答は成功で、`could not delete` の警告が出る。
  消せなかったときは、警告に出たディレクトリを手で消す。
  行が消えたのに応答がエラーだったとき(DB が切れた、など)は、その削除のフォームをもう一度送ると(ブラウザの再送信)、行がもうないので 404 になり、残ったディレクトリを消して `was already gone` の警告を出す。
- BAN も解除も、相手のセッションをすべて消す。解除しても、元のセッションは戻らない。BAN された人のファイルは、配信されない。
- 管理者が、ほかの人のアップロードの一覧を開くと、表示した画像が、閲覧数に加わる(同じ接続元と名前は 60 分に 1 回)。
- 操作は info、拒否は warn で、`audit` の行に残る(`event=user_banned user=5 ip=203.0.113.5 target=6 target_name=name`、`event=admin_refused user=5 ip=203.0.113.5 target=1 action=ban`。上の「ログ」)。拒否の記録は書き込み(POST)だけで、確認画面を GET で開いて断られたときは残らない。ユーザー名は 1 行に収まる形にエスケープして出し、メールアドレスは出さない。
- 本番の前提(`docs/cutover.md` の第 1 節): `uploads` と `preferences` の、`users` への外部キーが `ON DELETE CASCADE` であること。

### パスワードのリセット(`/password/email`)

- `APP_URL` と `MAIL_HOST` を設定したときだけ、zup の画面がある(なければ `/password/…` は 404。ログイン画面の「Forgot Password」と「Register」のリンクは出たままなので、押すと 404 になる)。
- **`SELECT, INSERT, DELETE ON password_resets` の権限が要る。** テーブルは、旧 Laravel のマイグレーションのもの(`email`、`token`、`created_at`)を使う。
- リンクは 60 分、1 回だけ使える。DB には、トークンの SHA-256 だけを入れる。旧 PHP が出したリンクは zup では使えず、zup のリンクは旧 PHP で使えない。同じリンクで同時に 2 回送ると、パスワードを変えるのは片方だけで、もう片方は 404。トークンの削除とパスワードの更新は 1 つのトランザクションなので、どちらかだけが済むことはない(`users` と `password_resets` が InnoDB であることが前提。MyISAM のテーブルでは巻き戻らない。移行前に `SHOW TABLE STATUS` の `Engine` で確かめる)。
- `password_resets.created_at` は `TIMESTAMP` で、DB のセッションのタイムゾーンを通して読み書きする(アップロード日時と同じ。`docs/cutover.md`)。夏時間のあるタイムゾーンでは、時刻が戻る 1 時間の間に出したリンクが、年に一度、最大 1 時間長く使える。DB を UTC で動かせば起きない。
- 依頼の応答は、アカウントの有無にかかわらず同じ。同じアドレスには 1 時間に 3 通まで(超えても応答は同じ)。依頼と設定の投稿は、接続元ごとに、それぞれ 1 分に 5 回まで(超えると 429)。
  数はメモリにあり、再起動で消える。アドレスごと(と接続元ごと)の表は 10,000 件までで、満杯で期限切れもないときは、最も古い記録を消して新しいアドレスを数える(消された側は数え直しになる)。別々のアドレスを 1 時間に 10,000 件依頼されると、その前に数えていたアドレスは、また 3 通まで受けられる。依頼は接続元ごとに 1 分 5 回までなので、これには、たくさんの接続元が要る。
- 検査に通らないアドレス(非 ASCII など。設計の第 4.1 節)のアカウントは、リセットを依頼できない(422)。
- アカウントのあるアドレスの依頼は、DB への書き込みが 2 回多いので、応答が少し遅い。応答の時間から、アカウントの有無を推測される余地が残る(上の回数制限で、数える回数は絞られる)。直すなら、書き込みとメールを待ち行列に渡して、応答を先に返す形になる。
- **リンクの URL にトークンが入る。前段のプロキシ(Traefik、nginx)のアクセスログに、`/password/reset/<トークン>` が残る。** ログを読める人は、有効な 60 分の間にそのリンクを使えるので、ログの閲覧者を絞るか、このパスを記録しない設定にする。zup のログには、トークンもメールアドレスも出さない(IP アドレスは出る)。
- 設定に成功すると、そのユーザーの zup のセッションはすべて消え、`remember_token` を作り直して、旧 PHP の「ログインを記憶」の Cookie も効かなくする。旧 PHP のログイン中のセッションは、消えない。

### 登録、メール確認、承認と却下(`/register`、`/a/users/requests`)

- `APP_URL` と `MAIL_HOST` を設定したときだけ、`/register` がある(なければ 404)。`/register/verify/{code}` は、さらに `REQUIRE_EMAIL_VERIFICATION=true` のときだけ、`/a/users/requests` と承認、却下は、`REQUIRE_USER_APPROVAL=true` のときだけある(それ以外は 404)。
- **`INSERT` と `UPDATE` の権限が要る**(上の「DB ユーザー」の `-- Web UI(2d-3)`)。
- 最初のユーザー: `users` が空のとき、最初の登録は、管理者になり、確認も承認も要らず、すぐにログインする(メールは送らない)。ほかの登録は、設定に従って、確認と承認を待つ。最初のユーザーの番号は、(失敗した登録が番号を使い切っていても)必ず 1 にする。そのため、`users` への INSERT の権限に `id` が入っている。
  空の `users` に 2 件の登録が同時に来ると、片方がデッドロックで戻されて失敗することがある(その人は、エラーの画面から、もう一度登録できる)。管理者が 2 人になることはない。この規則は、登録の文の読み取り側が取るロックに頼るので、zup は登録のトランザクションだけ `REPEATABLE READ` に固定する(サーバーの既定が `READ COMMITTED` でも守られる)。実 DB で、同時の登録を繰り返して確かめた(MariaDB 10.6 と 10.11。既定が `READ COMMITTED` の場合も)。**MySQL 8 と MariaDB 11.4 では未検証。** 本番がそれらなら、`scripts/test-db.sh` の `ZUP_TEST_MYSQL_IMAGE` で、`zig build test-db` を流してから使う。
- 確認のメールのリンクは、GET で開いた時点で確認になる(旧 PHP と同じ)。メールの検査やプレビューが先にリンクを開くと、本人より先に確認される。本人が開くと 404 になるが、アカウントは確認済みなので、そのままログインできる(承認が要るなら、承認を待つ)。HEAD と POST では確認されない。
  確認のリンクは、誰もログインさせない(ログイン中の人のセッションも変わらない)。確認した人は、ログイン画面からログインする(承認待ちは、ログイン画面に「承認はまだ」と出る)。
- honeypot と最短時間: 隠し欄が埋まっている、フォームを出してから 5 秒未満、署名が不正、24 時間を超える、のいずれかの登録は、理由を伝えずに 422 で断る(ログには `event=register_refused` の行が出る。`reason` は、隠し欄が `honeypot`、ほかは `form` で、ほかに書くのは接続元だけ)。
  署名の鍵はプロセスごとに作る。**再起動すると、その前に開いたフォームは断られる**(開き直せばよい)。
- 回数制限: 登録の投稿は、接続元ごとに 1 分に 5 回まで(超えると 429 と `Retry-After`)。パスワードの検証(bcrypt)の前に数え、断った投稿も数える。数はメモリにあり、再起動で消える。
- 名前と、メールのアドレスの重複は、登録の画面で具体的に伝える(`The name has already been taken.` など)。リセットと違い、登録の仕組み上、避けられない。回数制限が、一覧にされるのを抑える。
- 通知のメール: 新規登録は `OWNER_EMAIL` へ(承認が要るときは、`/a/users/requests` へのリンクつき。確認が要るときは、確認が済んだときに送る)。承認と却下は、申請者へ。却下のメールの IRC の行は、`IRC_CHANNEL` と `IRC_SERVER` の両方があるときだけ。
- 承認と却下: 却下は、アカウントと設定の行を消す(元に戻せない)。メールは、DB の操作が成功したあとに出す。2 人の管理者が同時に承認しても、メールは 1 通。承認の最中に別の管理者が先に承認を済ませたときは、成功として扱い、メールは出さない(あとから押すと、もう申請ではないので 404)。却下の最中に承認か削除が済んでいたときは、404 で、削除もメールもしない。
  ほかの管理者の申請は、番号 1 だけが承認と却下ができる(2c の規則と同じ)。
- ログ(`audit`): 登録は `event=register user=<番号>`(すぐにログインする場合は、続けて `event=login via=register`)、確認は `event=register_confirmed user=<番号>`、承認と却下は `event=user_accepted` と `event=user_rejected`(`user=<管理者> … target=<番号> target_name=<名前>`)。アドレス、確認コード、パスワードは出ない。
- **確認リンクの URL にコードが入る。** 前段のプロキシのアクセスログに、`/register/verify/<コード>` が残る。コードは 1 回で使い切るので、パスワードのリセットほどの危険はないが、ログの閲覧者は絞る。

### キャプチャ(`/register` と `/password/email`。3b)

- 設定は上の「設定」。有効にすると、**訪問者のブラウザが、提供元に接続する**(スクリプトと iframe。reCAPTCHA は Google、Turnstile は Cloudflare、hCaptcha は hCaptcha)。**zup のサーバーも、投稿のたびに、訪問者のアドレス(`remoteip`)を提供元に送って、検証する。** プライバシーの方針と、訪問者への説明に反映する。
- 順序: 登録は、回数制限、honeypot、最短時間、形式の検査、**キャプチャ**、名前とメールの重複、bcrypt。リセットの依頼は、回数制限、メールの形式、**キャプチャ**、リンクのメール。キャプチャを通らない投稿は、名前やメールの存在を教えず、bcrypt も動かさない。形式の誤りで断る投稿は、提供元に問い合わせない(トークンは 1 回しか使えない。有効期間は、reCAPTCHA が 2 分、Turnstile が 300 秒、hCaptcha が 120 秒)。
- 失敗: トークンがない、空、4096 バイトを超える、または提供元が「通さない」と言った: 422 `A valid captcha is required.`(旧と同じ文言)。提供元に届かない、5 秒で終わらない、HTTP が 200 でない、JSON でない: **503 `The captcha could not be checked. Please try again in a moment.` で、通さない**(ボットが検証を邪魔できても、キャプチャが外れないように)。どちらも、入力のしなおしは、新しいウィジェットで。
- **提供元が止まると、登録とリセットの依頼ができなくなる**(既存のユーザーのログインとアップロードには、影響しない)。すぐに外すには、`CAPTCHA_PROVIDER=none` にして、再起動する。
- ログ(`warn`): `captcha: a token was refused for <接続元>: <error-codes>`、`captcha: the provider could not be asked (<理由>), for <接続元>`、`captcha: the provider answered with status <N>, ...`。応答が使えないときの 503 は、理由ごとに、`captcha: the answer of the provider is not JSON, for <接続元>`、`... is not an object`、`... has no success`、`the success of the provider is not a boolean` のいずれかが出る。トークンがない、空、長すぎる投稿は、`warn` の行を出さず、`audit` の `register_refused` / `password_reset_refused`(`reason=captcha`)に残る。提供元に問い合わせられないときや応答が使えないときは、同じ event の `reason=captcha_unavailable` になる。`error-codes` に `invalid-input-secret` や `missing-input-secret` が出たら、運用の設定の誤り(秘密鍵)。**秘密鍵、トークン、提供元の応答の本文は、ログに書かない。**
- 提供元のスクリプトに SRI(`integrity`)は付けない(提供元が更新し続けるため)。代わりに、CSP で、この 2 つのページにだけ、提供元のホストだけを許す。スクリプトが乗っ取られると、この 2 つのページが影響を受ける(ログイン後の画面は、CSP が許さないので、受けない)。
- JavaScript が無効なとき: ウィジェットが出ず、`<noscript>` が理由を伝える。投稿は 422 になる。

## ファイルの権限(旧 PHP が作ったファイルを扱い、戻せるようにするために必要)

- zup が作るファイルとディレクトリは、PHP(UI からの削除)と nginx(x-accel)からも触れる必要がある。
- zup の画面からの削除(2b)では、逆に、PHP が作ったファイルを zup が消す。親ディレクトリへの書き込みが要るので、PHP と同じユーザーで動かすか、PHP が作るディレクトリにもグループの書き込みがあることを確認する。
- 共有グループ `upste` を作り、zup、PHP-FPM のユーザー、nginx のユーザーを入れる。
- `deploy/zup.service` の `UMask=0007` により、zup が作るディレクトリは 0770、ファイルは 0660 になる。
- 既存のディレクトリも `chgrp -R upste` と `chmod -R g+rwX`、`find -type d -exec chmod g+s {} +` で揃える。

## 一時ファイル

アップロードは `STORAGE_PATH/tmp/` に書いてから所定の場所へ `rename` する。クラッシュで残った一時ファイルは、
zup が起動時に、1時間より古いものを削除する。JPEG と PNG は、付加情報を除いたコピーを、受け取った一時ファイルの名前に `.clean` を付けて作り、できたら受け取ったほうを消してから移す(同じ `tmp/` の中なので、掃除の対象も同じ)。

## テスト

```
mise install
# DB 層と本番バイナリのビルドには、いずれも -Dmariadb-include / -Dmariadb-libdir が要る場合がある(上の節)。
zig build test                       # 単体テスト(DB 不要)
zig build test-image                 # 画像ワーカー(実際の画像ライブラリと seccomp。Debian と Ubuntu では -Dimage-include=… を付ける)
zig build dev-build && scripts/smoke.sh     # HTTP 層(メモリ上の偽 DB)
scripts/test-mail.sh start           # 使い捨ての Mailpit(docker)3 台。SMTP の結合テストの受け手
zig build test-mail                  # SMTP の結合テスト(平文、STARTTLS、暗黙の TLS、認証、検証の失敗)
scripts/test-mail.sh verify          # 受け手に何が届いたか(届いてはならないものが届いていないか)。reset のあとに test-mail を 1 回だけ実行してから
scripts/test-captcha.sh start        # キャプチャの提供元の偽物(scripts/fake-siteverify.py。python3 が要る)
zig build test-captcha               # 提供元の呼び出し(libcurl)の結合テスト。タイムアウトの確認で 5 秒かかる
scripts/test-db.sh start             # 使い捨ての MySQL(docker)
zig build test-db                    # DB 層
zig build --release=safe && scripts/e2e.sh   # 本番と同じ ReleaseSafe のバイナリ + 実 MySQL
scripts/test-db.sh stop
scripts/test-mail.sh stop
scripts/test-captcha.sh stop
```

`ZUP_TEST_MYSQL_IMAGE=mariadb:11.4 scripts/test-db.sh start` のように、ほかのサーバーでも試せる。

## 配信レスポンスのヘッダ(実測、nginx 1.30.9)

- `Content-Type` が `text/plain` に固定される拡張子は、zup(`src/download.zig` の `contentTypeFor`)と nginx の `types`(`deploy/nginx.conf.example`)の**両方**に同じ一覧がある。片方に足したら、もう片方にも足す。
- nginx は、`X-Accel-Redirect` への応答の `Content-Type` を、バックエンド(zup)の値のまま採用する(zup が付けた場合)。zup が付けない拡張子は、nginx の `types` で決まる。`mime.types` と `types` の重複は、nginx の警告(`duplicate extension`)が出るだけで、後の定義が優先される。
- `Content-Security-Policy: sandbox` は、PDF・動画・音声以外に付く(zup の `src/download.zig` の `sandboxed` と、nginx の `map $zup_csp`)。`X-Accel-Redirect` を使わない構成で nginx を前段に置くと、同じヘッダが2つ付くが、害はない。Chrome 159 では、`.html` `.xhtml` `.svg` のスクリプトは実行されず、`.png` `.pdf` `.mp4` `.mp3` は表示・再生できた(PDF と動画に付けても同様。除外は他のブラウザへの保険)。Firefox 162 では、`.html` `.svg` `.png` は `sandbox` の効いた状態(origin が `null`)でテキストか画像として表示され、`.pdf` `.mp4` も表示・再生できた(2026-12-20。`.mp3` は未確認)。Safari は未検証。確認:
  `curl -k -sD - -o /dev/null --resolve a.example.com:443:127.0.0.1 https://a.example.com/<name>.xhtml | grep -i -E 'content-type|content-security'`
