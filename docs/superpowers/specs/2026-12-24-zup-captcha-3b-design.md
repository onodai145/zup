# zup 第3b段階(キャプチャ: reCAPTCHA v2、Cloudflare Turnstile、hCaptcha)設計仕様書

- 日付: 2026-12-24
- 対象: 第3段階のうち 3b。旧 uPste の reCAPTCHA の移植(登録とパスワードリセットの依頼のフォーム)。移植にあたり、提供元を、設定で選べるようにする。
- 親の仕様: `2026-12-18-zup-core-design.md`(コア仕様)、`2026-12-21-zup-web-ui-2d-design.md`(登録とリセット。honeypot、最短時間、回数制限。reCAPTCHA を「外部のスクリプトを使わない方針(CSP)に反する」として第3段階に置いた)、`2026-12-18-zup-web-ui-2a-design.md`(CSP、第10節)、`2026-12-23-zup-image-3a-design.md`(3a。第3段階のもう半分)。
- 状態: 承認済み(2026-12-24)。実装は `docs/superpowers/plans/2026-12-24-zup-captcha-3b.md` のとおり。第 11 節の 1 と 2 は、実装のあと、ブラウザで確かめた。

## 1. 目的と範囲

登録と、パスワードリセットの依頼のフォームに、人間かどうかを確かめる仕組みを足す。旧 uPste は、この 2 つのフォームに、reCAPTCHA v2 のチェックボックスを出していた(`RECAPTCHA_PUBLIC_KEY` と `RECAPTCHA_PRIVATE_KEY` が設定されたときだけ。旧の `g-recaptcha-response` を検証し、失敗は「A valid captcha is required.」)。

zup には、すでに、honeypot、投稿の最短時間、送信元ごとの回数制限がある(2d)。キャプチャは、そこへ足す層で、**設定したときだけ有効**になる。

旧との違いは、提供元を選べること。旧は reCAPTCHA だけだった。いまの主流に合わせて、次の 3 つを選べるようにする。

| 提供元 | 設定の値 |
|---|---|
| Google reCAPTCHA v2(チェックボックス。旧と同じ) | `recaptcha` |
| Cloudflare Turnstile | `turnstile` |
| hCaptcha | `hcaptcha` |

3 つは、検証のしくみがほぼ同じ(サーバーが秘密鍵とトークンを POST し、JSON の `success` を見る)なので、**実装は 1 つ**で、提供元ごとの違いは、1 つの表(第4節)に持つ。

### 含めないもの

| 項目 | 理由 |
|---|---|
| reCAPTCHA v3、Enterprise 版、invisible 版 | 点数の閾値や操作名など、設定が増える。v2 のチェックボックスと同じ形(トークン 1 つ)の 3 つに絞る |
| 自前の proof-of-work | 別の実装(専用の JS の作成と配信、サーバー側のチャレンジ)になる。必要になってから、別の仕様にする |
| ログイン、アップロードの API、そのほかのフォーム | 旧になく、ログインには回数制限がある。API は鍵で守られる |
| 複数の提供元の同時使用、フォームごとの出し分け | 1 つの設定で、2 つのフォームに、同じ提供元を使う |
| 応答の `hostname` の検査 | 秘密鍵がこのサイトのものなら、トークンは、このサイトのキーでしか作れない。提供元のなかで、`hostname` は、高負荷のとき返らないことがある(hCaptcha) |

## 2. 決定事項

| 項目 | 決定 |
|---|---|
| 既定 | **無効(`none`)**。設定しなければ、2d のとおり(画面も、CSP も、変わらない) |
| 提供元 | `recaptcha`、`turnstile`、`hcaptcha`。表で持つ(第4節) |
| 検証 | サーバーが libcurl で、提供元に POST する(第6節)。メールで使っている libcurl を、そのまま使う(新しい依存はない) |
| 検証の失敗 | **通さない**。届かない、時間切れ、想定外の応答は、503 で「確認できませんでした。もう一度」(第6節) |
| 適用先 | 登録と、リセットの依頼。旧と同じ 2 つ |
| 順序 | 回数制限、honeypot、最短時間、入力形式の検査、**キャプチャ**、DB の検索、bcrypt(第7節) |
| CSP | キャプチャを出すページだけ、その提供元の許可先を足す。ほかのページは変えない(第5節) |
| 旧の設定 | `RECAPTCHA_PUBLIC_KEY` と `RECAPTCHA_PRIVATE_KEY` が、`CAPTCHA_PROVIDER` なしで、両方設定されていれば、reCAPTCHA v2 として読む(旧 PHP と共存する間、`.env` を書き換えずに済む) |
| 訪問者の IP | 検証に、`remoteip` として送る(信頼できるプロキシを考慮した、zup が決めた接続元) |

## 3. 設定

| 変数 | 既定 | 意味 |
|---|---|---|
| `CAPTCHA_PROVIDER` | `none` | `none`、`recaptcha`、`turnstile`、`hcaptcha`。大文字小文字は区別しない。それ以外は、起動を止める(`error.InvalidSetting`) |
| `CAPTCHA_SITE_KEY` | なし | 画面に出す、公開のキー |
| `CAPTCHA_SECRET_KEY` | なし | 検証に使う、秘密のキー。**ログにも、画面にも出さない** |
| `CAPTCHA_VERIFY_URL` | 提供元の表の値 | 検証の URL の差し替え。テスト用の偽のサーバーと、提供元の別のエンドポイント(Turnstile の中国向けなど)のため。`https://` が普通。`http://` は、テストのためだけに許し、起動時に警告を出す |

- `CAPTCHA_PROVIDER` が `none` 以外で、キーのどちらかがないか空なら、**起動を止める**(`error.MissingSetting`。2d の `MAIL_*` と同じ考え)。キーに、制御文字や空白があれば `error.InvalidSetting`。
- 旧の名前: `CAPTCHA_PROVIDER` が未設定(または空、`null`)で、`RECAPTCHA_PUBLIC_KEY` と `RECAPTCHA_PRIVATE_KEY` が、どちらも設定されていれば、`recaptcha` として、この 2 つをキーに使う。片方だけなら、無効(旧もそうだった。旧のコードは、設定の判定に、同じ公開キーを 2 回見ていた)。`CAPTCHA_PROVIDER` を設定したら、旧の名前は無視する。
- 設定の読み取りと検査は、`src/config.zig` が受け持ち、キャプチャの設定は、`captcha.Settings`(第9節)にまとめる。`null` と `(empty)` の扱いは、ほかの設定と同じ(`setValue`)。

## 4. 提供元の表

`src/captcha.zig` の、コンパイル時の表。実装は、これを引くだけ。

| | reCAPTCHA v2 | Turnstile | hCaptcha |
|---|---|---|---|
| スクリプト | `https://www.google.com/recaptcha/api.js` | `https://challenges.cloudflare.com/turnstile/v0/api.js` | `https://js.hcaptcha.com/1/api.js` |
| ウィジェットの `div` のクラス | `g-recaptcha` | `cf-turnstile` | `h-captcha` |
| サイトキーの属性 | `data-sitekey` | `data-sitekey` | `data-sitekey` |
| トークンのフィールド | `g-recaptcha-response` | `cf-turnstile-response` | `h-captcha-response` |
| 検証の URL | `https://www.google.com/recaptcha/api/siteverify` | `https://challenges.cloudflare.com/turnstile/v0/siteverify` | `https://api.hcaptcha.com/siteverify` |
| 検証の追加の項目 | なし | なし | `sitekey` |
| CSP の追加 | 第5節 | 第5節 | 第5節 |

出典は、各提供元の公式ドキュメント(2026-12-24 に読んだ): reCAPTCHA の display、verify、FAQ。Turnstile の client-side rendering、server-side validation、Content Security Policy。hCaptcha の docs のトップと configuration。

## 5. 画面と CSP

### 5.1 画面

登録のフォームと、リセットの依頼のフォームの、送信ボタンの前に、ウィジェットを出す。

```html
<div class="g-recaptcha" data-sitekey="…"></div>
<script src="https://www.google.com/recaptcha/api.js" async defer></script>
```

(クラスと URL は、提供元の表のとおり。)提供元のスクリプトは、ウィジェットを描き、トークンを、フォームの隠しのフィールドとして足す。**インラインのスクリプトも、`style` の属性も使わない**(CSP が禁じる)。サイトキーは、`attr` でエスケープして出す。JavaScript が無効なときは、ウィジェットが出ず、トークンも付かないので、`<noscript>` で、JavaScript が要ることを伝える。

エラーでフォームを出し直すとき(422、429、503)も、ウィジェットを出す。トークンは 1 回しか使えない(第6節)ので、出し直したフォームは、解き直しになる。

### 5.2 CSP

いまの CSP(`src/web/ui.zig` の `csp`)は、`default-src 'none'; style-src 'self'; script-src 'self'; img-src 'self' data:; connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'`。キャプチャを出す 2 つのページ(エラーの出し直しを含む)だけ、次を足す。ほかのページの CSP は、変えない。

| 提供元 | 足す許可 |
|---|---|
| reCAPTCHA | `script-src` に `https://www.google.com/recaptcha/ https://www.gstatic.com/recaptcha/`、`frame-src` に `https://www.google.com/recaptcha/ https://recaptcha.google.com/recaptcha/`、`connect-src` に `https://www.google.com/recaptcha/` |
| Turnstile | `script-src` と `frame-src` に `https://challenges.cloudflare.com` |
| hCaptcha | `script-src`、`frame-src`、`style-src`、`connect-src` に `https://hcaptcha.com https://*.hcaptcha.com` |

- 出典は、各提供元の公式ドキュメント。**reCAPTCHA と Turnstile は、`style-src` について、書いていない。** ブラウザで実際に確かめ(第10節)、足りなければ、その提供元の許可先に足す(`unsafe-inline` は足さない。足りないのが、提供元の CSS の読み込みなら、その提供元のホストを足す)。
- `default-src 'none'` のままなので、`frame-src` は、足したときだけ開く。`form-action 'self'` は変えない(フォームは、zup に送る)。
- 実装: `ui.Response` に、任意の `captcha: ?captcha.Provider = null` を足し、`headers()` が、CSP を、`captcha.cspFor(provider)`(コンパイル時に組み立てた文字列の表)にする。`null` なら、いまの `csp` と、同じバイト列。

### 5.3 ほかの変更

- フォームの CSS: ウィジェットの周りの余白だけ(`app.css`)。
- 登録とリセットの依頼のページの、`Cache-Control` は、いまのまま(`no-store`)。

## 6. 検証

`src/captcha.zig`(表、設定、判定)と `src/captcha/verify_curl.zig`(libcurl)。

### 6.1 要求

`POST {検証の URL}`、`Content-Type: application/x-www-form-urlencoded`。本文は、`secret`、`response`(トークン)、`remoteip`(信頼できる接続元)、hCaptcha では、さらに `sitekey`。値は、パーセントエンコードする。**秘密鍵は、本文にだけ載せ、URL にも、ログにも載せない。**

- libcurl の `curl_easy` を、検証ごとに 1 つ(2d のメールと同じ)。接続のタイムアウト 3 秒、全体 5 秒。
- 証明書とホスト名は、いつも検証する。**リダイレクトは追わない。** 使えるプロトコルは `https`(`CAPTCHA_VERIFY_URL` が `http://` のとき、`http` も)。
- 応答は、16 KiB までを読む(超えたら、失敗)。
- libcurl の初期化(`curl_global_init`)は、メールかキャプチャのどちらかが有効なら、起動のときに 1 回(いまは、メールが有効なときだけ)。

### 6.2 判定

応答の本文を、JSON として読み、`success` が、真偽値の `true` なら、通す。ほかは、すべて通さない(`false`、`success` がない、JSON でない、HTTP の状態が 200 でない)。

| 結果 | ユーザーに見えるもの | ログ |
|---|---|---|
| 通った | 先へ進む | なし |
| トークンがない、空、4096 バイトを超える | 422「A valid captcha is required.」(旧と同じ文言)。提供元へは問い合わせない | `warn`: 送信元(値は書かない) |
| `success` が `false` | 同上(422) | `warn`: 送信元と、`error-codes` の最初の 3 つ(`[a-z-]` だけで 40 文字まで。それ以外は捨てる。ログの偽造を防ぐ) |
| 届かない、時間切れ、HTTP が 200 でない、JSON でない | 503「The captcha could not be checked. Please try again in a moment.」 | `warn`: 理由(`curl` の結果の名前、HTTP の状態)。秘密鍵と応答の本文は書かない |

- `error-codes` に `invalid-input-secret` や `missing-input-secret` が出るのは、運用の設定の誤り。ユーザーには、422 の同じ文言しか見えないので、運用者は、ログで気づく。
- トークンは、1 回しか検証できない(reCAPTCHA は 2 分、Turnstile は 300 秒、hCaptcha は 120 秒の有効期間)。フォームを出し直すと、解き直しになる。
- 検証は、リクエストを処理するスレッドで、同期で行う(メールの送信とは違い、結果を待つ)。時間は、最大 5 秒。1 つの送信元が、回数制限(登録とリセットの依頼のそれぞれ)を超えて、検証を起こすことはない(回数制限は、検証の前)。

## 7. 適用先と順序

### 7.1 登録(`POST /register`)

いまの順序(2d)に、キャプチャを、入力形式の検査のあとに足す。

1. 回数制限(いまのまま。429)
2. honeypot(422)
3. 最短時間(422)
4. 名前、メール、パスワードの**形式**の検査(いまのまま。422)
5. **キャプチャ**(新しい。422 か 503)
6. 名前とメールの**重複**の検索(DB)
7. bcrypt、登録

- 形式の検査を先にするのは、打ち間違いのたびに、解き直させないため。
- 重複の検索と bcrypt を、キャプチャの後にするのは、ボットが、キャプチャなしで、名前とメールの存在を調べたり、bcrypt の計算を起こしたりできないようにするため。
- キャプチャが無効なら、5 は何もしない。

### 7.2 リセットの依頼(`POST /password/email`。新しいパスワードを設定する `POST /password/reset` には付けない)

1. 回数制限(いまのまま。429)
2. メールの形式(いまのまま。422)
3. **キャプチャ**(新しい)
4. リンクのメール(いまのまま)

(リセットの依頼には、honeypot も最短時間もない。2d のとおり。)

### 7.3 表示

2 つのフォームの GET も、エラーの出し直しも、キャプチャが有効なら、ウィジェットと CSP を出す。

## 8. ログ

2d の形式(`warn`、送信元は `{f}` と `std.zig.fmtString`)に合わせる。

- 起動: `captcha: on ({provider})`、無効なら何も出さない。`CAPTCHA_VERIFY_URL` が `http://` なら、`captcha: CAPTCHA_VERIFY_URL is plain http: for tests only`(`warn`)。
- 要求: 第6節の表のとおり。**秘密鍵、サイトキー以外のキー、トークン、応答の本文は、書かない。**

## 9. 構成と導入

### 9.1 ファイル

| ファイル | 役割 |
|---|---|
| `src/captcha.zig`(新) | 提供元の表、`Settings`、ウィジェットの HTML の部品、`Csp`(CSP の許可先)、リクエストの本文の組み立て、応答の判定(`verdictOf`)、`Checker`(検証の関数を受け取る) |
| `src/captcha/verify_curl.zig`(新) | libcurl での POST(メールの `smtp_curl.zig` と同じ作り) |
| `src/config.zig` | `captcha: captcha.Settings`、旧の名前の互換、検査 |
| `src/web/ui.zig` | `cspFor`(CSP の組み立て)、`Response.captcha`、`headers()` の CSP、`State.captcha: ?*captcha.Checker` |
| `src/web/register_pages.zig`、`register_ui.zig`、`password_pages.zig`、`password_ui.zig` | ウィジェット、順序、メッセージ |
| `src/main.zig` | 起動(`curl_global_init` の共有、`Checker` の組み立て) |
| `src/web/assets/app.css` | ウィジェットの余白 |
| `src/captcha_tests.zig`(新)、`scripts/fake-siteverify.py`(新)、`scripts/test-captcha.sh`(新) | `test-captcha` の結合テストと、e2e と共用する偽の提供元 |
| `scripts/e2e.sh`、`.github/workflows` | e2e の追加、`test-captcha` の実行 |
| `docs/ops.md`、`docs/docker.md`、`deploy/docker/zup.env.example`、`README.md` | 設定、プライバシー、導入 |

- **`Checker` の形**: `captcha.Checker{ settings, verify: Verify }`。`Verify` は、`{ ctx, run }` で、`run(ctx, arena, url, body)` が `union{ http: {status, body}, failed: 理由 }` を返す。本番は libcurl、単体テストは偽の関数。
- **`zup-dev`**(C のライブラリを使わない開発用のサーバー)は、キャプチャを使わない(`State.captcha` は、いつも `null`)。スモークの 86 本は、変えない。
- 新しい C のライブラリはない(libcurl は、2d から)。`build.zig` に、`verify_curl.zig` を、メールのテストと同じ形で試すステップ `test-captcha` を足す。

### 9.2 導入する側

- キーは、各提供元の管理画面で作る。**秘密鍵は、`.env` に書き、リポジトリに入れない。**
- **プライバシー**(`docs/ops.md` に書く): 有効にすると、登録とリセットの依頼のページを開いた訪問者のブラウザが、提供元に接続する(スクリプトと iframe)。サーバーは、検証のたびに、訪問者の IP を、提供元に送る。
- Docker: 環境変数を足すだけ(イメージは、変えない)。コンテナから、提供元へ、HTTPS で出られること。

## 10. テスト

- **単体**:
  - 提供元の表の整合(3 つ全部。クラス、フィールド名、URL)。
  - 設定: 既定は無効、3 つの値、大文字小文字、不正な値で起動停止、キーの欠け、旧の名前の互換(両方で `recaptcha`、片方だけで無効、`CAPTCHA_PROVIDER` が優先)、`CAPTCHA_VERIFY_URL`。
  - `cspFor`: `null` で、いまの `csp` と同じバイト列。3 つの提供元で、足した許可が、表のとおり。ほかのディレクティブが変わらない。
  - ウィジェットの HTML: クラス、サイトキー(エスケープ)、スクリプトの URL。無効なら、何も出ない。
  - リクエストの本文: エンコード、hCaptcha の `sitekey`、`secret` の位置。
  - 応答の判定: `success: true` だけが通る。`false`、欠け、型違い、JSON でない、空、巨大、`error-codes` の整形(ログ用)。
  - 登録とリセットの依頼(偽の検証関数): 順序(honeypot、最短時間、形式の検査が、キャプチャより先。重複の検索と bcrypt が、あと)。通る、通らない(422)、届かない(503)。トークンなしは、検証関数を呼ばない。無効なら、いままでのテストが、そのまま通る。エラーの出し直しにも、ウィジェットと CSP がある。`Response.captcha` が null のとき、CSP が変わらない。
- **`test-captcha`**: `scripts/test-captcha.sh start` が、127.0.0.1 の偽の提供元(`scripts/fake-siteverify.py`。e2e と共用)を起こし、`verify_curl` が、本文を正しく送り、応答を受け取り、時間切れと、接続拒否と、巨大な応答と、リダイレクトを、判定できること。
- **e2e**: `scripts/fake-siteverify.py`(トークンが `good` なら成功、それ以外は失敗)を使い、実バイナリで、登録とリセットの依頼を、成功、失敗(422)、届かない(503)で確かめる。キャプチャが無効のときは、2d のテストが、そのまま通る。
- **ブラウザ(Chromium と Firefox、400px を含む)**: 各提供元の**公式のテスト用キー**(常に通る)で、実際のウィジェットが出て、解けて、登録のフォームが送れること。CSP の違反とコンソールのエラーがないこと。reCAPTCHA と Turnstile の `style-src` を、ここで確かめる(第5.2 節)。hCaptcha は `localhost` と `127.0.0.1` を受け付けないので、別のホスト名(`files.localhost` など)で確かめる。**提供元へ、実際に通信する**(ブラウザの確認は、実行前に許可を取る)。
- **Docker**: イメージで、キャプチャを有効にして起動し、ログに `captcha: on` が出て、登録のページに、ウィジェットと CSP が出ること(検証の通信は、スモークでは行わない)。

## 11. 未検証とリスク

1. **`style-src`**: reCAPTCHA と Turnstile のドキュメントは、書いていない。ブラウザで確かめて、足りなければ足す(第5.2 節)。→ **確認済み(2026-12-24)**: headless の Chromium 159 で、3 つの提供元の公式のテスト用キーを使い、登録とリセットの依頼の両方を通した。reCAPTCHA と Turnstile は、`style-src` に提供元を足さなくても、CSP の違反は出なかった(hCaptcha は表のとおり足してあり、違反なし)。ただし、テスト用キーは、画像を選ぶなどの本物の課題を出さない。**本番のキーでの課題の画面は未確認**。
2. **トークンの長さの上限(4096)**: ドキュメントに、上限の記述があるのは Turnstile(2048)だけ。reCAPTCHA と hCaptcha の長さは、実測で確かめる。足りなければ、上限を上げる。→ **確認済み(2026-12-24)**: テスト用キーのトークンの長さは、reCAPTCHA が約 1700〜1750 文字、Turnstile が 21 文字、hCaptcha が 36 文字で、4096 の上限と、フォームの 8 KiB の上限に、余裕がある。本番のキーのトークン(特に reCAPTCHA)は、これより長いことがある。**本番のキーでの長さは未確認**。上限の 4096 は、そのままにした。
3. **提供元の仕様の変更**: 3 つとも外部のサービスで、スクリプトの URL、CSP の許可先、検証の応答が、変わりうる。表が 1 か所にあるので、直すのは表と CSP だけ。変更に気づくのは、ブラウザの確認と、運用のログ(検証の警告)。
4. **提供元が止まったとき**: 登録とリセットの依頼ができなくなる(503。第6節の「通さない」の代償)。既存のユーザーのログインとアップロードには、影響しない。運用者は、`CAPTCHA_PROVIDER=none` で、すぐ外せる。
5. **検証の同期の待ち**: 提供元が遅いと、1 件につき最大 5 秒、スレッドが待つ。回数制限が、検証の前にあるので、数は、送信元ごとの上限で抑えられる。多数の送信元からの攻撃は、いまの zup の、接続ごとのスレッドの設計の範囲で、検証だけの上限は、設けない。
6. **`remoteip`**: 信頼できないプロキシの背後で、`TRUSTED_PROXIES` が正しく設定されていないと、プロキシの IP が送られる(検証は、通る。hCaptcha は、IP の一致を使うことがある)。2d と同じ設定に依存する。
7. **別のホストで使われたトークン**: 応答の `hostname` を調べない(第1節)。秘密鍵が、このサイトのものであることが、前提。
8. **外部のスクリプトに SRI(`integrity`)を付けない**: 提供元のスクリプトは、提供元が更新し続けるので、ハッシュを固定すると、更新のたびにウィジェットが壊れる(これは、各提供元のドキュメントの引用ではなく、この設計の判断。ドキュメントの SRI の記述は、読んでいない)。代わりに、CSP で、そのページだけに、提供元の URL だけを許す(第5.2 節)。スクリプトが乗っ取られると、登録とリセットの依頼のページが、影響を受ける(ほかのページと、ログイン後の画面は、CSP が許さないので、影響を受けない)。

## 12. 検討して採らなかった案

| 案 | 理由 |
|---|---|
| reCAPTCHA だけを移す | 旧と同じだが、Google 以外を選べない。提供元を選べる要望に合わない |
| 提供元ごとに別の実装 | 3 つの検証のしくみは、ほぼ同じ。表と、1 つの実装で足りる |
| 検証が届かないとき、キャプチャなしで通す | ボットが、検証を邪魔できれば、キャプチャが外れる。旧も、失敗なら通さなかった(1 秒のタイムアウトで、検証が false になる) |
| 検証を、メールのキューのように、非同期にする | 結果を、すぐ、ユーザーに返す必要がある |
| CSP に `'unsafe-inline'`、または `script-src https:` | 許可を広げすぎる。提供元の URL だけを、そのページだけに足す |
| ナンス付きの CSP(提供元が勧める方法) | zup のページは、すべて静的で、ナンスの仕組みがない。URL の許可で足りる |
| すべてのページの CSP に、提供元を足す | キャプチャを出さないページが、不必要に、外部の読み込みを許すことになる |
| 提供元のスクリプトに SRI を付ける | 更新のたびに壊れる(第11節の 8) |
| 登録の形式の検査の前にキャプチャを置く | 打ち間違いのたびに、解き直させる |
| 重複の検索の後にキャプチャを置く | キャプチャなしで、名前とメールの存在を調べられる |

## 13. 実装の分け方

1 つの計画(3b)。タスクは、次の順を想定する(詳細は、計画書で決める)。

1. `captcha.zig`(表、設定、判定、`cspFor`)と、`config.zig`
2. `verify_curl.zig` と `test-captcha`
3. `ui.zig`(`Response.captcha`、CSP、`State.captcha`)と、ウィジェット
4. 登録とリセットの依頼への組み込み(順序、メッセージ)
5. `main.zig` の組み込み、偽のサーバー、e2e、CI
6. ブラウザの確認(各提供元のテスト用キー。通信の許可を取る)、Docker
7. 文書(`docs/ops.md`、`docs/docker.md`、compose の例、README)
