# zup: 操作の記録の精度 設計

日付: 2026-12-27 / Issue: #53 / 前提: [アクセスログと操作の記録](2026-12-27-zup-access-log-design.md)

## 1. 目的と範囲

`audit` の行から、実際に何が起きたかを読み分けられるようにする。直すのは 3 つ。

- 同じ理由にまとまっている、違う出来事を分ける。
- 状態が変わっていない操作を、変えたとして記録しない。
- 実際に変えた操作の記録を、落とさない。

利用者に見える画面と応答、行の形式、event の名前と level、項目は変えない。

範囲の外:

- `upload_refused` の `rate_limited` を、全リクエストの上限と認証失敗の上限に分けること。
- 登録、メールの確認、パスワードの再設定の、再試行による記録の抜け(4.3)。

## 2. 理由

既存の名前は、残るほうの意味に使い続け、分けるほうに新しい名前を付ける。

| event | 場面 | `reason` |
|---|---|---|
| `register_refused` | フォームの時刻の署名がない、または不正 | `form` |
| `register_refused` | 送信が速すぎる(表示から 5 秒未満。未来の時刻を含む) | `form_too_early`(新規) |
| `register_refused` | フォームが古い(24 時間超) | `form_expired`(新規) |
| `register_refused`、`password_reset_refused` | captcha のトークンがない、長すぎる、または提供元が拒否した | `captcha` |
| `register_refused`、`password_reset_refused` | 提供元に問い合わせられない、または応答が使えない | `captcha_unavailable`(新規) |
| `login_failed`、`password_reset_refused` | 接続元の上限 | `rate_limited` |
| `login_failed` | アドレスと接続元の組の上限 | `address_rate_limited`(新規) |
| `password_reset_refused` | アドレスの 1 時間 3 通の上限 | `address_rate_limited`(新規) |

- 時刻の署名の鍵は起動ごとに変わる。再起動の前に開いた画面の送信は `form` になる。
- ログインの `address_rate_limited` は「1 つの接続元が 1 つのアドレスを繰り返し試した」ことを示す。複数の接続元から 1 つのアカウントを狙う試みは、この理由では分からない。
- 再設定の `address_rate_limited` のとき、画面の応答は今までと同じ(アドレスの有無を知らせない)。

### 2.1 ログインを断る理由

`ui.refusal` は画面の文言ではなく、列挙型(`not_confirmed`、`not_approved`、`banned`)を返す。文言と `audit` の理由は、この型から網羅的な `switch` で決める。`reasonOf`(文言を比べ、知らない文言を `banned` にする)はなくす。判定の順(確認、承認、BAN)は変えない。

## 3. 状態が変わったときだけ記録する

### 3.1 BAN と解除

- `setBanned` の SQL の条件に `banned <> ?` を足す。今の SQL は `updated_at` も書くので、MySQL は状態が同じでも 1 行を変えたと返す。
- 管理画面の処理は「変えた」「もともとその状態」「断る」を区別し、`user_banned` / `user_unbanned` は「変えた」ときだけ記録する。
- セッションの破棄は、「変えた」と「もともとその状態」の両方で今までどおり行う。
- 画面の応答は変えない(どちらも完了の表示)。
- もともとその状態のときは、`users.updated_at` も変わらなくなる。

### 3.2 ファイルの削除

- `deleteUpload` は、行を消したかを `bool` で返す。
- 自分のファイルを 1 件消すときは、`true` のときだけ `delete` を記録する。ファイルの削除と応答は変えない。
- 全件削除は、`true` の行だけ `delete` を記録する。行が先に消えていても、ファイルは今までどおり片づける。

管理者による削除、ユーザーの削除、承認、却下は、今でも行を変えたかを見て記録している。

## 4. 再試行で記録を落とさない

`db/mysql.zig` は、接続が切れると同じ文を 1 回だけ再試行する。1 回目が反映された後に切れると、2 回目は「0 件」を返すので、実際に行った操作が記録されない。

### 4.1 規則

行を変えたかを返す文のうち、次のものは、**再試行した場合は 0 件でも「変えた」とみなす**。

- `deleteUpload`
- `adminDeleteUpload`
- `setBanned`
- `acceptUser`
- `rejectUser`
- `deleteUser`

呼び出し側の型と流れは変わらない。承認と却下の通知メールも、これで送られるようになる。

### 4.2 代わりに起きること

1 回目が反映されないまま接続が切れ、かつ、ほかの操作が同じ状態にしていた場合も「変えた」になる。このとき、記録と通知メールが 2 回になることがある。接続断と競合が重なった場合だけで、監査では抜けるより余分に残るほうを選ぶ。

画面の処理は、変える前に権限と状態を調べている。SQL の条件だけが断る場合(調べた後に相手が管理者になった、など)と接続断が重なると、断られた操作が記録されうる。

### 4.3 対象にしないもの

登録、メールの確認、パスワードの再設定は、再試行の結果がエラーや自動ログインの分岐になり、同じ規則を当てられない。`docs/ops.md` に、接続断のときは記録が抜けることがあると書く。

## 5. 変更する単位

| 単位 | 変更 |
|---|---|
| `src/audit.zig` | `Reason` に 4 つ追加 |
| `src/db/mysql.zig` | `deleteUpload` が `bool`、`setBanned` の条件、4.1 の実行経路 |
| `src/fake_db.zig` | `deleteUpload` が `bool` |
| `src/web/ui.zig` | `refusal` の型、ログインの上限の理由 |
| `src/web/register_ui.zig`、`src/web/password_ui.zig` | 理由の割り当て |
| `src/web/admin_ui.zig` | BAN と解除の記録の条件 |
| `src/web/uploads_ui.zig` | 削除の記録の条件 |

## 6. テスト

- **操作ごと**(fake の DB): 2 章の各理由が出る。BAN と解除を 2 回押して 1 行。削除の途中で行が消えたら `delete` が出ない(fake の `during_delete`)。全件削除でも同じで、ファイルは残らない。
- **実 DB**(MariaDB と MySQL): `updated_at` が変わる値を渡しても、`setBanned` の 2 回目が `false`。`deleteUpload` の 2 回目が `false`。この 2 つは fake では確かめられない。
- **再試行**(実 DB): サーバー側で接続を切り、行に一致しない 6 つの文が「変えた」を返すことを確かめる。切らなければ「変えていない」。反映の後で切れる場面は再現しない。
- `scripts/e2e.sh` の `reason=(honeypot|form)` の行は、速すぎる送信の理由が変わるので直す。

## 7. 文書

`docs/ops.md` の `audit` の表(理由の一覧、アドレスの上限の説明)、フォームの `form` と再起動の関係、4.2 と 4.3 の注意。
