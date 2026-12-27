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
| `header_timeout` | ヘッダの途中で `HEADER_TIMEOUT` に達したので切った | 同上 |
| `no_data_timeout` | 新しい接続が何も送らないまま `HEADER_TIMEOUT` に達したので切った | 同上 |
| `max_connections` | 全体の上限で、新しい接続を閉じた | 閉じた接続の相手 |
| `max_connections_per_ip` | 接続元ごとの上限で、新しい接続を閉じた | 同上 |
| `evicted` | 上限で場所を空けるため、待機中の keep-alive 接続を閉じた | 追い出した接続の相手 |

- `peer` は TCP の相手のアドレス(ポートなし)。ヘッダを読み切れていないので、`TRUSTED_PROXIES` と `CLIENT_IP_HEADER` は通らない。リバースプロキシの後ろではプロキシのアドレスになる。普通の行の `ip` とは意味が違うので、名前を分ける。
- URL、ヘッダ、受け取ったバイト列は出さない。解析に失敗した断片には `?key=` が入りうる。
- 1 つの接続につき、出すのは多くても 1 件。
- `status` と `suppressed` は、JSON では数値で出す。

`ACCESS_LOG=false` は、この行も止める。新しい環境変数は作らない。

## 3. 洪水対策

- 理由ごとに、60 秒の窓で 10 行まで 1 行ずつ出す。窓は、その理由の最初の 1 件で始まる。
- 超えた分は数だけ数え、超えた分があれば(N が 1 以上)、窓が終わったら `suppressed=N` の行を 1 つ出す。行にするのは、見張りのタスク(1 秒ごと)が窓の終わりを見つけたときか、次の 1 件を数えるときの早いほう。
- 行数の上限は、7 理由 × 11 行 = 毎分 77 行。
- 持つのは理由ごとの窓の開始時刻と件数だけで、攻撃の量で増えない。10、60 秒は固定値。
- 件数はメモリ上だけにある。プロセスが止まると、まだ出していない分は失われる。

## 4. 仕組み

dusty は改造しない。

### 4.1 `src/refused.zig`(新規)

理由の型、洪水対策、差し替えられる出力先を持つ(`audit` と同じ形)。時刻は引数で受け取る。

「数える」と「書く」を分ける。数える操作は自分の mutex だけを使って戻り、書くべき行を返す。**書き出しは、接続の台帳の mutex を放してから行う**(stderr が詰まっても、読み書きが止まらないように)。

**行を書くのは、専用のタスク 1 つだけ。** どこで数えた行も `Guard` の固定長の待ち行列に置き、このタスクが 1 秒ごとに書く。数えた順に出るので、件数の行が次の窓の行より後になることはない。見張りと接続のタスクは、この行のために stderr を待たない。`debug` の時間切れの行(件数にまとめる)も、このタスクが書く。

### 4.2 `conn_guard.zig`

`Guard` が `refused` を持つ(null なら記録しない)。`Conn` に次を足す。

| 項目 | 立つとき | 使い道 |
|---|---|---|
| `received` | 読み取りでバイトが届いた。応答の完了で下ろす | `incomplete` の判定 |
| `answering` | 要求がミドルウェアに届いた。応答の完了で下ろす | dusty の拒否と、通常の応答の区別 |
| `hung_up` | 送信側を閉じた(`shutdown(.send)`)か、読み取りの待ちがサーバーの停止で取り消された | zup が手放した接続を、拒否と数えない |
| `reported` | この接続の 1 件を記録した | 重複を防ぐ |

記録する場所:

- `admit`: 閉じるときは `max_connections` か `max_connections_per_ip`、追い出したときは `evicted`。メモリ不足で閉じた場合は記録しない。
- `sweep`: `first` か `header` の段階で、読み取り待ちのまま期限を過ぎたら、`received` なら `header_timeout`、そうでなければ `no_data_timeout`。
- `release`: `received` で、`first` か `header` の段階で、`answering`、`hung_up`、`cut`、`reported` のどれでもなければ `incomplete`。

`hung_up` は、閉じる途中の受信を次の要求と数えないための守り。zup の今の設定(dusty 側の期限なし、zio なし)では、dusty は送信側を閉じた後に 1 秒待つだけで受信しないので、働くことはない。dusty が読み残しを受信する設定になっても、本文を読まずに断ったアップロードが `incomplete` にならない。

### 4.3 `guard_io.zig`

- `operate` の `net_write`: `answering` でない接続に、`HTTP/1.1 NNN` で始まる書き込みがあれば、`invalid` と `status=NNN` を記録する。`answering` でないときに応答を書くのは、dusty の手前の拒否だけ。バイト列は `header` と `data` にまたがりうる。
- `netShutdown(.send)`: `hung_up` を立てる。
- `operate` の `net_read`: 取り消された(サーバーの停止)ら `hung_up` を立てる。ヘッダの途中で止めた接続を `incomplete` にしない。
- `answerBegins`、`answerDone` を足す。`answerDone` は、接続の段階も「次の要求待ち」にする(`requestDone` を通らない応答があっても、次の待ちを keep-alive と扱うため。今は `router.any` がすべての要求を処理関数に届けるので、そういう応答はない)。

### 4.4 `access.zig`

ミドルウェアの `execute` で `answerBegins`、`onComplete` で `answerDone` を呼ぶ(`ACCESS_LOG=false` でも呼ぶ)。`onComplete` は応答を書き終えた後に呼ばれる。処理関数ではなくミドルウェアで呼ぶのは、応答が処理関数から戻った後に書かれ、書き終えた後に呼ばれるのはミドルウェアの `onComplete` だけだから。`Config` に `GuardIo` を足す。

### 4.5 `server.zig`、`main.zig`、`dev_main.zig`

`refused` を作って `Guard` につなぐ。`ACCESS_LOG=false` ならつながない。`server.zig` は、見張りのほかに、待ち行列を書くタスクを起動する。

## 5. 限界

- dusty の拒否を「`answering` でないときの応答」で判断する。dusty が応答の書き方を変えると壊れるので、実物の dusty を動かすテストで押さえる。
- `invalid` は、ステータスコードより細かい原因が分からない。
- ブラウザの先行接続やヘルスチェックは、`no_data_timeout` になりうる。理由を分けてあるので、`header_timeout` の行数の枠は使わない。
- 前の要求に続けて届いた(pipeline の)途中のヘッダは、keep-alive の時間切れ扱いになり、記録されないことがある。
- 攻撃中は、超えた分の接続元が分からない。
- 停止で手放した接続の判定は、読み取りを取り消すのがサーバーの停止だけであることが前提。dusty に期限を持たせるか zio を入れると、期限の取り消しで本物の `incomplete` が隠れる。
- `refused` の行は、最大 1 秒遅れて出る。停止の直前の分と、ログの読み手が長く詰まって待ち行列からあふれた分は失われる。

## 6. テスト

- **単体(`refused`)**: 10 件目と 11 件目の境目、窓の終わりの集計、理由ごとに独立していること、出力先がないこと。
- **単体(`conn_guard`)**: 各理由が出る条件と出ない条件(keep-alive の時間切れ、何も送らずに相手が閉じる、`header_timeout` と `no_data_timeout` の区別、`hung_up` の後の受信、切った接続の `release`)。書き出しが台帳の mutex の外であること。
- **実物の dusty(`guard_io`)**: 不正なヘッダ(400)、大きすぎるヘッダ(431)、未知の `Expect`(417)で 1 件ずつ出る。正常な要求、`OPTIONS *`、本文を読まずに答える要求では出ない。
- **e2e(`scripts/conn_test.py`)**: 各理由の行が出る。`?key=` を含む壊れた要求でキーが出ない。大量の時間切れで行数が上限を超えず、`suppressed` が出る。`ACCESS_LOG=false` で消える。
- 既存のスクリプトで `scope=access` の行を数えたり解析したりしている箇所が、新しい行で壊れないこと。

## 7. 文書

`docs/ops.md`(行の形、`refused` の一覧、`peer` の意味、行数の上限)。
