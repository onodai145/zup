# zup 第2d段階(メールと登録)設計仕様書

- 日付: 2026-12-21
- 対象: 第2段階(Web UI)のうち 2d。
- 親の仕様: `2026-12-18-zup-web-ui-2a-design.md`(2a 仕様)、`2026-12-20-zup-web-ui-2b-design.md`(2b 仕様)、`2026-12-20-zup-web-ui-2c-design.md`(2c 仕様)、`2026-12-18-zup-core-design.md`(コア仕様)。この文書は、2c 仕様までの DB の権限を**拡張**し、2c 仕様が「2d で移す」とした項目(承認と却下、申請の件数)を引き受ける。
- 状態: 承認済み(2026-12-21)。実装計画: 2d-1 `docs/superpowers/plans/2026-12-21-zup-web-ui-2d-1.md`、2d-2 `docs/superpowers/plans/2026-12-22-zup-web-ui-2d-2.md`、2d-3 `docs/superpowers/plans/2026-12-23-zup-web-ui-2d-3.md`、2d-4 は文書だけなので計画書を置かない(`docs/cutover.md` の第 8 節、`docs/docker.md` の「最終の切り替え」、`deploy/nginx.conf.example`、`deploy/docker/compose.example.yml`)

## 1. 目的と範囲

旧 PHP に残っているメール関係の画面を zup に移す。成功の条件は、**旧 PHP を通さずに、登録から、メール確認、承認、ログイン、パスワードリセットまでが zup だけで一巡する**こと。

### 範囲

- メールの送信(SMTP。libcurl を使う)
- 登録(`/register`)、メール確認(`/register/verify/{code}`)
- パスワードのリセット(`/password/email`、`/password/reset/{token}`)
- 登録申請の一覧、承認、却下(`/a/users/requests` ほか)と、管理画面のナビの件数
- API キーの再発行の通知メール(2b の再発行に足す)
- 登録とリセットの依頼への濫用対策(honeypot、投稿の最短時間、回数制限)
- 最終の切り替え(`UI_BASE_PATH` を空にする)の手順書。切り替えそのものは、この段階の作業に含めない。

### 実装の分け方

この仕様は大きいので、4 つの計画と PR に分ける。2d は、設定するまで無効なので、段階ごとに main へ入れても安全。

| 計画 | 内容 | 仕様の節 |
|---|---|---|
| 2d-1 メールの基盤 | 設定、メールの組み立て、待ち行列とワーカー、libcurl の配送、ビルドと Docker と CI、Mailpit での結合テスト、API キー再発行の通知 | 3、4、10(API キーの再発行)、13(メール)、14(基盤)、16(基盤)、18 |
| 2d-2 パスワードリセット | `password_resets`、トークン、アドレスごとの制限、画面、セッションの破棄 | 5、8、11(制限)、12(トークン) |
| 2d-3 登録と承認 | 登録、メール確認、honeypot と最短時間、承認と却下、ナビの件数 | 6、7、9、11、12(登録と承認) |
| 2d-4 文書 | 切り替えの手順書、README と運用文書 | 15 |

### 含めないもの

| 項目 | 理由 |
|---|---|
| reCAPTCHA | 第3段階に置く。外部のスクリプトを使わない方針(CSP)に反する |
| 確認メールの再送 | 旧 uPste にない。届かなければ、管理者がユーザーを削除して、登録し直してもらう |
| メールの永続化と再送 | 満杯や SMTP の障害でメールを失うことを受け入れる(第17節) |
| HTML のメール、添付、DKIM | 旧 uPste のメールは、どれもプレーンテキスト。署名は中継側の仕事 |
| 管理者への例外メール(`emails.admin.exception`) | zup は、エラーをログに出す |
| メールアドレスの変更、パスワードの変更(ログイン中) | 旧 uPste にない |

## 2. 決定事項

| 項目 | 決定 | 理由 |
|---|---|---|
| メールの送り方 | libcurl の SMTP(`smtp://` と `smtps://`) | STARTTLS、AUTH、本文の整形が実装済みで、長く使われている。自前の SMTP は、TLS 周りと注入の誤りを自分で背負う |
| 配送を待つか | 待たない。待ち行列とワーカーが送る | SMTP の遅延や障害が、画面の応答に及ばない。旧 uPste の `Mail::queue` と同じ |
| メールのリンクの根拠 | 設定 `APP_URL` と `UI_BASE_PATH` だけ。リクエストの `Host` は使わない | `Host` を偽って、リセットのリンクを別のホストへ向ける攻撃(Host ヘッダ注入)を防ぐ。旧 PHP は `Host` から作る |
| 画面を有効にする条件 | `APP_URL` と `MAIL_HOST` の両方があるときだけ | 設定するまで、2c までの動き(登録などは旧 PHP)のまま。段階的に切り替えられる |
| リセットの応答 | アカウントの有無にかかわらず、同じ画面と同じ文面 | アカウントの有無を調べる手段にさせない。旧は「見つからない」と返す |
| リセットのトークンの保存 | SHA-256 のハッシュ(旧は生の値) | `password_resets` の読み取りだけで、リセットを乗っ取られない |
| 名前の文字 | ASCII の英数字のみ | Zig の標準ライブラリに Unicode の文字種の表がない。旧は Unicode の文字と数字 |
| パスワード | 8 文字以上、72 バイト以下 | 旧は 6 文字以上。bcrypt は 72 バイトを超えた分を無視するので、黙って切り詰めず拒否する |
| 承認待ちの人へのセッション | 作らない | 2a の「ログインに成功した人だけがセッションを持つ」と揃える。旧は、ログインさせてから拒否した |
| 最初の1人 | 登録と同時に管理者、確認済み、承認済みにし、ログインさせる。メールは送らない | 旧と同じく管理者になる。通知は意味がない |

## 3. 設定

旧 uPste と同名のものは、同じ意味で使う。

| 変数 | 内容 | 既定 |
|---|---|---|
| `APP_URL`(新規) | メールのリンクの根拠。`https://host[:port]`(パスなし、末尾の `/` は除く)。`http://` は、ループバック以外だと起動時に警告する | なし(なければ 2d は無効) |
| `MAIL_HOST` | SMTP サーバー | なし(なければ 2d は無効) |
| `MAIL_PORT` | ポート | `587` |
| `MAIL_ENCRYPTION` | `tls`(STARTTLS を必須。使えなければ送らない)、`ssl`(暗黙の TLS、`smtps://`)、`null` または空(暗号化なし。起動時に警告する) | `tls` |
| `MAIL_USERNAME`、`MAIL_PASSWORD` | 認証。どちらも空なら、認証しない。ユーザー名が空でパスワードだけがあるのは、設定の誤りとして起動を拒む。`null`、`(null)`、空は、未設定として扱う | なし |
| `MAIL_FROM` | 送信元のアドレス。2d が有効なら必須。第4節の検査に通ること | なし |
| `MAIL_CA_FILE`(新規、任意) | 検証に使う CA 証明書のファイル(私設の認証局、テスト用) | システムの CA |
| `SITE_NAME`、`OWNER_EMAIL`、`IRC_CHANNEL`、`IRC_SERVER` | 既存、または旧と同じ。却下のメールの IRC の文は、両方があるときだけ | |

証明書とホスト名の検証は、常に有効にする。無効にする設定は作らない。`MAIL_PASSWORD` は、ログにも、エラーにも出さない。

`APP_URL` と `MAIL_HOST` は、片方だけなら起動時に拒否する(設定の誤りを見落とさない)。

2d が無効のとき、この仕様の画面(`/register`、`/register/verify/…`、`/password/…`、`/a/users/requests`、`/a/users/{id}/accept`、`/a/users/{id}/reject`)は 404 を返す。ログイン画面の「登録」と「パスワード忘れ」のリンクは、**今の旧 PHP へのリンク(`UI_BASE_PATH` の接頭辞なし)のまま残す**(2c までと同じ動き)。2d が有効なときだけ、`UI_BASE_PATH` の下の zup の画面へのリンクに替える。2d-2 の時点では、登録の画面がまだないので、「登録」のリンクは、2d が有効でも旧 PHP のまま(2d-3 で替える)。有効でも、旧と同じく、`/register/verify/…` は `REQUIRE_EMAIL_VERIFICATION=true` のときだけ、承認の画面は `REQUIRE_USER_APPROVAL=true` のときだけ存在する(それ以外は 404)。

## 4. メール送信

三つの部品に分ける。それぞれ単独でテストできる。

### 4.1 メッセージの組み立て(`mail_message`)

- 宛先、件名、送信元の表示名は、1 行に限る。`\r`、`\n`、NUL を含む値は、組み立ての段階で拒否する(ヘッダ注入の防止)。
- 件名は、固定の ASCII の文字列だけ(第10節の表)。
- 本文は UTF-8 のプレーンテキストを base64 にして、`Content-Transfer-Encoding: base64`、`Content-Type: text/plain; charset=utf-8` で送る(名前に ASCII 以外が入っていても、行頭の `.` があっても、壊れない)。行は 76 文字で折り、改行は CRLF にする。
- `From` は `"{SITE_NAME}" <{MAIL_FROM}>`。表示名は、`"` と `\` を含まない、印字できる ASCII のときだけ付ける。そうでなければアドレスだけにする。`Date` は RFC 5322 の形式、`Message-ID` は乱数と `MAIL_FROM` のドメインから作る。`MIME-Version: 1.0` を付ける。
- アドレスの検査(宛先と `MAIL_FROM`): ASCII のみ、255 文字以内、`@` が 1 つ、ローカル部が 1 〜 64 文字、ローカル部は RFC 5322 の `atext` と、内側の単独の `.` だけ、ドメインは `.` で区切った 2 つ以上のラベル(英数字とハイフン。各 1 〜 63 文字、ハイフンで始まらず終わらない)。引用符つきのローカル部、コメント、ドメインのリテラルは受け付けない。RFC 5322 より狭い。登録のメールの検査と同じ関数を使う。

### 4.2 待ち行列(`outbox`)

- 上限つき(64 通)。画面の処理は `enqueue` を呼ぶだけで、配送を待たない。満杯のときは、そのメールを捨て、`warn` でログに残す。
- ワーカーは 1 つで、先頭から順に取り出し、配送の関数を呼ぶ。1 通の失敗が、次のメールを止めない。
- 永続化も、再送もしない。プロセスの終了時は、処理中の 1 通を終わらせ、残りは捨てて、件数をログに残す。ただし、zup は SIGTERM を処理しないので、`docker stop` や `systemctl stop` では、この処理は動かず、待ち行列にあるメールは失われる。
- 配送の関数は、差し替えられる。テストでは、記録するだけの関数を差し込む。`Ui(Db)` の型は変えない(UI が持つのは、`outbox` へのポインタ)。

### 4.3 SMTP の配送(`smtp_curl`)

- libcurl の easy API を、ワーカーのスレッドで使う。メール 1 通につき、1 つの easy ハンドル。
- 使えるプロトコルを `smtp` と `smtps` だけに制限する。接続は 10 秒、全体は 30 秒でタイムアウトする。`CURLOPT_NOSIGNAL` を有効にする。プロキシは使わない(`CURLOPT_PROXY` を空にする。環境の `all_proxy` などを、libcurl は SMTP にも使うため)。
- `MAIL_ENCRYPTION=tls` は、STARTTLS を必須にする(`CURLUSESSL_ALL`)。サーバーが対応していなければ、平文にせず、失敗にする(試作で確認済み: `MAIL FROM` を出す前に、戻り値 64 で失敗する)。
- URL は `smtp://{MAIL_HOST}:{MAIL_PORT}/{MAIL_FROM のドメイン}`(`ssl` は `smtps://`)。パスの部分が `EHLO` で名乗る名前になり、これを指定しないと、libcurl は、この機械のホスト名を名乗る。
- 行頭の `.` の二重化(ドット・スタッフィング)は、libcurl が行う。
- 失敗の結果(libcurl のエラーの番号)は、ログに残す(第13節)。送信元と宛先のアドレス以外の、メールの中身は、ログに出さない。

## 5. 画面と経路

経路は `UI_BASE_PATH` の下。「ログイン中」は、2a のセッションがあること。

| 経路 | 内容 |
|---|---|
| `GET/POST /register` | 登録(第6節) |
| `GET /register/verify/{code}` | メール確認(第7節) |
| `GET/POST /password/email` | リセットの依頼(第8節) |
| `GET /password/reset/{token}`、`POST /password/reset` | 新しいパスワードの設定(第8節) |
| `GET /a/users/requests?page=N` | 承認待ちの一覧(第9節) |
| `POST /a/users/{id}/accept` | 承認 |
| `GET/POST /a/users/{id}/reject` | 却下の確認と実行 |

- ログイン中の人が `/register` と `/password/…` を開くと、2a のログイン画面と同じく、アカウントのトップへ 303。
- `GET /a` は、`REQUIRE_USER_APPROVAL=true` かつ 2d が有効のとき、`/a/users/requests` へ 303(旧と同じ)。そうでなければ `/a/users`。
- 管理者のナビに、承認待ちの件数を出す(`REQUIRE_USER_APPROVAL=true` かつ 2d が有効のときだけ)。
- `/a/…` の判定の順序は、2c 仕様の第3節と同じ(未ログインはログインへ、管理者でなければ 404、`POST` は `Origin` と CSRF)。

### ログイン前の `POST` の保護

登録、リセットの依頼、リセットの設定は、2a の改訂(第17節)のログイン画面と同じ方式で守る。`GET` が、ログイン用の Cookie を発行し、その値から HMAC(`LoginKey`)で CSRF のトークンを作る。`POST` は、`Origin` とトークンを確かめる。サーバーは、訪問者ごとに何も保存しない。

## 6. 登録

### 6.1 入力

| 項目 | 規則 |
|---|---|
| `name` | 必須、1 〜 255 文字、ASCII の英数字のみ、重複不可(DB の照合順序に従う。旧の設定 `utf8_bin` では大文字と小文字を区別するので、`Me` と `me` は別の名前になる) |
| `email` | 必須、第4.1節の検査、重複不可 |
| `password`、`password_confirmation` | 一致すること。8 文字以上、72 バイト以下 |
| `my_name`(honeypot) | 空であること。CSS のクラスで隠す(インラインの `style` は、CSP が禁じる) |
| `my_time` | 第11節 |

### 6.2 処理の順序

1. `Origin` と CSRF。
2. 送信元ごとの回数制限(第11節)。bcrypt の費用を使う前に数える。
3. honeypot と最短時間。
4. 入力の検査。名前とメールの重複は、先に調べ、具体的に伝える(登録の仕組み上、避けられない。回数制限で抑える)。
5. パスワードの bcrypt(`PASSWORD_HASH_ROUNDS`)。
6. 1 つのトランザクションで、`users` と `preferences` の行を作る。**最初のユーザーかどうかは、同じ INSERT 文の中で決める**(`admin`、`confirmed`、`enabled` を、`NOT EXISTS (SELECT 1 FROM users)` から作る)。空の DB で 2 件が同時に登録されたときは、どちらも「最初」と判断しうる。**管理者が 2 人できないこと**を、守るべき性質とする。InnoDB が、片方をデッドロックで失敗させる(その人は、エラーの画面から登録し直せる)ことを期待しているが、未確認(第17節)。実 DB のテストで確かめ、守れない場合は、実装計画の段階で、ロックを取る形(`users` を `SELECT ... FOR UPDATE` で数える)に改める。API キーは、2b と同じ生成器で作り、一意制約に当たれば作り直す。確認のコードは、第7節。
7. 同時登録で、名前またはメールの一意制約に当たったら、4 と同じ「すでに使われています」を返す(トランザクションを戻す)。
8. 結果に応じて、メールとメッセージ(下の表)。

### 6.3 結果

| 条件 | 動き |
|---|---|
| 最初のユーザー | セッションを作り、アカウントのトップへ 303。メールなし |
| `REQUIRE_EMAIL_VERIFICATION=true` | 確認のメールを申請者へ。`/login?msg=registered_confirm` へ 303 |
| 確認が要らず、`REQUIRE_USER_APPROVAL=true` | 「新規登録」のメールを `OWNER_EMAIL` へ。`/login?msg=registered_pending` へ 303 |
| どちらも要らない | 「新規登録」のメールを `OWNER_EMAIL` へ。セッションを作り、アカウントのトップへ 303 |

### 6.4 応答とメッセージ

- 検査の失敗は 422 で、フォームを再表示する。名前とメールは残し、パスワードは残さない。
- honeypot に値がある、または 5 秒未満の投稿は、理由を伝えず「もう一度試してください」とだけ返す(422)。
- 回数制限は 429 と `Retry-After`(ログインと同じ)。
- メッセージは `?msg=コード` で渡す(ログイン画面の既存の仕組みに、コードを足す)。**メールアドレスを URL に入れない。**

| コード | 文 |
|---|---|
| `registered_confirm` | Please check your email for a confirmation code. |
| `registered_pending` | Your account request has been successfully registered. You will receive a notification email at the address you gave when an admin accepts or rejects your request. |
| `confirmed_pending` | Your email has been confirmed. Your account has not been approved yet. You will be notified via email when your account status changes. |
| `reset_sent` | If that address belongs to an account, we have sent a link to reset the password. |
| `reset_done` | Your password has been reset. Please sign in. |

## 7. メール確認

`GET /register/verify/{code}`(`REQUIRE_EMAIL_VERIFICATION=true` のときだけ)。

- `code` は 32 文字の英数字。それ以外は 404。コードは、CSPRNG から偏りなく作り(棄却法)、作る前に重複を確かめる。DB には、旧と同じく平文で保存する(`confirmation_code` の列は 32 文字。API キーも平文なので、同じ扱い)。旧 PHP が出したコードも、zup が出したコードも、どちらでも確認できる。
- 該当する行がなければ、404 で「We couldn't find a pending registration with that confirmation code.」(旧と同じ)。
- 成功したら、`confirmed=1`、コードを空にし、`OWNER_EMAIL` へ「新規登録」のメールを送る。
  - **どの場合も、セッションを作らず、今あるセッションも変えない。** リンクは誰にでも送れるので、開いた人をリンクのアカウントにログインさせると、気づかないまま送り主のアカウントで作業させられる。
  - 承認が要らない、または承認済みなら、「Your email has been confirmed. Please sign in.」のページ(200、ログイン画面へのリンクつき)。
  - 承認待ちなら、`/login?msg=confirmed_pending` へ 303。BAN 中の人は `/login` へ 303(ログインを拒む理由は、2a のログインと同じ)。
- 更新は条件つき(`confirmation_code` が一致する行だけ)。同じコードの 2 回目は 404。

## 8. パスワードのリセット

### 8.1 依頼

`POST /password/email`。

- 検査は、メールの形式だけ。形式が不正なら 422。
- 回数制限: 送信元ごと(第11節)。アドレスごとに、1 時間に 3 通まで。アドレスごとの回数は、登録のないアドレスも数え、超えたら、**同じ応答のまま**メールを送らない。
- アカウントがあれば(確認前、承認待ち、BAN 中の人も含める)、そのメールの古いトークンを消し、新しいトークン(32 バイトの乱数を 16 進数にした 64 桁)を作り、SHA-256 のハッシュと時刻を `password_resets` に入れ、メールを送る。
- 応答は、アカウントの有無にかかわらず、`/login?msg=reset_sent` へ 303。トークンを保存できないとき(権限の不足など)も、同じ応答にして `warn` に残す。アカウントのあるアドレスだけがエラーになると、有無が分かるため。

### 8.2 設定

`GET /password/reset/{token}` は、トークンが 64 桁の 16 進数で、ハッシュが `password_resets` にあり、作成から 60 分未満のときだけ、フォームを出す。それ以外は 404 で「This password reset token is invalid.」。フォームは、トークンを隠し欄に持つ(メールアドレスは求めない)。

`POST /password/reset`:

1. `Origin` と CSRF、回数制限。
2. トークンを再び確かめる。無効なら、同じ 404。
3. パスワードの規則(第6.1節)。不正なら 422 でフォームを再表示する(トークンは残す)。
4. 1 つのトランザクションで、このトークンの行を消し(消せなければ、同じリンクを先に使った投稿があったので、3 と同じ 404)、そのメールのトークンをすべて消し、パスワードを更新する(どれかが失敗したら、すべて元に戻る。トークンの削除に失敗した場合の扱いは第12節)。パスワードと一緒に、`remember_token` を作り直す(旧 PHP の `resetPassword` と同じ。変えないと、共存中は、盗まれた「ログインを記憶」の Cookie が、リセット後も旧 PHP で使える)。
5. **そのユーザーのセッションをすべて破棄する**(`destroyAllForUser`)。2a の指紋の検査(パスワードのハッシュが変われば、旧セッションが失効する)に、さらに明示的な破棄を足す。
6. ログインが許される状態(確認済み、承認済み、BAN されていない)なら、新しいセッションを作り、アカウントのトップへ 303。そうでなければ、`/login?msg=reset_done` へ 303。

旧 PHP が出したトークン(生の値)は、ハッシュと一致しないので、切り替えの時点で使えなくなる(有効期間は 60 分なので、影響は短い)。

## 9. 承認と却下

### 9.1 一覧

`GET /a/users/requests?page=N`。「承認を待つ人」は、確認済み(`REQUIRE_EMAIL_VERIFICATION=false` なら問わない)で、`enabled=0` で、`banned=0` の人。古い順で、1 ページの大きさは、見る管理者の設定 `pagination_items`(2c の一覧と同じ)。名前、メール、登録の日時、「Accept」と「Reject」のボタンを出す。メールは文字として出す(`mailto:` にしない)。

2c の一覧の「申請中」の定義(確認前、または承認待ち)は変えない。確認前の人は、この一覧にも、ユーザーの一覧にも出ない。

### 9.2 承認

`POST /a/users/{id}/accept`。

- 規則は 2c 仕様の第4節と同じ型: 番号 1 と自分自身は対象外、管理者を相手にできるのは番号 1 だけ。承認待ちでない相手(確認前、承認済み、BAN 中)は 404。
- 更新は条件つき SQL(`enabled=0 AND banned=0 AND (confirmed=1 OR 確認が不要)` と、規則の条件)。更新できたら、申請者へ「承認」のメールを送る。
- 更新が 0 件だったときは、2c と同じく再読み込みして分ける: 行がない・承認待ちでない → 404、規則に反する → 403、すでに承認済み(同時の操作で済んでいた)→ 成功、それ以外 → `error.AdminWriteFailed`。

### 9.3 却下

`GET /a/users/{id}/reject` が確認画面(2c の削除と同じ形)、`POST` が実行。

- 規則と条件は承認と同じ。**条件つきの DELETE**(旧 PHP の「誰でも消せる」不具合は、ここで塞ぐ)。`preferences` の行は、外部キー(CASCADE)で消える。
- 名前とメールは、削除の前に読み出す。**削除できてから**「却下」のメールを送る(消えなかったのにメールが届く、を避ける)。
- 承認待ちの人は、アップロードを持たない(API と画面が拒む)。万一 `uploads` の行があっても、外部キーで消える。ファイルの掃除はしない。

### 9.4 管理者の記録

承認と却下は、`info` のログに、操作した管理者の番号と、相手の番号を残す(第13節)。

## 10. メールの種類と文面

旧 uPste の文面を、そのまま使う(英語、プレーンテキスト)。リンクは、`APP_URL` + `UI_BASE_PATH` から作る。

| 種類 | 宛先 | 件名 | 本文 |
|---|---|---|---|
| 確認 | 申請者 | `Account Confirmation` | `Hi {name},` / `Your registration at {site} will need to be confirmed before you can proceed any further. Please click below to confirm your email.` / `{APP_URL}{base}/register/verify/{code}` |
| 新規登録の通知 | `OWNER_EMAIL` | `New User Registration` | `{name} ({email}) has just registered at {site}.` と、承認が要るなら `Check pending requests at {APP_URL}{base}/a/users/requests` |
| 承認 | 申請者 | `Account Request Accepted` | `Hi {name},` / `Your request for an account at {site} was just accepted!` / `Log in at {APP_URL}{base}/login and don't forget to read the new user notice.` |
| 却下 | 申請者 | `Account Request Rejected` | `Hi {name},` / `Unfortunately, your request for an account at {site} was rejected.` / `This is most likely because the site owner doesn't know you or wasn't expecting your request.` と、`IRC_CHANNEL` と `IRC_SERVER` があれば、旧と同じ IRC の案内 |
| リセット | 該当のアカウント | `Your Password Reset Link` | `Go here to reset your password: {APP_URL}{base}/password/reset/{token}` |
| API キーの再発行 | 本人 | `API Key Reset` | `Hi {name},` / `Somebody, probably you, just reset your API key at {site}.` / `If this was you, you can safely ignore this email.` / `If not, we recommend resetting your password at {APP_URL}{base}/password/email (you'll need to be logged out first).` |

文面に入る値(名前、メール、サイト名)は、本文の中だけに入れ、ヘッダには入れない(第4.1節)。

## 11. 濫用対策

- **honeypot**: `my_name` が空であること。
- **最短時間**: `my_time` は、フォームを出した時刻(UTC の秒)を、`LoginKey` の HMAC で署名した値。**署名の入力の先頭に、用途を表す固定の接頭辞 `zup-my-time-v1:` を付ける。** ログインの CSRF トークンも同じ `LoginKey` で署名し、その入力の一部(Cookie の値)は訪問者が選べるので、接頭辞がないと、一方の値をもう一方に使い回される恐れがある。投稿が、発行から 5 秒未満、または署名が不正、または 24 時間より古いなら拒否する(再起動で `LoginKey` が変わると、古いフォームは「期限切れ」として拒否される)。サーバーは何も保存しない。
- **送信元ごとの回数**: 登録と、リセットの依頼に、それぞれ 1 分に 5 回まで(2a の `throttle` の制限器を使う。送信元の鍵は、2a の `sourceKey`)。リセットの設定にも、同じ上限を別に持つ。
- **アドレスごとの回数**: リセットの依頼で、1 時間に 3 通まで(第8.1節)。鍵は、小文字にしたメールの SHA-256。制限器の窓の長さを、固定値から設定可能な値にする(第14節)。
- 制限器は、プロセスの中だけで数える(複数のプロセスで動かすと、上限がプロセスの数だけ増える。2a と同じ)。

## 12. DB 層と権限

足す操作(`src/db/mysql.zig` と `src/fake_db.zig`):

- 登録(`users` と `preferences` を 1 つのトランザクションで作る。最初のユーザーの決定を含む。名前とメールの重複を、区別できる形で返す)。名前とメールの存在の確認。
- 確認コードでの確認(条件つき更新)と、コードの重複の確認。
- リセットのトークン: 作る(同じメールの古い行を消してから入れる)、ハッシュで探す(メールと作成時刻)、メールで消す。パスワードの更新は、`remember_token` と 1 つの `UPDATE` で書く(`resetPassword`)。
- 承認待ちの一覧と件数。承認と却下(2c の `setBanned` などと同じ型の条件つき SQL)。

登録のトランザクションは、`BEGIN` から `COMMIT` までを 1 つの操作として `Db.run` に渡す。接続が切れて再試行されると、最初からやり直す。`COMMIT` が済んだ後に応答だけが失われた場合、やり直しは名前とメールの一意制約に当たり、「すでに使われています」と返る(二重の登録にはならない。紛らわしい表示になるが、まれなので受け入れる)。

トークンの削除は、パスワードの更新と同じトランザクションの中にあるので、片方だけが成功することはない(失敗すれば、パスワードもトークンも元のまま。エラーの画面を返し、同じリンクで、もう一度試せる)。

足す権限(`docs/ops.md` と `tests/schema.sql` の GRANT に足す。接続元は、既存の記述に合わせる):

```sql
GRANT INSERT (name, email, apikey, password, admin, enabled, confirmed, confirmation_code, created_at, updated_at) ON upste.users TO 'zup'@'<接続元>';
GRANT UPDATE (confirmed, confirmation_code, enabled) ON upste.users TO 'zup'@'<接続元>';
GRANT SELECT, INSERT, DELETE ON upste.password_resets TO 'zup'@'<接続元>';
GRANT UPDATE (remember_token) ON upste.users TO 'zup'@'<接続元>';
```

`preferences` の `INSERT` は、2b の権限にすでに含まれる。2c で足した `DELETE ON users` は、却下に使う。

### 本番の前提

- `password_resets` のテーブルが、旧のマイグレーションの形(`email`、`token`、`created_at`)であること。`token` の列が 64 文字を入れられること(旧の列は 255 文字)。
- `users` の `INSERT` が、`NOT EXISTS (SELECT 1 FROM users)` を含む `INSERT ... SELECT` で受け付けられること(DB のテストで、MySQL と MariaDB の両方を確かめる)。

## 13. 記録(ログ)

トークン、コード、リンク、メールの本文は、ログに出さない。

| 出来事 | レベル | 内容 |
|---|---|---|
| 登録 | `info` | `register: user {id} created` |
| 確認 | `info` | `register: user {id} confirmed` |
| リセットの依頼(アカウントあり) | `info` | `password reset: link requested for user {id}` |
| リセットの完了 | `info` | `password reset: user {id} set a new password` |
| 承認、却下 | `info` | `admin {actor}: accepted user {id}` / `rejected user {id}` |
| メールの送信の失敗 | `warn` | `mail: {kind} to user {id} failed (curl {code})`。宛先が登録のない人のとき(リセットの依頼)は、番号を書かない |
| 待ち行列が満杯で、捨てた | `warn` | `mail: queue is full, {kind} was dropped` |
| 回数制限、honeypot、最短時間 | `warn` | 送信元(2a と同じ形)。値は書かない |
| 規則に反する承認と却下 | `warn` | 2c と同じ(`POST` のときだけ) |

## 14. 構成

- 足すファイル: `src/mail/message.zig`、`src/mail/outbox.zig`、`src/mail/smtp_curl.zig`(`libcurl` の C の宣言は、`src/db/c.h` と同じ方式で、`src/mail/c.h` に置く)、`src/web/register_ui.zig`、`src/web/register_pages.zig`、`src/web/password_ui.zig`、`src/web/password_pages.zig`、`src/web/requests_ui.zig`(承認と却下)、`requests_pages.zig`。2c の `admin_ui.zig` に、承認と却下を混ぜない。
- 変えるファイル:
  - `src/config.zig`: 第3節の設定と、起動時の検査。
  - `src/web/ui.zig`: 経路、`matches()` の取り込み(`UI_BASE_PATH` が空のときも、新しい経路を取り込む)、管理者のナビの件数。
  - `src/web/throttle.zig`: 窓の長さを、`Limiter` のフィールドにする(既定は今と同じ 60 秒)。
  - `src/web/account_ui.zig`: API キーの再発行の通知。
  - `src/web/pages.zig`: ログイン画面の「登録」のリンクと、メッセージのコード、`app.css` の honeypot を隠すクラス。
  - `src/model.zig`、`src/fake_db.zig`、`src/db/mysql.zig`: 第12節。
  - `src/main.zig`: `outbox` とワーカーの起動と終了。
  - `build.zig`: libcurl のリンク(`libmariadb` と同じ方式。`-Dcurl-include`、`-Dcurl-libdir`)。
- 配布: `Dockerfile` のビルド段に `libcurl4-openssl-dev`、実行段に `libcurl4` と `ca-certificates`。`.github/workflows/ci.yml` にも `libcurl4-openssl-dev` を足す。

## 15. 共存と切り替え

- 2d を有効にしても、旧 PHP は動き続ける。PHP が出した確認コードは、zup でも使える(列の形が同じ)。zup が出したリセットのトークンは、PHP では使えず、PHP のトークンは zup では使えない。
- **旧 PHP のメールは、リクエストの `Host` からリンクを作る。切り替えまで、この弱点は PHP に残る。** zup の画面は、`APP_URL` だけで作る。
- `UI_BASE_PATH` を空にする最終の切り替えで、nginx(または Traefik)に、`/register`、`/password`、`/a` を zup へ振る設定を足す。手順は `docs/cutover.md` に書く(切り替えの前に確かめること、元に戻す方法を含む)。
- 設定の `APP_URL` は、切り替えの前後で変わりうる(`/z` の下か、ルートか)。リンクは、`UI_BASE_PATH` の値で決まる。

## 16. テスト

- **単体**(DB と SMTP は使わない。偽の DB と、記録するだけの配送の関数):
  - メールの組み立て: 改行を含む宛先、件名、表示名の拒否。base64 の折り返し。行頭の `.`。アドレスの検査の表。
  - 待ち行列: 満杯で捨てる、順序、1 通の失敗が次を止めない。
  - 登録: 第6節の表の全部。検査の表。重複。最初のユーザー。honeypot、最短時間、期限切れ、回数制限。CSRF なしが 403。
  - 確認: 成功、2 回目、不正なコード、承認待ちの人にセッションができないこと、BAN 中の人。
  - リセット: 登録のない人と同じ応答、アドレスごとの上限、期限、ハッシュ、設定の成功でセッションがすべて消えること、承認待ちの人にセッションができないこと。
  - 承認と却下: 規則の表、2c と同じ再読み込みの分岐、メールが削除の後であること、消えなかったらメールがないこと。
  - エスケープ、リンクが `Host` に依らないこと(`Host` を変えても、同じリンク)。
- **実 DB**(絞った権限のユーザー): 登録のトランザクション(戻る、重複の区別)、最初のユーザーの `INSERT ... SELECT`、空の DB への同時の 2 件の登録で管理者が 2 人にならないこと(片方が失敗してよい)、`password_resets` の操作、承認と却下の条件つき SQL、権限の過不足。
- **SMTP の結合テスト**: **Mailpit** を Docker で起動して受け手にする(平文、STARTTLS、暗黙の TLS、認証、STARTTLS を使えないサーバーへは送らないこと、証明書の不一致で失敗すること)。STARTTLS と暗黙の TLS には、使い捨ての自己署名の証明書を作り、`MAIL_CA_FILE` で渡す。
  - Mailpit のオプション(公式のドキュメントで確認済み): `--smtp-tls-cert`、`--smtp-tls-key`、`--smtp-require-starttls`、`--smtp-require-tls`、`--smtp-auth-accept-any`、`--smtp-auth-file`、`--smtp-auth-allow-insecure`、`--smtp`(SMTP の待ち受け、既定 `0.0.0.0:1025`)、`--listen`(HTTP、既定 `0.0.0.0:8025`)。テストでは、ループバックだけに待ち受ける。
  - REST API(公式の OpenAPI の定義で確認済み): 一覧 `GET /api/v1/messages`(新しい順)、1 通 `GET /api/v1/message/{id}`(`latest` で最新。読み取りの印が付く)、全削除 `DELETE /api/v1/messages`、検索 `GET /api/v1/search?query=`。1 通の応答は `Text`、`Subject`、`To`(`{Address, Name}` の配列)、`From`。`Headers` は含まれず、`GET /api/v1/message/{id}/headers` で別に取る。
  - イメージは `axllent/mailpit:v1.35.1`(amd64 で約 15 MB)。取得は、利用者の許可を得た(2026-12-21)。最初の取得で、ダイジェストを記録して固定する。
- **end-to-end**: 本番のバイナリと Mailpit で、登録 → 確認のメールのリンクを辿る → 承認待ちでログインできない → 管理者が承認 → 承認のメール → ログイン、却下、リセット(メールのリンクから設定、旧パスワードでのログインが失敗、旧セッションの失効)、API キーの再発行の通知、2d が無効のとき 404、`Host` を偽っても、リンクが `APP_URL` であること。
- **ブラウザ**: 2b と 2c と同じく、Chromium と Firefox(400px を含む)で、新しい画面を確かめる。CSP の違反、コンソールのエラー、honeypot が見えないこと。
- **Docker**: イメージで libcurl と CA が使えること(`docker-smoke.sh`)。

## 17. 未検証とリスク

- **本番の `MAIL_*` は、未確認。** SMTP サーバーが STARTTLS(587)か暗黙の TLS(465)か、認証の方式、`MAIL_FROM` の許可(SPF と DKIM は中継側)。
- libcurl は、試作で、Zig 0.17.1 から動くことを確かめた(手元は 8.24.0、OpenSSL)。変換用のヘッダには `CURL_DISABLE_TYPECHECK` が要る。Docker のイメージ(Debian bookworm)では libcurl 7.88.1-10+deb12u15、TLS は OpenSSL(`libssl3`)。`CURLOPT_PROTOCOLS_STR`(7.85 以降)が使えることを、e2e と docker-smoke で確かめた。ヘッダは `/usr/include/<アーキテクチャ>-linux-gnu/curl/` にあり、`-Dcurl-include` で指す。イメージの大きさは 95.1 MB(2d の前は約 88 MB)。
- 旧の照合順序(`utf8_bin`)では、メールアドレスの大文字と小文字が区別される。`Me@example.com` と `me@example.com` は、別のアカウントとして登録でき、リセットの依頼は、入力と完全に一致するアドレスだけを探す。回数の制限(アドレスごと)は、小文字にして数える。
- 空の DB への同時登録で、`INSERT ... SELECT` が管理者を 2 人作らないこと(第6.2節)は、未確認。本番には、すでにユーザーがいるので、影響は新しい環境の最初の登録だけ。
- 待ち行列が満杯のとき、または SMTP が落ちているときは、メールが届かない。確認のメールが届かなかった人は、再送の手段がなく、管理者の削除と再登録が要る。
- 登録とリセットの回数制限は、プロセスの中だけ。複数のプロセスでは、上限が増える。
- 名前の文字を ASCII の英数字に狭めたので、旧 PHP で登録できた名前(Unicode)は、zup では登録できない。既存の人のログインには影響しない。
- 確認コードは平文で DB にある(旧と同じ)。DB の読み取りの権限を持つ人は、確認のリンクで、未確認のアカウントをログインさせられる。
- 登録で、名前とメールの重複を伝えるので、アドレスが登録済みかどうかが分かる(回数制限で抑える。旧と同じ)。リセットは、有無を伝えない。
- メールの本文の `{name}` は、ASCII の英数字なので、本文の改行の問題は起きない。`SITE_NAME` は、ヘッダには、第4.1節の条件のときだけ入る。
- `password_resets` の `created_at` は、zup が UTC で書き、zup だけが読む。旧 PHP のタイムゾーンの設定とは、関係しない。

## 18. 検討して採らなかった案

- **自前の SMTP クライアント**: 依存は増えないが、TLS 周りと注入の誤りを自分で背負う。libcurl の実績に任せる。
- **ローカルの sendmail コマンドへの引き渡し**: `MAIL_*` を引き継げず、Docker のイメージとサンドボックスに、コマンドと子プロセスの許可が要る。
- **HTTP のメール API**: 特定の事業者に縛られ、`MAIL_*` を引き継げない。
- **ほかの SMTP のライブラリ**(2026-12-21 に、各ページの記述の範囲で調べた。保守の状況は、どれも詳しく確かめていない):
  - libsmtp: 最後の版が 0.8.0(2002 年)で、配布元は閉鎖済み。
  - libESMTP: 1.1.0 は「暫定版」で、リリースノートが OpenSSL 周りの劣化を認めている。STARTTLS は OpenSSL に依存する。
  - libquickmail: 送信に libcurl を使えるラッパー。libcurl を直接使えば足りる。
  - somnisoft の smtp-client: C89 のファイルを取り込む形。保守の状況は未確認。
  - Zig 製の `karlseguin/smtp_client.zig` と `meszmate/smtp.zig`: どちらも、Zig 0.17.1 で動くか、証明書とホスト名を検証するかが、README から分からない。前者は、README に「Zig の TLS は 1.3 のみで、既知の問題がある」とある(0.17.1 の標準ライブラリには TLS 1.2 の実装もあるので、古い記述の可能性があるが、未確認)。依存先が `master` のタルボールで、更新と脆弱性への対応を自分で追う。
  - 採らなかった理由の要点: libcurl は、広く使われ、活発に保守され、TLS を OpenSSL が担い、修正が Debian のパッケージの更新で届く。見直すのは、libcurl の依存で、イメージの大きさが問題になったとき。
- **同期の送信**: SMTP の遅延が、画面の応答に及ぶ。
- **待ち行列の永続化(DB やファイル)**: 再起動でメールを失わないが、テーブルの追加(スキーマ変更は避ける)や、ファイルの管理が増える。
- **リセットのトークンを生の値で保存(旧と同じ)**: 旧 PHP とトークンを共用できるが、DB の読み取りだけで、リセットを乗っ取られる。
- **リセットの応答でアカウントの有無を伝える(旧と同じ)**: 親切だが、アカウントの有無を調べる手段になる。
- **`Host` ヘッダからメールのリンクを作る(旧と同じ)**: 設定が要らないが、Host ヘッダ注入に弱い。
- **reCAPTCHA を 2d に入れる**: 外部のスクリプトを許す CSP の変更と、Google への通信が要る。第3段階に置く。
- **確認メールの再送の画面**: 旧にない。濫用の入口が増える。
- **名前に Unicode を許す**: 旧と同じだが、文字種の表を自前で持つことになる。
- **メールの本文に `quoted-printable` を使う**: base64 のほうが、折り返しと、行頭の `.` の扱いが単純。
- **テスト用の SMTP を自作の Python スクリプトにする**: 依存は減るが、zup と同じ SMTP の誤解を共有しうる。別の実装(Mailpit)を相手にする。
