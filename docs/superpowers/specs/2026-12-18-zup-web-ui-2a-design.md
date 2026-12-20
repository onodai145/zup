# zup 第2a段階(認証・セッション・アカウントのトップ)設計仕様書

- 日付: 2026-12-18
- 対象: 第2段階(Web UI)のうち、2a「認証とセッションの土台」。
- 親の仕様: `2026-12-18-zup-core-design.md`(コア仕様)、`2026-12-18-zup-docker-design.md`(Docker 仕様)。この文書は、コア仕様の第10節(セキュリティ)、第12節の bcrypt の未解決事項、第7.4節(ビューカウンタ)の一部を**拡張**する。
- 状態: 承認済み(実装計画: `docs/superpowers/plans/2026-12-18-zup-web-ui-2a.md`)

## 1. 目的と範囲

コア仕様の第2段階(Web UI)は1つの仕様には大きいので、次の4つに分けて、それぞれ仕様、計画、実装を回す。

| 段階 | 内容 |
|---|---|
| **2a(本書)** | ログイン、ログアウト、セッション、CSRF 対策、ログイン試行の制限、アカウントのトップ(ブラウザからのアップロード)、所有者の閲覧を数えない処理、画面の土台(HTML の出力、アセット) |
| 2b | アップロード一覧と削除、API キーの再発行、設定、FAQ とスクリプトの配布 |
| 2c | 管理画面(ユーザーの BAN・解除・削除、承認・却下、アップロード一覧) |
| 2d | メール(SMTP)、登録、メール確認、パスワードリセット、通知。**登録は、確認メールと管理者への通知メールと一体なので 2d に入れる** |

### 本番の設定(利用者から聞いた値)

`REQUIRE_USER_APPROVAL=true`、`REQUIRE_EMAIL_VERIFICATION=true`。このため、新規登録と承認は、2d と 2c ができるまで旧 PHP のままにする(後述の共存)。2a の時点で zup にログインできるのは、**すでに登録・確認・承認が済んでいるユーザー**。

### 非目標(2a)

- 登録、メール確認、パスワードリセット、メールの送信(2d)
- アップロードの一覧・削除、API キーの再発行、設定、FAQ(2b)
- 管理画面(2c)
- 「Remember me」(メモリ保存のセッションは、再起動で消えるので、約束できない)
- reCAPTCHA、honeypot(第3段階)
- 画面のホストを分ける構成(旧 uPste の `COOKIE_DOMAIN`)。**画面は、ファイルの URL と同じホスト(単一ドメイン)だけを対象にする**
- Web フレームワーク、テンプレートエンジンの導入
- DB スキーマの変更(新しいテーブルを作らない)
- PHP のセッションとの共有(Laravel の Cookie 暗号化と、PHP シリアライズ形式のセッションストアへの互換)

## 2. 決定事項

| 項目 | 決定 | 理由 |
|---|---|---|
| セッションの共有 | **しない**。zup の画面は独自のセッションを持つ。最終の切り替えで、全員が1回ログインし直す | PHP との互換(`APP_KEY` による Cookie の暗号化、PHP シリアライズ)は、作業が大きく壊れやすい。得られるのは、ログインし直し1回の回避だけ |
| セッションの保存先 | **プロセスのメモリ**。期限切れの掃除、件数の上限、差し替え口を持つ | 1コンテナ、少人数。再起動でログインし直しになるのは、運用上の不便であって、安全上の問題ではない。署名鍵の管理が要らず、無効化が確実。ビューカウンタのデバウンスと同じ前提 |
| 画面の作り | HTML を Zig のコードで書く。出力は既定でエスケープする | 画面が少なく、テンプレートエンジンの自作は、そのバグが XSS になりうる |
| CSS | **Pico CSS 2.1.1**(MIT)を、リポジトリに取り込み、`@embedFile` で埋め込んで配信する。CDN は使わない | クラスをほとんど書かない素の HTML で整い、JavaScript が要らない。第三者ライブラリを JS なしで使い、厳しい CSP を保てる |
| アップローダ | 自前の小さな JavaScript(Dropzone などは使わない) | 第三者の JS を増やさない |
| 共存の方法 | `UI_BASE_PATH`(共存の間は `/z`)の下に画面を置く。最終の切り替えで空にする | ログインの入口を zup に切り替えると、PHP のままの画面(2b・2c)に PHP のセッションなしで入れなくなる。画面の後ろが揃うまで、パスを分ける |

## 3. 共存(旧 PHP と zup が同じドメインにいる間)

- 共存の間は `UI_BASE_PATH=/z` とする。zup の画面は、`/z/`、`/z/login`、`/z/logout`、`/z/assets/…`。Traefik は、`PathPrefix(`/z/`)` と、`/z`(接頭辞のみ。zup が `/z/` へ 301 する)だけを zup に振る。ルートの `/`、`/login`、`/register`、`/u/…`、`/a/…`、`/password/…` は、これまでどおり PHP。
- 2a の時点で、利用者は `/z/` から**実アカウントで試せる**(ログイン、ブラウザからのアップロード、所有者の閲覧除外)。PHP の画面は何も変わらない。
- 最終の切り替え(2d の後)で、`UI_BASE_PATH` を空にし、`/`、`/login` などを zup に振る。そこで全員が1回ログインし直す。
- Cookie の名前は `zup_session`。旧 PHP の `upste_session` と別名にする(同じドメインに共存するため)。Cookie の `Path` は `/`(所有者の閲覧除外が、ファイルの URL `/abc.png` にも Cookie を要するため)。
- 振り分けの条件は、ファイルの URL(拡張子を含む1階層のパス)と衝突しない。`/z/…` は2階層以上で、`/z` は拡張子を持たない(Docker 仕様 6.1)。
- **共存の間の挙動の差**: 所有者の閲覧除外は、zup でログインしている所有者の閲覧だけに効く(PHP のセッションは zup から見えない)。

## 4. 構成

新しいモジュールは `src/web/` に置く。HTTP 層、アップロード、配信、DB 層の既存の挙動は変えない(配信への所有者除外の追加を除く)。

| ファイル | 役割 |
|---|---|
| `html.zig` | HTML を書き出す Writer。`text()` と属性値は既定でエスケープ(`& < > " '`)。エスケープしない出力は `raw()` と明示したときだけ |
| `pages.zig` | 画面(ログイン、アカウントのトップ、エラー)と共通レイアウト。UI の言語は英語(旧 uPste と同じ) |
| `assets.zig` | Pico CSS、自前の CSS・JS、favicon の埋め込みと配信(`ETag`) |
| `session.zig` | セッションの保管庫(メモリ)。差し替え口を持つ |
| `password.zig` | パスワードの検証、ハッシュの作成、cost の判定、指紋(旧 `auth.zig` の前半) |
| `throttle.zig` | ログイン試行の制限(旧 `auth.zig` の後半) |
| `csrf.zig` | CSRF トークンの検証、`Origin` の検査 |
| `forms.zig` | `application/x-www-form-urlencoded` の本文と Cookie ヘッダの解析(上限つき) |
| `ui.zig` | ルーティングとハンドラ(ログイン、ログアウト、アカウントのトップ、アセット)。`server.zig` から呼ぶ |

`server.zig` の `handle` が、これまでの判定(`POST /api/upload`、ファイルの配信)の**前に**、`UI_BASE_PATH` の下のルートを判定する。

### DB 層に足すもの

既存と同じダックタイピング。`fake_db.zig`(偽 DB)にも実装する。

- `findUserByEmail(arena, email) !?model.LoginUser`
- `findUserById(arena, id) !?model.LoginUser`
- `updatePassword(id, hash, now) !void`

`model.LoginUser` は、`id`、`name`、`apikey`、`password`(ハッシュ)、`admin`、`enabled`、`banned`、`confirmed`。メールの照合は完全一致(既存の照合順序 `utf8mb3_bin` と同じ。旧 PHP の `where email = ?` と同じ)。

### DB の権限

`docs/ops.md`、`docs/docker.md`、`tests/schema.sql` の DB ユーザーに、列単位の権限を足す。

```sql
GRANT UPDATE (password, updated_at) ON upste.users TO 'zup'@'<host>';
```

zup は、`users` の他の列を書けない。

## 5. セッション

- ID は 32 バイトの乱数(`std.Io` の乱数)を、base64url(パディングなし。43 文字)にして Cookie に入れる。保管庫のキーは、ID の SHA-256 にする(メモリの内容が漏れても、そのまま Cookie に使えないように)。
- セッションの中身: `user_id`(匿名は 0)、CSRF トークン(32 バイトの乱数、base64url)、作成時刻、最終アクセス時刻、パスワードハッシュの指紋(ハッシュの SHA-256)。
- Cookie の属性: `HttpOnly; SameSite=Lax; Path=/`。信頼する接続元からの `X-Forwarded-Proto` が `https` のときは `Secure` も付ける。`Max-Age` は付けない(ブラウザセッションの間だけ)。
- 期限: **アイドル期限 120 分**(`SESSION_LIFETIME`、旧 uPste の `lifetime` と同じ)、**絶対期限 24 時間**(定数)。匿名セッションは **30 分**(定数)。
- 件数の上限: 認証済み 4096、匿名 4096(定数。別枠)。満杯のときは、期限切れを掃除し、それでも空かなければ**同じ枠の中で**最終アクセスが最も古いものを捨てる。匿名セッションの大量作成が、認証済みセッションを押し出さない。掃除は、リクエストの処理中に、一定時間(60 秒)ごとに一度だけ行う。
- ログイン成功のたびに**新しい ID を発行**し、それまでのセッションを破棄する(セッション固定化の対策)。
- 認証が要るリクエストは、Cookie から引いたセッションに対して、**毎回 DB で `findUserById` を引き直し**、(a) ユーザーが存在すること、(b) `confirmed`・`enabled`(それぞれ `REQUIRE_EMAIL_VERIFICATION`・`REQUIRE_USER_APPROVAL` が真のとき)、`banned` でないこと、(c) 保存した指紋と現在のハッシュの指紋が等しいこと、を確かめる。どれかが満たされなければ、セッションを破棄してログインへ戻す。(c) により、PHP 側で行われたパスワードのリセットが、zup のセッションを失効させる。
- ユーザー単位の破棄(`destroyAllForUser`)を持つ(2b・2c が使う)。
- 保管庫は、`create`、`lookup`、`touch`、`destroy`、`destroyAllForUser` の小さな差し替え口(コンパイル時のダックタイピング)を持つ。Redis や DB への差し替えは、将来の別の作業。
- 状態はプロセスのメモリにあるので、**再起動で全セッションが消える**(全員がログインし直す)。

## 6. ログインとログアウト

### GET /login

- すでにログイン済みなら `UI_BASE_PATH/` へ 303。
- そうでなければ、**匿名セッション**を作り(あるいは、有効な匿名セッションがあればそれを使い)、CSRF トークンを入れたフォームを返す。匿名セッションは、ログイン CSRF(攻撃者のアカウントで、被害者を強制的にログインさせる攻撃)の対策のために要る。
- `?msg=loggedout` のような通知は、**固定の許可リスト**(`loggedout`)のキーだけを扱う。入力値をそのまま表示しない。

### POST /login

1. 本文は `application/x-www-form-urlencoded`、**8 KiB まで**(超えたら 413)。フィールドは `email`(255 バイトまで)、`password`(1024 バイトまで)、`csrf`。
2. `Origin` ヘッダがあれば、そのホスト(とポート)が、リクエストの `Host` と一致すること(**スキームは比べない**。TLS を終端するプロキシの背後では、zup から見たスキームが外から見たものと違うため)。不一致、`null`、`http`・`https` 以外のスキームなら 403。ヘッダがなければ通す(トークンの検査は必須)。
3. 匿名セッションが有効で、`csrf` がセッションのトークンと**定数時間で**等しいこと。違えば 403。
4. **ログイン試行の制限**: キーは、小文字にしたメールと、クライアント IP(`proxy.clientAddress` の結果)の組。**60 秒の窓で 5 回**まで(旧 `ThrottlesLogins` と同じ)。超えたら 429 と `Retry-After`(残り秒数)を返し、パスワードの検証をしない。成功したらキーを消す。メモリ上で、件数に上限(10000)を持ち、期限切れを掃除する。
5. `findUserByEmail`。見つからなくても、**起動時に作ったダミーのハッシュに対して、同じ手順で検証を実行**する(ユーザーの有無が時間で分からないように)。ダミーのハッシュの cost は `PASSWORD_HASH_ROUNDS`。
6. パスワードが合わなければ、401 とフォームの再表示(`These credentials do not match our records.`)。試行回数を1つ数える。
7. **パスワードが合ったあとで**、次を順に判定し、満たさなければ 403 とフォームの再表示(メッセージは旧 uPste と同じ文面):
   - `REQUIRE_EMAIL_VERIFICATION` が真で `confirmed` でない: `Your account has not been confirmed. Please check your email for a confirmation code.`
   - `REQUIRE_USER_APPROVAL` が真で `enabled` でない: `Your account has not been approved yet. You will be notified via email when your account status changes.`
   - `banned`: `You have been banned. Contact an admin if you believe that this is an error.`(旧 PHP は、この場合に「承認されていない」のメッセージを出していた。専用のメッセージがあるのに使われていなかったので、zup は専用のものを使う)
8. 保存されたハッシュの cost が `PASSWORD_HASH_ROUNDS` と違えば、新しい cost で再ハッシュして `updatePassword` する(旧 PHP の `needsRehash` と同じ)。**再ハッシュの書き込みが失敗しても、ログインは成功させ**、警告を記録する。
9. 新しい ID で認証済みセッションを作り(匿名セッションは破棄)、Cookie を設定して、`UI_BASE_PATH/` へ 303。**リダイレクト先は固定**で、`next` のようなパラメータを受けない(オープンリダイレクトの対策)。

### POST /logout

CSRF トークンと `Origin` の検査(上と同じ)を通ったら、セッションを破棄し、Cookie を失効させ、`UI_BASE_PATH/login?msg=loggedout` へ 303。**GET では受けない**(旧 PHP の `GET /u/logout` は、CSRF で他人を強制ログアウトできた)。

## 7. パスワード(bcrypt、旧 PHP との互換)

コア仕様 第12節の未解決事項 4 を、次のように解決する(Zig 0.17.1 の `std.crypto.pwhash.bcrypt` のソースを読んで確認した)。

- `strVerify` は、`$2y$` のハッシュを**そのままでは受け付けない**(同じパスワードから `$2b$` で作ったハッシュ文字列と、全体を比べるため)。そこで、検証の前に、保存された文字列の先頭を `$2y$` / `$2a$` から `$2b$` に読み替える。長さが 60 でないもの、`$2a$`・`$2b$`・`$2y$` 以外は、不一致として扱う。
- bcrypt は、72 バイトを超えるパスワードを切り詰める。PHP の `password_hash` も同じで、既存のハッシュは、切り詰めたパスワードから作られている。標準ライブラリは、既定では長いパスワードを事前に圧縮して扱うので、**検証にも新しいハッシュの作成にも `silently_truncate_password = true`** を指定する(指定しないと、72 バイトを超えるパスワードのユーザーが、ログインできなくなる)。
- zup が作るハッシュは、`$2b$` から `$2y$` へ読み替えて保存する(旧 PHP に戻したときに、`password_verify` が通るように)。
- **`$2y$` と `$2b$` が同じ結果になること、PHP が作ったハッシュを zup が検証できること、zup が作ったハッシュを PHP の `password_verify` が検証できること**は、手元の PHP 8.5.13 で双方向に確かめた(コスト 4 と 10、72 バイトを超えるパスワード、UTF-8 のパスワード)。**本番の PHP の版では未確認**(`$2y$` は PHP 5.3.7 から)。テストベクタは `src/web/password.zig` にある。
- 新しい設定 `PASSWORD_HASH_ROUNDS`(既定 10、4〜31。bcrypt の `rounds_log`)。

## 8. CSRF と `Origin`

- CSRF トークンは、セッションごとの乱数(32 バイト、base64url)。フォームの隠しフィールド `csrf` に入れる。検証は定数時間の比較(`std.crypto.timing_safe`)。
- 状態を変えるリクエスト(`POST`)は、すべてトークンを要求する。トークンの検査より先に、`Origin` を検査する(第6節)。
- 認証済みセッションのトークンは、ログイン時に新しく作る(匿名セッションのものを引き継がない)。

## 9. 画面と応答

すべて `UI_BASE_PATH` の下。

| パス | 内容 |
|---|---|
| `GET <接頭辞>`(末尾の `/` なし。`UI_BASE_PATH` が空でないときだけ) | `<接頭辞>/` へ 301 |
| `GET /` | ログイン済みならアカウントのトップ。未ログインなら `/login` へ 303 |
| `GET /login`、`POST /login`、`POST /logout` | 第6節 |
| `GET /assets/<name>` | 埋め込んだアセット。`ETag`(内容の SHA-256)、`Cache-Control: public, max-age=3600`、`If-None-Match` に 304。`X-Content-Type-Options: nosniff` |

- 状態コード: 資格情報の誤りは 401、ログイン試行の制限は 429(`Retry-After`)、CSRF・`Origin`・状態の不備は 403、本文が大きすぎるときは 413、メソッド違いは 405(`Allow`)、接頭辞の下の未知のパスは 404、内部エラーは 500。フォームの本文を読む POST が不正な形式なら 400。
- **本文を読み切らずに返す応答(413、403 の一部、405 など)は、`keep_alive = false` で接続を閉じる**(アップロードの応答と同じ。未読の本文が、次のリクエストとして解釈されるのを防ぐ)。本文を読み切った応答は、接続を再利用してよい。
- 認証が要るページを、未ログインで開いたら、`/login` へ 303(`next` は持たない)。

### アカウントのトップ

ようこそ表示(`SITE_NAME`、ユーザー名)、API キー(読み取り専用の入力欄)、アップロード上限(`PER_UPLOAD_LIMIT`)、サポート連絡先(`OWNER_NAME`、`OWNER_EMAIL`)、旧 uPste と同じ警告文、アップローダ(ファイルの選択とドロップ、進捗、結果の URL 一覧)。

- アップローダは、`upload.js`(自前、外部ファイル)が、同じオリジンの `POST /api/upload`(`UI_BASE_PATH` の下ではない)に、API キーつきの multipart で送る。API キーは、インラインの `<script>` ではなく、HTML の `data-` 属性に入れて、`upload.js` が読む(CSP でインラインスクリプトを禁止するため)。
- JavaScript が無効のときは、`<noscript>` の素のフォームが `/api/upload` に直接送る。応答は JSON がそのまま表示される(簡素な縮退。2b 以降で見直す)。

## 10. レスポンスのヘッダ(画面のみ)

- `Content-Security-Policy: default-src 'none'; style-src 'self'; script-src 'self'; img-src 'self' data:; connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'`(`img-src` の `data:` は、Pico CSS が CSS の中のアイコンに `data:` の URI を使うため。実装時にブラウザで違反が出ないことを確認する)
- `X-Content-Type-Options: nosniff`、`Referrer-Policy: same-origin`、`X-Frame-Options: DENY`。(`no-referrer` は使わない。ブラウザは、このポリシーのページからの同一オリジンのフォーム送信に `Origin: null` を付けるので、第8節の検査で、誰もログインできなくなる。`same-origin` なら、外部のサイトへは何も送らない。)認証が要るページ(とログインフォーム)は `Cache-Control: no-store`。
- **単一ドメインの注意**: ファイルの配信と画面が同じオリジンにある。アップロードされた HTML などが同じオリジンで実行されると、画面の CSRF トークンを読めてしまう。このため、コア仕様 第10節の対策(実行され得る種類を `text/plain` に固定、`nosniff`、nginx や Traefik での `Content-Security-Policy: sandbox`)を、**画面を出す環境では必須**とする。Cookie は `HttpOnly`。

## 11. 所有者の閲覧除外(コア仕様 第7.4節の拡張)

配信(`GET /{name}`)で、`zup_session` の Cookie が有効な**認証済み**セッションを指し、その `user_id` がアップロードの所有者と等しければ、閲覧数を数えない。セッションは**読み取りだけ**(最終アクセスを更新しない。ファイルへのリンクで、セッションを延命させない)で、DB を引かない。

## 12. 設定(新規)と運用

| 変数 | 既定 | 意味 |
|---|---|---|
| `UI_BASE_PATH` | 空 | 画面のパスの接頭辞。空、または `/` で始まり `/` で終わらない `[A-Za-z0-9_-]` の1階層(`/z` など)。不正なら起動時に `InvalidSetting`。**空以外のときは、そのパスの下だけ画面になる** |
| `PASSWORD_HASH_ROUNDS` | `10` | bcrypt の cost(4〜31) |
| `SESSION_LIFETIME` | `120` | セッションのアイドル期限(分、1〜1440) |
| `SITE_NAME` | `uPste` | 画面のタイトルとヘッダ |
| `OWNER_NAME` / `OWNER_EMAIL` | `Me` / `me@example.com` | アカウントのトップのサポート連絡先 |

- `UI_BASE_PATH` の画面は、**`UPLOAD_URL` のホストに一致する `Host` のリクエストだけ**に応答する(単一ドメイン)。
- `deploy/docker/compose.example.yml` に、zup のルーターとは別に、画面用のルーター(`PathPrefix(`/z/`)` と `Path(`/z`)`)の例を足す。**Traefik の書式は版に依存し、未検証**。
- `docs/ops.md`、`docs/docker.md`、`deploy/zup.env.example`、`deploy/docker/zup.env.example` に、新しい設定と DB の権限を書く。

## 13. アセットの取り込み

- Pico CSS 2.1.1(MIT、依存なし。npm の公式レジストリで版・ライセンス・依存の有無を確認した)の `pico.min.css` と `LICENSE` を、`src/web/assets/` に置く。**版、取得元、SHA-256 を `src/web/assets/README.md` に記録し**、取り込み時に、公式の配布物(npm の tarball)から取り出して値を照合する。更新の手順も同じ場所に書く。
- 自前のファイル: `app.css`(Pico の上の最小の上書き)、`upload.js`、`favicon.svg`(旧 uPste のものは、ライセンスを確認せずには流用しない。独自の簡素なものを作る)。
- `@embedFile` でバイナリに埋め込む(単一バイナリのまま)。

## 14. テスト

- **単体**: HTML のエスケープ(本文と属性、5文字)、セッションの保管庫(期限、上限、匿名と認証済みの枠、ユーザー単位の破棄、キーが ID の SHA-256 であること)、CSRF の比較、bcrypt(`$2y$` の検証、72 バイトの切り詰め、cost の判定、`$2y$` での出力、壊れた形式の拒否)、ログイン試行の制限(窓、成功での解除、上限)、フォームと Cookie の解析(上限、パーセントデコード、重複した Cookie 名)、`UI_BASE_PATH` の検証、設定。
- **ハンドラ(偽 DB)**: ログインの成功と失敗、ユーザー不在でもダミーの検証を走らせること(呼び出しの回数で確かめる)、BAN・未確認・未承認、試行の制限、CSRF と `Origin`、セッション固定化(ID が変わる)、パスワードの変更でセッションが失効する、ログアウト、所有者の閲覧除外。
- **実バイナリ(MySQL の e2e)**: 上のうち、Cookie を含む流れ。DB に `$2y$` のハッシュを持つユーザーを入れる。
- **PHP との相互確認**(実装時に手元で。双方向): PHP が作った `$2y$` のハッシュで zup にログインできる。zup が書き込んだハッシュを `password_verify` が受け付ける。72 バイトを超えるパスワードでも同じ。
- **ブラウザ(Chrome)**: ログイン、アップロード、ログアウトを通し、CSP の違反が出ないことを確認する(第1段階の実機確認と同じ手法)。
- **CI**: 既存のジョブに足す(ジョブ名は変えない)。コンテナのスモークテスト(`scripts/docker-smoke.sh`)に、ログインの流れを足す。

## 15. 未検証とリスク

| 項目 | 状況 |
|---|---|
| `$2y$` と `$2b$` が同じ結果になること、PHP との双方向の互換 | 手元の PHP 8.5.13 で双方向に確認済み。**本番の PHP の版では未確認** |
| Pico CSS が、`default-src 'none'` の CSP(`img-src data:` を含む)で、違反なく表示されること | 未検証。実装時にブラウザで確認する |
| Firefox・Safari での画面と CSP | 未検証(第1段階と同じ) |
| Traefik の `PathPrefix` での振り分けの書式 | 未検証(版が不明) |
| セッションの上限値(認証済み 4096、匿名 4096)が、実負荷で適切か | 実負荷では見ていない。定数なので、必要になれば設定に出す |
| ログイン時の bcrypt が、接続ごとのタスク(スレッド)で動くことの負荷 | 試行の制限(60 秒に 5 回)とリバースプロキシのレート制限に頼る。実測は実装時 |
| 再起動でセッションが全部消えること | 仕様(許容)。運用文書に書く |
| `UI_BASE_PATH` を空にする最終の切り替えの手順 | 2d の後に別途書く(2a では、接頭辞つきで動くことだけを保証する) |

## 16. 検討して採らなかった案

- **PHP とセッションを共有する**: Laravel の Cookie 暗号化とセッションストアの互換が必要で、作業が大きい割に、得られるのはログインし直し1回の回避だけ。
- **署名つき Cookie(サーバー側の状態なし)**: ログアウトしても、盗まれた Cookie が期限まで有効。署名鍵の管理と、トークン形式の自作の落とし穴が増える。
- **DB に新しいテーブルを作る**: 再起動をまたげるが、既存スキーマへの追加が要り、旧 PHP との共存の手順に DDL が増える。
- **Web フレームワーク(Tokamak、Jetzig/Zmpl など)**: Zig 0.17 への対応が流動的(2026-12 時点で、Zmpl の 0.17 対応は依存先の更新待ち)。第1段階の HTTP 層の作り直しになる。画面は 4 種類程度。
- **Bootstrap 3 と Dropzone の取り込み**: 保守が終わっており、第三者のコードが増え、CSP が緩くなる。
- **テンプレートファイルとエンジンの自作**: エスケープの文脈(本文、属性)を扱うエンジンのバグが、そのまま XSS になる。
- **最初から `/login` を zup に切り替える**: PHP のままの画面(2b・2c)に、PHP のセッションなしで入れなくなる。
