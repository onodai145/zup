# zup: 処理の手前で断った接続とリクエストの記録 設計

日付: 2026-12-27 / Issue: #49

## 1. 目的と範囲

遅いクライアントによる攻撃とスキャンを、後からログで追えるようにする。対象は、今の `access` の行に出ないもの。

範囲の外:

- クライアントが何も送らずに閉じた接続と、keep-alive の放置による切断(正常な動作でも大量に出る)。
- すでに `access` の行があるもの: 本文の受信や応答の送信の時間切れ、429。
- `audit` の行、既存の `MAX_CONNECTIONS` などの `warn` の行(どちらも変えない)。

## 2. 行の形

```
time=… level=info scope=access refused=header_timeout peer=203.0.113.5
time=… level=info scope=access refused=invalid peer=203.0.113.5 status=431
time=… level=info scope=access refused=header_timeout suppressed=990
```

| `refused` | 意味 | `peer` |
|---|---|---|
| `invalid` | dusty が処理の手前で返した拒否(400、414、417、431、501、505)。`status` が付く | 送ってきた相手 |
| `incomplete` | ヘッダを送りかけて、zup が切る前に接続が終わった | 同上 |
| `header_timeout` | `HEADER_TIMEOUT` で切った(何も届いていない新しい接続を含む) | 同上 |
| `max_connections` | 全体の上限で、新しい接続を閉じた | 閉じた接続の相手 |
| `max_connections_per_ip` | 接続元ごとの上限で、新しい接続を閉じた | 同上 |
| `evicted` | 上限で場所を空けるため、待機中の keep-alive 接続を閉じた | 追い出した接続の相手 |

- `peer` は TCP の相手のアドレス(ポートなし)。ヘッダを読み切れていないので、`TRUSTED_PROXIES` と `CLIENT_IP_HEADER` は通らない。リバースプロキシの後ろではプロキシのアドレスになる。普通の行の `ip` とは意味が違うので、名前を分ける。
- URL、ヘッダ、受け取ったバイト列は出さない。解析に失敗した断片には `?key=` が入りうる。
- 1 つの接続につき、出すのは多くても 1 件。

`ACCESS_LOG=false` は、この行も止める。新しい環境変数は作らない。

## 3. 洪水対策

- 理由ごとに、60 秒の窓で 10 行まで 1 行ずつ出す。窓は、その理由の最初の 1 件で始まる。
- 超えた分は数だけ数え、窓が終わったら `suppressed=N` の行を 1 つ出す。出すのは見張りのタスク(1 秒ごと)か、次の 1 件を数えるときの早いほう。
- 行数の上限は、6 理由 × 11 行 = 毎分 66 行。
- 持つのは理由ごとの窓の開始時刻と件数だけで、攻撃の量で増えない。10、60 秒は固定値。
- 件数はメモリ上だけにある。プロセスが止まると、まだ出していない分は失われる。

## 4. 仕組み

dusty は改造しない。

### 4.1 `src/refused.zig`(新規)

理由の型、洪水対策、差し替えられる出力先を持つ(`audit` と同じ形)。時刻は引数で受け取る。

「数える」と「書く」を分ける。数える操作は自分の mutex だけを使って戻り、書くべき行を返す。**書き出しは、接続の台帳の mutex を放してから行う**(stderr が詰まっても、読み書きが止まらないように)。

### 4.2 `conn_guard.zig`

`Guard` が `refused` を持つ(null なら記録しない)。`Conn` に次を足す。

| 項目 | 立つとき | 使い道 |
|---|---|---|
| `received` | 読み取りでバイトが届いた。応答の完了で下ろす | `incomplete` の判定 |
| `answering` | 要求がミドルウェアに届いた。応答の完了で下ろす | dusty の拒否と、通常の応答の区別 |
| `hung_up` | 送信側を閉じた(`shutdown(.send)`) | 以後の読み残しの受信を数えない |
| `reported` | この接続の 1 件を記録した | 重複を防ぐ |

記録する場所:

- `admit`: 閉じるときは `max_connections` か `max_connections_per_ip`、追い出したときは `evicted`。メモリ不足で閉じた場合は記録しない。
- `sweep`: `first` か `header` の段階で、読み取り待ちのまま期限を過ぎたら `header_timeout`。
- `release`: `received` で、`first` か `header` の段階で、`answering`、`hung_up`、`cut`、`reported` のどれでもなければ `incomplete`。

`hung_up` が要るのは、dusty が閉じる前に読み残しを受信するため。これがないと、本文を読まずに断ったアップロードが `incomplete` になる。

### 4.3 `guard_io.zig`

- `operate` の `net_write`: `answering` でない接続に、`HTTP/1.1 NNN` で始まる書き込みがあれば、`invalid` と `status=NNN` を記録する。`answering` でないときに応答を書くのは、dusty の手前の拒否だけ。バイト列は `header` と `data` にまたがりうる。
- `netShutdown(.send)`: `hung_up` を立てる。
- `answerBegins`、`answerDone` を足す。`answerDone` は、接続の段階も「次の要求待ち」にする(ルートに一致しない要求は `requestDone` を通らないため)。

### 4.4 `access.zig`

ミドルウェアの `execute` で `answerBegins`、`onComplete` で `answerDone` を呼ぶ(`ACCESS_LOG=false` でも呼ぶ)。`onComplete` は応答を書き終えた後に呼ばれる。処理関数ではなくミドルウェアで呼ぶのは、ルートに一致しない要求が処理関数を通らないため。`Config` に `GuardIo` を足す。

### 4.5 `server.zig`、`main.zig`、`dev_main.zig`

`refused` を作って `Guard` につなぐ。`ACCESS_LOG=false` ならつながない。

## 5. 限界

- dusty の拒否を「`answering` でないときの応答」で判断する。dusty が応答の書き方を変えると壊れるので、実物の dusty を動かすテストで押さえる。
- `invalid` は、ステータスコードより細かい原因が分からない。
- ブラウザの先行接続は、何も送らないまま `HEADER_TIMEOUT` に達すると `header_timeout` になる。
- 前の要求に続けて届いた(pipeline の)途中のヘッダは、keep-alive の時間切れ扱いになり、記録されないことがある。
- 攻撃中は、超えた分の接続元が分からない。

## 6. テスト

- **単体(`refused`)**: 10 件目と 11 件目の境目、窓の終わりの集計、理由ごとに独立していること、出力先がないこと。
- **単体(`conn_guard`)**: 各理由が出る条件と出ない条件(keep-alive の時間切れ、何も送らずに閉じる、`hung_up` の後の受信、切った接続の `release`)。書き出しが台帳の mutex の外であること。
- **実物の dusty(`guard_io`)**: 不正なヘッダ(400)、大きすぎるヘッダ(431)、未知の `Expect`(417)で 1 件ずつ出る。正常な要求、ルートに一致しない要求、本文を読まずに断る要求では出ない。
- **e2e(`scripts/conn_test.py`)**: 各理由の行が出る。`?key=` を含む壊れた要求でキーが出ない。大量の時間切れで行数が上限を超えず、`suppressed` が出る。`ACCESS_LOG=false` で消える。
- 既存のスクリプトで `scope=access` の行を数えたり解析したりしている箇所が、新しい行で壊れないこと。

## 7. 文書

`docs/ops.md`(行の形、`refused` の一覧、`peer` の意味、行数の上限)。
