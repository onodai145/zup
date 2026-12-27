# zup: アクセスログと操作の記録 設計

日付: 2026-12-27 / Issue: #48

## 1. 目的と範囲

- **不正アクセスの調査と監査**: 誰が、いつ、どの IP から、何をしたかを追える(`audit` の行)。
- **不具合の調査**: どのリクエストが、どのステータスで、どれだけ時間がかかったかを見られる(`access` の行)。

範囲の外: 利用状況の集計、ログの転送と保管、メトリクス、処理の手前で断ったリクエストと接続の記録(#49)、表示設定の変更の記録。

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
| `user` | セッションか API キーで分かる利用者。分からなければ出さない。ログインの成功はその利用者、ログアウトはログアウトした利用者。ファイルの配信では出さない |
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

ルートに一致するか、どのホスト宛てかに関係なく適用する(壊れたリンクにも本物のトークンが入りうる)。

1. クエリ文字列(`?` より後ろ)は丸ごと落とす。
2. 判定には、パーセントエンコードを解き、連続する `/` をまとめ、小文字にしたパスを使う。
3. `/password/reset` か `/register/verify` の後ろに何かあれば、後ろを `/-` にする。
4. `key=` があれば、後ろを `-` にする。
5. 3 か 4 に当てはまるときは、解いた後のパスを伏せて出す。当てはまらなければ、受け取ったままのパスを出す。

### 3.2 仕組み

dusty のミドルウェアで出す。`onComplete` は応答を送り終えた(または失敗した)後に呼ばれる。

- `App.RequestContext` に 4 つを持つ。開始時刻はミドルウェアの `execute` が、`ip` と `user` は `route()` 以下の処理が、本文のサイズは `onHeaders` が入れる(ファイルは `write()` の中で閉じられるため)。
- `server.router.middlewares` は、`router.any` より前に設定する(登録の時点で写し取られる)。
- 今は `copyHeaders` より前に返る「知らないメソッドは 400」を後ろに移し、この行にも `ip` が入るようにする。
- ミドルウェアと処理関数は、エラーを dusty に返さない。dusty はエラーのログに URL を `?key=` ごと書く。

## 4. `audit` の行

```
time=… level=warn scope=audit event=login_failed reason=bad_credentials user=3 ip=203.0.113.5
```

| event | level | 項目(`ip` は全部に付く) |
|---|---|---|
| `login` | info | `user`、`via`(`password`、`password_reset`、`register`) |
| `logout` | info | `user` |
| `login_failed` | warn | `reason`(`bad_credentials`、`banned`、`not_approved`、`not_confirmed`、`rate_limited`、`busy`)、分かれば `user` |
| `upload` | info | `user`、`file` |
| `upload_refused` | warn | `reason`(`missing_api_key`、`invalid_api_key`、`banned`、`not_approved`、`not_confirmed`、`quota`、`rate_limited`)、分かれば `user` |
| `delete` | info | `user`、`file`(一括削除も 1 件ずつ) |
| `apikey_reset` | info | `user` |
| `register`、`register_confirmed`、`password_reset_requested`、`password_reset` | info | `user` |
| `register_refused`、`password_reset_refused` | warn | `reason`(`rate_limited`、`honeypot`、`form`、`captcha`) |
| `user_banned`、`user_unbanned`、`user_accepted`、`user_rejected`、`user_deleted` | info | `user`(管理者)、`target`、`target_name` |
| `upload_deleted` | info | `user`(管理者)、`target`、`target_name`、`file` |
| `admin_refused` | warn | `user`、`target`、`action` |

- `form` は、登録などの画面の時刻の署名が不正、早すぎる、古すぎる場合。入力の間違い(確認の不一致、使用済みの名前など)は記録しない。
- 管理者による利用者の削除は `user_deleted` の 1 件だけで、そのファイルを 1 件ずつは出さない。
- 今の `log.info` / `log.warn` のうち、この表にあたる行は置き換える(同じ操作を 2 行出さない)。失敗や不整合を知らせるほかの警告は、今のまま `msg` で出す。
- メールアドレス、パスワード、API キー、セッション、トークン、確認コードは出さない。
- `login_failed` の `user` は、既存の処理が利用者を引いた場合だけ付ける。`rate_limited` と `busy` は DB を引く前に断るので、付けない(ログのために DB を引かない)。
- 状態の理由(`banned` など)は、今の処理と同じく、パスワードが正しいときだけ分かる。

### 4.1 仕組み

- `login` は、セッションを作る `signIn` で記録する。パスワードの再設定と登録の後の自動ログインも、ここを通る。
- 新しい `audit` の型(event、reason、`user`、`ip`、`file`、`target`、`target_name`、`action`)と、差し替えられる出力先を持つ。本番は `logging` に書き、テストは受け取って確かめる。出力先は `ui.State` に置き、アップロードでも同じものを使う。
- Web UI の操作は、行う場所で記録する。`ip` を渡すため、`ui.Viewer` に接続元を足す。`access` の `user` のため、`ui.Response` に利用者 ID を足す。
- アップロードは、`upload.Reply` に利用者 ID、断った理由、公開名を足し、`server.zig` が記録する(`upload.zig` は接続元を知らないまま)。回数制限の 429 も `server.zig` が記録する。

## 5. 構成

| 単位 | 役割 |
|---|---|
| `src/logging.zig`(新規) | 2 つの形式の書き出し、エスケープ、`std_options.logFn`。Writer に書く部分は単体でテストできる |
| `src/audit.zig`(新規) | event の型と出力先 |
| `src/access.zig`(新規) | ミドルウェアと、パスの伏せ方 |
| `server.zig`、`main.zig`、`config.zig` | 組み込み、`LOG_FORMAT`、`ACCESS_LOG` |
| `upload.zig`、`web/*.zig` | 利用者 ID と理由を返す。操作を記録する |

## 6. テスト

- **単体**: エスケープ(改行や `"` で行や項目を偽造できない、不正な UTF-8、切り詰め、両形式)、パスの伏せ方(末尾の余計な部分、大文字、エンコード、二重の `/`)。
- **操作ごと**: 各 event と reason が出る。行に、メールアドレス、パスワード、キー、トークンがない。
- **単体(偽造)**: `a\" user=1` のような User-Agent が、`ua` の 1 つの項目のまま残る。生の制御文字はここで確かめる(HTTP のヘッダでは届かない)。
- **e2e**: 操作の後のログに、API キー、リセットのトークン、確認コードがない。`"`、`\`、`=`、0x80 以上のバイトを含む User-Agent と、`/%0A/password/reset/x` のようなパスで、行が増えず項目も増えない。`LOG_FORMAT=json` の全行が解析できる。`ACCESS_LOG=false` で `access` だけが消える。
- ログの文字列に一致させている今のチェック(`docker-smoke.sh` の版の行など)は、新しい形式に直す。
- `scripts/e2e.sh` と `scripts/smoke.sh` の「エラーの行がない」チェックは `(err)` を探していて、今の `error(zup):` に一致せず、何も確かめていない。`level=error` を探す形に直し、エラーの行があると失敗することを先に確かめる。

## 7. 文書

`docs/ops.md`(変数、形式、event の一覧、ログを読める人の範囲。今の「トークンもアドレスも出さない」は「メールアドレス」に直す。これからは IP が出る)、`deploy/zup.env.example`、`deploy/docker/zup.env.example`、`docs/docker.md`。

## 8. 注意と未確認

- **ログを読める人は、ファイルも開ける。** `file` と `path` に公開名が残り、zup のファイルは URL を知っていれば開ける。
- ログには IP アドレスと User-Agent が入る。保管の期間は、Docker などのログの設定で決める。
- 書き込みは 1 行ずつ同期する。出力先が詰まると、リクエストの処理も待つ。速度への影響は測っていない。
- **互換**: 既定の見た目が `info(zup): …` から変わる。
