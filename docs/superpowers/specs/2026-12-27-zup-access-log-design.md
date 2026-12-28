# zup: アクセスログと操作の記録 設計

日付: 2026-12-27 / Issue: #48(4 章の追加: 2026-12-28 / #50、3.3 の追加: 2026-12-28 / #51、2 章のエスケープと 3.1 の強化: 2026-12-28 / #52)

## 1. 目的と範囲

- **不正アクセスの調査と監査**: 誰が、いつ、どの IP から、何をしたかを追える(`audit` の行)。
- **不具合の調査**: どのリクエストが、どのステータスで、どれだけ時間がかかったかを見られる(`access` の行)。

範囲の外: 利用状況の集計、ログの転送と保管、メトリクス、処理の手前で断ったリクエストと接続の記録(#49)。

## 2. 出力の形式

zup のすべてのログの行を、同じ形式で標準エラー出力に出す。HTTP フレームワーク(dusty)の行も含む。

```
time=2026-12-27T04:03:26.474Z level=info scope=zup msg="zup 0.2.1"
{"time":"2026-12-27T04:03:26.474Z","level":"info","scope":"zup","msg":"zup 0.2.1"}
```

- `LOG_FORMAT`: `logfmt`(既定)か `json`。ほかの値は設定の誤りで、起動を止める。
- `time` は UTC、ミリ秒まで。`level` は `debug`、`info`、`warn`、`error`。
- 1 つの記録は 1 行。
- 値の扱い(両方の形式で同じ):
  - 制御文字(U+0000〜U+001F、U+007F〜U+009F)はエスケープする。
  - 行や段落の区切り(U+2028、U+2029)と、双方向制御文字(Unicode の `Bidi_Control`: U+061C、U+200E、U+200F、U+202A〜U+202E、U+2066〜U+2069)もエスケープする。ログの表示ソフトによっては、行が折れたり、並びが入れ替わって見えたりするため。`\u202e` の形(コードポイントを小文字の 16 進 4 桁)で出す。
  - UTF-8 として不正なバイトは U+FFFD に置き換える。
  - 長さの上限(`path` 1024、`ua` 256、`msg` 4096、ほかの文字列 1024 バイト)で、文字の境界で切る。
- `logfmt` では、空、空白、`"`、`\`、`=`、エスケープする文字を含む値を `"` で囲み、中の `"` は `\"`、`\` は `\\` にする。
- JSON では、`user`、`target`、`status`、`bytes`、`ms` は数値で出す。
- 1 つの記録は、`std.debug.lockStderr` を取ったまま書き切る。`access` と `audit` も同じ経路を通し、並行する行が混ざらないようにする。
- 今のログは、本文をそのまま `msg` に入れる。例外は 4 章の操作の記録。

形式の外に残る行: 起動に失敗したときに Zig が出す `error: …` と、異常終了のスタックトレース。

### 起動の順序

環境変数と `.env` を読んだ直後、最初の行(版)を出す前に、形式を決める。この時点で値が不正なら `logfmt` で出し、続く設定の読み込みが誤りとして止める。画像ワーカー(`image-worker`)は今までどおり最初に分岐し、ログの処理を通らない。`dev_main.zig` にも同じ `std_options` を置く。`std_options` には、今の `log_scope_levels`(dusty は `info` まで)を両方で残す。dusty の `debug` の行は、URL を `?key=` ごと含む。

## 3. `access` の行

```
time=… level=info scope=access ip=203.0.113.5 user=3 method=POST path=/api/upload status=201 bytes=112 ms=48 ua="ShareX/17.0"
```

| 項目 | 内容 |
|---|---|
| `ip` | `TRUSTED_PROXIES` と `CLIENT_IP_HEADER` で決めた接続元 |
| `user` | セッションか API キーで分かる利用者。分からなければ出さない。認証の後で処理が失敗した 500、503 の行にも出す(3.3)。ログインの成功はその利用者、ログアウトはログアウトした利用者。ファイルの配信では出さない |
| `method`、`path` | `path` は 3.1 の伏せ方を通した値 |
| `status` | 応答のステータス |
| `bytes` | 応答本文の予定のサイズ。`HEAD` は 0 |
| `ms` | 処理の開始から送信の完了まで。本文の受信と、ファイルの転送を含む |
| `ua` | User-Agent。なければ出さない |
| `error` | 送信に失敗したときだけ、エラー名 |

- `ACCESS_LOG`: 既定は `true`。`false` で `access` の行だけを止める。`audit` は止まらない。
- 静的ファイルを含め、処理まで届いたリクエストはすべて出す。拒否(400、404、413、429 など)も出す。
- `level` は、ステータスに関係なく `info`。
- Referer は出さない。

### 3.1 パスの伏せ方

ルートに一致するか、どのホスト宛てかに関係なく適用する(壊れたリンクにも本物のトークンが入りうる)。サーバーがトークンの画面に振り分けない書き方も対象にする(8 に挙げるものは除く)。

1. クエリ文字列(`?` より後ろ)は丸ごと落とす。
2. 判定用の写し D を作る。パーセントエンコードは、解けるものがなくなるまで解く(`%252F` は `/` になる)。`\` は `/` にし、連続する `/` はまとめる。長い入力でも遅くならないよう、解くのは 1 回の走査で行う。
3. トークンのパスは、D を `/` で区切り、左から順にパス N を組み立てながら調べる。
   - 各区切りは、最初の `;` から後ろを外す。
   - 残りが空か `.` なら加えない。`..` なら N の最後の区切りを取り消す。ほかは N に加える。
   - 区切りを加えるたびに、N に `/password/reset` か `/register/verify` があるかを、小文字にして調べる。あって、その後ろに何かある(N の残り、または D のまだ読んでいない部分。外した `;` 以降を含む)ときは、そこで打ち切り、N のそこまでに `/-` を付ける。
   - `;…` を含むパス(`%3B` のように書いたものも)は、区切りを解く前に外す読み方でも調べる。`/` と `\` になるエンコードだけを残して解き、各 `;` から次の `/` までを空にしてから、2 と 3 を行う。`;` の中の `%2F` や `\` を区切りにしないサーバー向けの書き方を塞ぐため。この読み方で当たり、上の結果と違う(または上では当たらない)ときは、リクエストの中身は出さず、`/password/reset/-` か `/register/verify/-` だけを出す。4 と 5 は行わない。
4. `key=` は D を小文字にして探し、後ろを `-` にする。`;` や `..` を外す前の写しなので、N で消える場所にあっても当たる。3 にも当たるときは、伏せる範囲が広いほうを取る。`key=` が、3 で打ち切った区切りより前にあれば `key=` で切り、なければ 3 の結果を出す。`key=` の後ろが N で外れる区切りにあっても、残らないようにするため。
5. 3 か 4 に当てはまるときは、伏せた写し(大文字と小文字はそのまま)を出す。当てはまらなければ、受け取ったままのパスを出す。

3 で一度当たったら打ち切るのは、後ろの `..` で当たりが消えないようにするため。`/password/reset/TOKEN/../..` を先に解決すると `/` になり、受け取ったままのトークンが出てしまう。

| 受け取ったパス | 出すパス |
|---|---|
| `/password/./reset/TOKEN` | `/password/reset/-` |
| `/password%252Freset%252FTOKEN` | `/password/reset/-` |
| `/password\reset\TOKEN` | `/password/reset/-` |
| `/password;x/reset/TOKEN` | `/password/reset/-` |
| `/password/x/../reset/TOKEN` | `/password/reset/-` |
| `/password;%2Fx/reset/TOKEN` | `/password/reset/-` |
| `/password%3B%2Fx/reset/TOKEN` | `/password/reset/-` |
| `/password/reset/TOKEN/../..` | `/password/reset/-` |
| `/x;key=/SECRET/password/reset/TOKEN` | `/x;key=-` |
| `/a%252Fb//c` | `/a%252Fb//c`(伏せるものがない) |

### 3.2 仕組み

dusty のミドルウェアで出す。`onComplete` は応答を送り終えた(または失敗した)後に呼ばれる。

- `App.RequestContext` に 4 つを持つ。開始時刻はミドルウェアの `execute` が、`ip` と `user` は `route()` 以下の処理が、本文のサイズは `onHeaders` が入れる(ファイルは `write()` の中で閉じられるため)。
- `server.router.middlewares` は、`router.any` より前に設定する(登録の時点で写し取られる)。
- 今は `copyHeaders` より前に返る「知らないメソッドは 400」を後ろに移し、この行にも `ip` が入るようにする。
- ミドルウェアと処理関数は、エラーを dusty に返さない。dusty はエラーのログに URL を `?key=` ごと書く。

### 3.3 利用者 ID の渡し方

利用者 ID は、処理の応答に載せない。呼び出し元が入れ物(`*?u64`)を持ち、処理が分かった時点で書き込む。`server.zig` は `access.Context` の `user` をそのまま渡すので、処理がエラーで終わっても、応答のヘッダを足す途中で失敗しても、ID は残る。`upload.Reply` と `ui.Response` は利用者 ID を持たない。

- **アップロード**: `upload.handle` の引数 `account`。API キーで利用者が引けた直後に書く。確認待ち、承認待ち、BAN で断るときも出る。`audit` の行にも同じ値を使う。
- **Web UI**: `ui.Ui` のフィールド `account`。書くのは次の 3 か所。
  - `authenticate` がセッションの利用者を認めた直後。画面の処理と、`Origin`、CSRF の確認より前。サインイン中の人が訪問者向けの画面を開いた場合も、ここを通る。
  - `signIn` がセッションを作った直後。
  - `logout` がセッションから利用者を引いた直後。
- **認証の途中で失敗した場合は出さない**: 画面では、セッションから利用者の番号が分かっていても、DB の確認(`findUserById`)が失敗したら出さない。確認が終わるまで、そのセッションが BAN やパスワードの変更で無効かどうか分からないため。`/api/upload` は、API キーの検索が失敗すれば利用者が分からない。

## 4. `audit` の行

```
time=… level=warn scope=audit event=login_failed reason=bad_credentials user=3 ip=203.0.113.5
```

| event | level | 項目(`ip` は全部に付く) |
|---|---|---|
| `login` | info | `user`、`via`(`password`、`password_reset`、`register`) |
| `logout` | info | `user` |
| `login_failed` | warn | `reason`(`bad_credentials`、`banned`、`not_approved`、`not_confirmed`、`rate_limited`、`busy`、`origin`、`csrf`)、分かれば `user` |
| `upload` | info | `user`、`file` |
| `upload_refused` | warn | `reason`(`missing_api_key`、`invalid_api_key`、`banned`、`not_approved`、`not_confirmed`、`quota`、`rate_limited`)、分かれば `user` |
| `delete` | info | `user`、`file`(一括削除も 1 件ずつ) |
| `apikey_reset` | info | `user` |
| `register`、`register_confirmed`、`password_reset_requested`、`password_reset` | info | `user` |
| `register_refused` | warn | `reason`(`rate_limited`、`honeypot`、`form`、`captcha`、`origin`、`csrf`) |
| `password_reset_refused` | warn | `reason`(`rate_limited`、`captcha`、`token_expired`、`token_unknown`、`origin`、`csrf`) |
| `session_revoked` | warn | `reason`(`banned`、`account_deleted`、`password_hash_changed`、`not_approved`、`not_confirmed`)、`user` |
| `preferences_changed` | info | `user` |
| `user_banned`、`user_unbanned`、`user_accepted`、`user_rejected`、`user_deleted` | info | `user`(管理者)、`target`、`target_name` |
| `upload_deleted` | info | `user`(管理者)、`target`、`target_name`、`file` |
| `admin_refused` | warn | `user`、`target`、`action` |

- 理由を分けた追加(`address_rate_limited`、`form_too_early` など)は、[操作の記録の精度](2026-12-27-zup-audit-precision-design.md)の 2 章。
- `form` は、登録などの画面の時刻の署名が不正、早すぎる、古すぎる場合。入力の間違い(確認の不一致、使用済みの名前など)は記録しない。
- 管理者による利用者の削除は `user_deleted` の 1 件だけで、そのファイルを 1 件ずつは出さない。
- 今の `log.info` / `log.warn` のうち、この表にあたる行は置き換える(同じ操作を 2 行出さない)。失敗や不整合を知らせるほかの警告は、今のまま `msg` で出す。
- メールアドレス、パスワード、API キー、セッション、トークン、確認コードは出さない。
- `login_failed` の `user` は、既存の処理が利用者を引いた場合だけ付ける。`rate_limited` と `busy` は DB を引く前に断るので、付けない(ログのために DB を引かない)。
- 状態の理由(`banned` など)は、今の処理と同じく、パスワードが正しいときだけ分かる。

### 4.1 仕組み

- `login` は、セッションを作る `signIn` で記録する。パスワードの再設定と登録の後の自動ログインも、ここを通る。
- 新しい `audit` の型(event、reason、`user`、`ip`、`file`、`target`、`target_name`、`action`)と、差し替えられる出力先を持つ。本番は `logging` に書き、テストは受け取って確かめる。出力先は `ui.State` に置き、アップロードでも同じものを使う。
- Web UI の操作は、行う場所で記録する。`ip` を渡すため、`ui.Viewer` に接続元を足す。`access` の `user` の渡し方は 3.3。
- アップロードは、`upload.Reply` に断った理由と公開名を足し、利用者 ID(3.3)と合わせて `server.zig` が記録する(`upload.zig` は接続元を知らないまま)。回数制限の 429 も `server.zig` が記録する。

### 4.2 セッションの失効(`session_revoked`)

BAN やパスワードの変更で無効になったサインインが、次に使われたときに記録する。`ip` は、その Cookie を送ってきた接続元。

- **zup の操作でまとめて消すとき**(BAN、BAN の解除、利用者の削除、パスワードの再設定): `session.Store` が、消したセッションの控えを、有効なセッションの表とは別に持つ。控えは、Cookie を引くキー(ハッシュ)、利用者 ID、理由、元のセッションの作成時刻。
- **控えにするもの**: 消す時点で有効なセッションだけ。期限切れは、そのまま捨てる。
- **理由**: BAN と解除は `banned`、利用者の削除は `account_deleted`(先に BAN する処理も含む)、再設定は `password_hash_changed`。先に控えになったセッションの理由は、後の操作で変えない。
- **行を出すとき**: その Cookie が次にサインインの確認かログアウトに届いたら、1 行出して控えを消す。取り出しと削除は 1 回の排他の中で行い、並行するリクエストでも 1 行にする。応答は今と同じ(Cookie を消し、サインインしていない扱い)。そのリクエストの `access` の行に `user` は出さない。
- **zup の外の変更**(PHP 版、DB の直接の操作): 今あるリクエストごとの DB の確認でセッションを捨てるときに、同じ行を出す。実際に消した 1 回だけ記録する。利用者がなければ `account_deleted`、状態で断るなら `banned`、`not_approved`、`not_confirmed`、保存されたハッシュが違えば `password_hash_changed`。
- `password_hash_changed` は、パスワードの変更のほか、zup か PHP 版がコストの違いでハッシュを書き直したときにも出る。
- **控えの保持**: 元のセッションの作成から 24 時間(セッションの寿命の上限)まで。全体で 4096 件まで。超えたら、元のセッションが古いものから捨てる。利用者ごとの 16 件の上限と、有効なセッションの追い出しには数えない。
- **行が出ないもの**: ログアウト、時間切れ、上限による追い出し、zup の再起動。BAN されていない利用者への解除(セッションは今までどおり終わるが、状態が変わらないので控えを作らない)。控えになった Cookie が二度と届かないときと、届く前に再起動したときも出ない。ファイルの表示(所有者の閲覧の判定)では、控えを読まず、消さない。

### 4.3 再設定トークン(`password_reset_refused`)

- リンクを開いたとき(GET)と、新しいパスワードを送ったとき(POST)の両方で記録する。画面と応答は変えない。
- `token_expired`: zup が発行し、期限(1 時間)を過ぎたもの。
- `token_unknown`: それ以外。形式違い、空、未発行、使用済み、新しいリンクで置き換わったもの、アカウントがないもの。POST の書き込みの直前に消えていた場合も含む。
- `user` は付けない(ログのために DB を引かない)。
- POST は、回数制限の後でトークンを見る。上限に届いた投稿は `rate_limited` だけになる。
- サインイン中の人は、トークンを見る前に転送するので、行は出ない。
- GET には回数制限がないので、叩かれた数だけ行が出る。`ACCESS_LOG=false` でも止まらない。

### 4.4 CSRF / Origin で断った投稿

サインインしていない人の投稿の確認は 4 つの画面で共通。呼び出し元が event を渡す。

| 投稿 | event |
|---|---|
| サインイン | `login_failed` |
| 登録 | `register_refused` |
| 再設定の依頼、新しいパスワード | `password_reset_refused` |

- `origin`: `Origin` ヘッダがあり、リクエストのホストと違う。
- `csrf`: `Origin` は通り、フォーム用の Cookie かトークンがない、または一致しない。古い画面や、zup の再起動をまたいだ画面でも出る。
- サインインした後の投稿(削除、設定など)とログアウトを断った場合は、記録しない(`access` の行の 403 で追う)。
- この確認は回数制限より前にあるので、送られた数だけ行が出る。`ACCESS_LOG=false` でも止まらない。

### 4.5 表示の設定(`preferences_changed`)

- 保存に成功し、タイムゾーンか 1 ページの件数が保存前と違うときだけ記録する。設定の行がない利用者は、既定の値と比べる。
- 値は出さない。

## 5. 構成

| 単位 | 役割 |
|---|---|
| `src/logging.zig`(新規) | 2 つの形式の書き出し、エスケープ、`std_options.logFn`。Writer に書く部分は単体でテストできる |
| `src/audit.zig`(新規) | event の型と出力先 |
| `src/access.zig`(新規) | ミドルウェアと、パスの伏せ方 |
| `server.zig`、`main.zig`、`config.zig` | 組み込み、`LOG_FORMAT`、`ACCESS_LOG` |
| `upload.zig`、`web/*.zig` | 利用者 ID を呼び出し元の入れ物に書き、断った理由を返す。操作を記録する |
| `web/session.zig` | 失効したセッションの控え(4.2) |

## 6. テスト

- **単体**: エスケープ(改行や `"` で行や項目を偽造できない、不正な UTF-8、切り詰め、両形式)、パスの伏せ方(末尾の余計な部分、大文字、エンコード、二重の `/`)。
- **単体(2 章と 3.1 の強化)**: 3.1 の表の各行と、`;` や `..` で消える場所の `key=`。2 章の区切りと双方向制御文字の 14 個が、両形式でエスケープされ、隣の文字(U+2027、U+202F など)はそのまま出る。JSON を解析すると元の値に戻る。
- **操作ごと**: 各 event と reason が出る。行に、メールアドレス、パスワード、キー、トークンがない。
- **失効の控え**(4.2): 1 回だけ読める。24 時間と件数の上限が効く。利用者ごとの上限に数えない。ファイルの表示では消えない。BAN、解除、削除、再設定の後の行の理由と `ip`。
- **追加の拒否**(4.3〜4.5): 期限切れと不明のトークン、4 つの画面の `origin` と `csrf`、変更のない保存で行が出ないこと。
- **単体(偽造)**: `a\" user=1` のような User-Agent が、`ua` の 1 つの項目のまま残る。生の制御文字はここで確かめる(HTTP のヘッダでは届かない)。
- **e2e(2 章と 3.1 の強化)**: 変わった書き方のパス(curl は `--path-as-is`)と、U+202E を含むパスと User-Agent を送り、ログにトークンと生の U+202E がない。サーバーが処理の手前で断る書き方は、`path` のある行が出ないので、単体テストで確かめる。
- **e2e**: 操作の後のログに、API キー、リセットのトークン、確認コードがない。`"`、`\`、`=`、0x80 以上のバイトを含む User-Agent と、`/%0A/password/reset/x` のようなパスで、行が増えず項目も増えない。`LOG_FORMAT=json` の全行が解析できる。`ACCESS_LOG=false` で `access` だけが消える。
- **失敗したリクエストの `user`**(3.3): アップロードと画面のそれぞれで、偽の DB を認証の後で失敗させると ID が残り、認証の確認で失敗させると残らない。
- ログの文字列に一致させている今のチェック(`docker-smoke.sh` の版の行など)は、新しい形式に直す。
- `scripts/e2e.sh` と `scripts/smoke.sh` の「エラーの行がない」チェックは `(err)` を探していて、今の `error(zup):` に一致せず、何も確かめていない。`level=error` を探す形に直し、エラーの行があると失敗することを先に確かめる。

## 7. 文書

`docs/ops.md`(変数、形式、event の一覧、ログを読める人の範囲。今の「トークンもアドレスも出さない」は「メールアドレス」に直す。これからは IP が出る)、`deploy/zup.env.example`、`deploy/docker/zup.env.example`、`docs/docker.md`。

## 8. 注意と未確認

- 3.1 で扱う以外の解釈をするサーバー向けの書き方は、伏せない。過長な UTF-8 で `/` を書く(`%C0%AF`)、単語の途中に `%00` を挟む、など。
- 画面に見えないだけの文字(U+200B、U+FEFF など)はエスケープしない。行を折ったり並びを変えたりはせず、絵文字の結合(U+200D)のように普通の文字列にも現れるため。
- **ログを読める人は、ファイルも開ける。** `file` と `path` に公開名が残り、zup のファイルは URL を知っていれば開ける。
- ログには IP アドレスと User-Agent が入る。保管の期間は、Docker などのログの設定で決める。
- 書き込みは 1 行ずつ同期する。出力先が詰まると、リクエストの処理も待つ。速度への影響は測っていない。
- **互換**: 既定の見た目が `info(zup): …` から変わる。
