# zup の Docker 運用への対応 実装計画

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** zup を、前段に Cloudflare と Traefik がある Docker 環境で動かせるようにする。具体的には、(1) ループバック以外での待ち受けを許す、(2) 転送ヘッダ(クライアント IP、`X-Forwarded-Proto`)を、信頼する接続元(`TRUSTED_PROXIES`)からのものだけ信じる、(3) コンテナイメージ、compose の例、運用手引き、CI での検証を足す。

**Architecture:** 新しいモジュール `src/proxy.zig`(CIDR の解釈、信頼判定、クライアント IP の決定。純粋関数)を足し、`config.zig` が設定を読み、`server.zig` が接続ごとに接続元のアドレスを取って `proxy.zig` に渡す。`listen.zig` は「ループバック限定」から「IP リテラルの解釈と、ループバックの判定(警告用)」に変わる。コンテナは複数段の `Dockerfile`(Zig はチェックサム検証つきで取得)。

**Tech Stack:** Zig 0.17.1(`mise`)、MariaDB Connector/C、Docker(classic builder でビルドと動作を確認)、Docker Compose、POSIX sh + curl、GitHub Actions。

**Spec:** `docs/superpowers/specs/2026-12-18-zup-docker-design.md`(以下「Docker 仕様」)。置き換える対象は `docs/superpowers/specs/2026-12-18-zup-core-design.md`(「コア仕様」)の第5、7.1、7.4、10節。

> **実装後の注記(2026-12-18)**: 最終レビューの指摘で、次の2点が本書のコードブロックから変わっている。**正は `git log` と実際のソースである**。
>
> - `scripts/e2e.sh`: 「LISTEN に名前を渡すと拒否される」のケースは、終了コードではなく、ログの `LISTEN must be an IP address` を検査する(DB 設定がないと、LISTEN が受理されても起動に失敗し、元のケースは何も検査していなかった)。
> - 先送りにしていた Minor も直した: `src/server.zig` は複数行ヘッダを1つのバッファ(`ArrayList`)に追記する(行ごとの `allocPrint` をやめた)、`Dockerfile` のベースイメージは `DEBIAN_IMAGE`(マルチアーキテクチャのインデックスの digest)で固定、`src/proxy.zig` に 64 文字を超える要素のテストを足した(単体テストは 85 件)。
> - `deploy/docker/zup.env.example` と `docs/docker.md`: `TRUSTED_PROXIES` の例を `172.16.0.0/12` から単一のサブネット(例 `172.18.0.0/16`)にし、広い範囲にしない理由を書いた(同じネットワークの他のコンテナがクライアント IP を偽装できる)。

## この計画書の読み方

- 各タスクのコードは、**作成時に、タスク1から順に再現して検証済み**(スクラッチのツリーで、`zig fmt --check`、`zig build test`(84 件)、`zig build dev-build && scripts/smoke.sh`(36 件)、`zig build test-db`(17 件)、`scripts/e2e.sh`(38 件)、`scripts/docker-smoke.sh`(9 件)が通った)。実行者は、コードを書き換えず、そのまま書き、期待値と照らす。
- 新しいファイルは全文、既存のファイルは `diff -u` 形式(`a/` が現状、`b/` が変更後)で載せる。`diff` の行番号が現状とずれていたら、行番号ではなく、文脈の行で位置を決める。
- テストはコードと同じファイルにあるので、各タスクは「失敗するテスト」ではなく、**書く → 検証する →(変異で、テストが本当に落ちることを確認する)→ コミットする**の順になっている。
- ビルドには `mysql.h` と `libmariadb` が要る。システムの既定の場所(`/usr/include/mariadb`)にない環境では、`zig build` に `-Dmariadb-include=<dir>` と `-Dmariadb-libdir=<dir>` を付ける(`docs/ops.md`)。以下のコマンドでは、それを `"${OPT[@]}"` と書く(必要な環境のみ。bash の配列で組む。zsh は変数を単語に分割しない)。CI は既定のままで通る。
- 単体テストの件数の目安: 着手前 73 → タスク1 の後 82 → タスク2 の後 83 → タスク3 の後 84。

## Global Constraints

- Zig は 0.17.1。本番用バイナリは `zig build --release=safe`(引数なしは Debug)。
- 作業は `main` から切った新しいブランチ `feat/docker-support` で行う(`main` と `master` への直接のコミットは hook が止める)。Docker 仕様と、この計画書を置くブランチ(`docs/docker-design`)は、先に PR で `main` に入れる。**入っていなければ、`docs/docker-design` から切る**。
- コミットメッセージは**件名のみ**(本文なし)。`Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>` は別の段落として付ける(下のコマンドの2つ目の `-m`)。`git commit` が失敗または時間切れしたら、**再試行せず、止めて報告する**。検証や署名を省略するオプションは使わない(hook が拒否する)。force push はしない。
- **公開リポジトリには、本物のドメイン、NFS のアドレス、ホストの IP、メールアドレスを書かない**。例には `example.com`、`nfs.example.com`、`db.example.com` を使う。
- 設定の既定値は、既存の構成(nginx + ループバック)を壊さない値にする: `LISTEN=127.0.0.1:8080`、`TRUSTED_PROXIES=127.0.0.0/8,::1`、`CLIENT_IP_HEADER=X-Forwarded-For`。
- クライアント IP の規則(Docker 仕様 4.2): 接続元が `TRUSTED_PROXIES` にないとき、`X-Forwarded-For`、`X-Forwarded-Proto`、`CLIENT_IP_HEADER` のヘッダはすべて無視して、接続元のアドレスを使う。含まれるとき、`X-Forwarded-For` なら**右から見て、信頼リストにない最初の要素**(すべて信頼リストにあれば最も左)、それ以外のヘッダなら値を1つの IP として読む。ヘッダがない、または不正なら、接続元。`X-Forwarded-Proto` も、信頼する接続元からのものだけを使う。
- CI のジョブ名 `unit, release build and smoke` と `MySQL integration and end-to-end` は変えない(ブランチ保護の必須チェックの名前)。新しいステップは既存のジョブに足す。
- `UPLOAD_SLUG_LENGTH`、配信、アップロード、DB 層の挙動は変えない。
- コンテナは非 root の数値 UID で動かす。イメージに秘密を入れない。Zig のダウンロードは、SHA-256 を検証してから展開する。
- 検証していないことは、文書に「未検証」と書く(Traefik の版と書式、`CF-Connecting-IP` の上書き、NFS の挙動、arm64)。

## Review Focus

Docker 仕様が暗黙に求めているが、タスクのテストが直接は触れにくい入力。各行のテストは、担当のタスクに入れてある。

1. **デュアルスタックの待ち受け(`LISTEN=[::]:8080`)での IPv4 の接続元**: OS は `::ffff:10.0.0.2` の形で渡す。IPv4 の CIDR(`10.0.0.0/8`)に一致すべき(タスク1の `default trusted list is loopback only` が `::ffff:127.0.0.1` で確認する)。
2. **`X-Forwarded-For` が複数行で届く**: 1つのリストとして読む(RFC 9110 5.3)。最後の行だけを見ると、信頼リストの中身だけの行で、前の行の本当のクライアントが消える(タスク3の `copyHeaders`、タスク4の e2e)。
3. **壊れた転送ヘッダ**(空、`garbage`、長すぎる要素、`1.2.3.4, garbage`): 例外なく、接続元に戻る(タスク1の `X-Forwarded-For from a trusted peer`)。
4. **`TRUSTED_PROXIES` が空、または不正**: 空は「誰も信頼しない」で、起動する。不正な CIDR は、起動時に `InvalidSetting`(タスク3の `TRUSTED_PROXIES and CLIENT_IP_HEADER`)。
5. **信頼されない接続元の `X-Forwarded-Proto: https`**: `delete_url` の scheme に反映されてはいけない(タスク4の e2e)。

---

### Task 1: `src/proxy.zig`(信頼する接続元とクライアント IP)

**Files:**
- Create: `src/proxy.zig`
- Modify: `src/all_tests.zig`

**Interfaces:**
- Consumes: なし(`std` だけ)。
- Produces(タスク3が使う):
  - `proxy.Addr = [16]u8`(IPv6 の形。IPv4 は `::ffff:a.b.c.d`)
  - `proxy.Cidr { addr: Addr, prefix: u8 }`、`Cidr.contains(Addr) bool`
  - `proxy.loopback_default: [2]Cidr`(`127.0.0.0/8` と `::1`)
  - `proxy.parseAddr([]const u8) ParseError!Addr`、`proxy.parseCidr`、`proxy.parseCidrList(arena, text) ![]const Cidr`
  - `proxy.isTrusted([]const Cidr, Addr) bool`、`proxy.peerIsTrusted([]const Cidr, ?Io.net.IpAddress) bool`
  - `proxy.isHeaderName([]const u8) bool`
  - `proxy.clientAddress(arena, trusted, peer: ?Io.net.IpAddress, header_name, header_value: ?[]const u8) ![]const u8`(接続元が不明なら `proxy.unknown` = `"unknown"`)

- [ ] **Step 1: ブランチを切る**

```sh
git switch main && git pull --ff-only
git switch -c feat/docker-support
```

- [ ] **Step 2: `src/proxy.zig` を作る**(全文。テストを含む)

```zig
//! Trusted proxies and the client address. See
//! docs/superpowers/specs/2026-12-18-zup-docker-design.md section 4.2.
const std = @import("std");
const Io = std.Io;

/// An address in IPv6 form. IPv4 addresses are stored as ::ffff:a.b.c.d (and
/// their prefix length is shifted by 96), so one comparison serves both.
pub const Addr = [16]u8;

pub const ParseError = error{InvalidAddress};

pub fn mapV4(b: [4]u8) Addr {
    var r: Addr = @splat(0);
    r[10] = 0xff;
    r[11] = 0xff;
    @memcpy(r[12..], &b);
    return r;
}

pub const Cidr = struct {
    addr: Addr,
    /// 0..128, in the IPv6 form.
    prefix: u8,

    pub fn contains(c: Cidr, ip: Addr) bool {
        const full = c.prefix / 8;
        if (!std.mem.eql(u8, c.addr[0..full], ip[0..full])) return false;
        const rem: u3 = @intCast(c.prefix % 8);
        if (rem == 0) return true;
        const mask: u8 = ~(@as(u8, 0xff) >> rem);
        return (c.addr[full] & mask) == (ip[full] & mask);
    }
};

fn v6Loopback() Addr {
    var r: Addr = @splat(0);
    r[15] = 1;
    return r;
}

/// 127.0.0.0/8 and ::1, the default of TRUSTED_PROXIES.
pub const loopback_default = [_]Cidr{
    .{ .addr = mapV4(.{ 127, 0, 0, 0 }), .prefix = 104 },
    .{ .addr = v6Loopback(), .prefix = 128 },
};

/// "1.2.3.4", "::1" or "[::1]". No port, no zone id.
pub fn parseAddr(text: []const u8) ParseError!Addr {
    var t = text;
    if (t.len >= 2 and t[0] == '[' and t[t.len - 1] == ']') t = t[1 .. t.len - 1];
    const ip = Io.net.IpAddress.parse(t, 0) catch return error.InvalidAddress;
    return switch (ip) {
        .ip4 => |a| mapV4(a.bytes),
        .ip6 => |a| a.bytes,
    };
}

pub fn fromIpAddress(ip: Io.net.IpAddress) Addr {
    return switch (ip) {
        .ip4 => |a| mapV4(a.bytes),
        .ip6 => |a| a.bytes,
    };
}

/// "10.0.0.0/8", "fd00::/8" or a single address ("1.2.3.4" is /32).
pub fn parseCidr(text: []const u8) ParseError!Cidr {
    const t = std.mem.trim(u8, text, " \t");
    const slash = std.mem.indexOfScalar(u8, t, '/');
    const addr_text = if (slash) |i| t[0..i] else t;
    const is_v4 = std.mem.indexOfScalar(u8, addr_text, ':') == null;
    const addr = try parseAddr(addr_text);
    const max: u8 = if (is_v4) 32 else 128;
    var prefix: u8 = max;
    if (slash) |i| {
        prefix = std.fmt.parseInt(u8, t[i + 1 ..], 10) catch return error.InvalidAddress;
        if (prefix > max) return error.InvalidAddress;
    }
    return .{ .addr = addr, .prefix = if (is_v4) prefix + 96 else prefix };
}

/// Comma separated CIDRs; blanks around entries and empty entries are ignored.
/// An empty list is valid (nobody is trusted).
pub fn parseCidrList(arena: std.mem.Allocator, text: []const u8) (ParseError || std.mem.Allocator.Error)![]const Cidr {
    var list: std.ArrayList(Cidr) = .empty;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t");
        if (t.len == 0) continue;
        try list.append(arena, try parseCidr(t));
    }
    return list.items;
}

pub fn isTrusted(trusted: []const Cidr, ip: Addr) bool {
    for (trusted) |c| if (c.contains(ip)) return true;
    return false;
}

/// A header token (RFC 9110 tchar subset): letters, digits and '-'.
pub fn isHeaderName(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return true;
}

/// One header element: "1.2.3.4", "1.2.3.4:5678", "::1", "[::1]" or "[::1]:5678".
fn parseElement(raw: []const u8) ?Addr {
    const t = std.mem.trim(u8, raw, " \t");
    if (t.len == 0 or t.len > 64) return null;
    if (t[0] == '[') {
        const end = std.mem.indexOfScalar(u8, t, ']') orelse return null;
        return parseAddr(t[1..end]) catch null;
    }
    const colon = std.mem.indexOfScalar(u8, t, ':');
    if (colon != null and std.mem.indexOfScalarPos(u8, t, colon.? + 1, ':') == null) {
        return parseAddr(t[0..colon.?]) catch null; // IPv4 with a port
    }
    return parseAddr(t) catch null;
}

/// Canonical text of an address (dotted quad for IPv4, eight hex groups for IPv6).
pub fn format(arena: std.mem.Allocator, a: Addr) std.mem.Allocator.Error![]const u8 {
    if (std.mem.allEqual(u8, a[0..10], 0) and a[10] == 0xff and a[11] == 0xff) {
        return std.fmt.allocPrint(arena, "{d}.{d}.{d}.{d}", .{ a[12], a[13], a[14], a[15] });
    }
    var g: [8]u16 = undefined;
    for (&g, 0..) |*x, i| x.* = std.mem.readInt(u16, a[i * 2 ..][0..2], .big);
    return std.fmt.allocPrint(arena, "{x}:{x}:{x}:{x}:{x}:{x}:{x}:{x}", .{ g[0], g[1], g[2], g[3], g[4], g[5], g[6], g[7] });
}

pub const unknown = "unknown";

/// The client address used for view counting and logs.
///
/// 1. The peer is not trusted (or not known): the peer itself. Forwarding
///    headers from anyone else are ignored.
/// 2. The peer is trusted and `header_name` is X-Forwarded-For: the right-most
///    element that is not itself a trusted proxy (all trusted: the left-most).
/// 3. The peer is trusted and it is another header: its value as one address.
/// A missing or unparsable header falls back to the peer.
pub fn clientAddress(
    arena: std.mem.Allocator,
    trusted: []const Cidr,
    peer: ?Io.net.IpAddress,
    header_name: []const u8,
    header_value: ?[]const u8,
) std.mem.Allocator.Error![]const u8 {
    const peer_ip = fromIpAddress(peer orelse return unknown);
    if (!isTrusted(trusted, peer_ip)) return format(arena, peer_ip);
    const value = header_value orelse return format(arena, peer_ip);
    if (std.ascii.eqlIgnoreCase(header_name, "x-forwarded-for")) {
        var it = std.mem.splitBackwardsScalar(u8, value, ',');
        var last: ?Addr = null;
        while (it.next()) |raw| {
            const a = parseElement(raw) orelse return format(arena, peer_ip);
            if (!isTrusted(trusted, a)) return format(arena, a);
            last = a;
        }
        return format(arena, last orelse peer_ip);
    }
    return format(arena, parseElement(value) orelse peer_ip);
}

/// Whether forwarding headers (X-Forwarded-Proto) from this peer may be used.
pub fn peerIsTrusted(trusted: []const Cidr, peer: ?Io.net.IpAddress) bool {
    const p = peer orelse return false;
    return isTrusted(trusted, fromIpAddress(p));
}

const testing = std.testing;

fn ip4(a: u8, b: u8, c: u8, d: u8, port: u16) Io.net.IpAddress {
    return .{ .ip4 = .{ .bytes = .{ a, b, c, d }, .port = port } };
}

test "parseCidr" {
    const c = try parseCidr("10.1.0.0/16");
    try testing.expectEqual(@as(u8, 112), c.prefix);
    try testing.expect(c.contains(try parseAddr("10.1.200.3")));
    try testing.expect(!c.contains(try parseAddr("10.2.0.1")));
    const h = try parseCidr("192.168.1.5");
    try testing.expect(h.contains(try parseAddr("192.168.1.5")));
    try testing.expect(!h.contains(try parseAddr("192.168.1.6")));
    const v6 = try parseCidr("fd00::/8");
    try testing.expect(v6.contains(try parseAddr("fdab::1")));
    try testing.expect(!v6.contains(try parseAddr("fe80::1")));
    const odd = try parseCidr("10.0.0.0/13"); // not a byte boundary
    try testing.expect(odd.contains(try parseAddr("10.7.255.255")));
    try testing.expect(!odd.contains(try parseAddr("10.8.0.0")));
    const all = try parseCidr("0.0.0.0/0");
    try testing.expect(all.contains(try parseAddr("203.0.113.9")));
}

test "parseCidr rejects bad input" {
    for ([_][]const u8{ "", "10.0.0.0/33", "10.0.0.0/-1", "::1/129", "10.0.0/8", "x", "10.0.0.0/", "1.2.3.4/8/8", "fe80::1%eth0" }) |s| {
        try testing.expectError(error.InvalidAddress, parseCidr(s));
    }
}

test "parseCidrList" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const l = try parseCidrList(arena, " 10.0.0.0/8 , 172.16.0.0/12,, ::1 ");
    try testing.expectEqual(@as(usize, 3), l.len);
    try testing.expectEqual(@as(usize, 0), (try parseCidrList(arena, "")).len);
    try testing.expectError(error.InvalidAddress, parseCidrList(arena, "10.0.0.0/8,nope"));
}

test "default trusted list is loopback only" {
    try testing.expect(isTrusted(&loopback_default, try parseAddr("127.0.0.1")));
    try testing.expect(isTrusted(&loopback_default, try parseAddr("127.9.9.9")));
    try testing.expect(isTrusted(&loopback_default, try parseAddr("::1")));
    try testing.expect(isTrusted(&loopback_default, try parseAddr("::ffff:127.0.0.1"))); // dual-stack socket
    try testing.expect(!isTrusted(&loopback_default, try parseAddr("128.0.0.1")));
    try testing.expect(!isTrusted(&loopback_default, try parseAddr("::2")));
}

test "header names" {
    try testing.expect(isHeaderName("CF-Connecting-IP"));
    try testing.expect(isHeaderName("X-Forwarded-For"));
    try testing.expect(!isHeaderName(""));
    try testing.expect(!isHeaderName("A B"));
    try testing.expect(!isHeaderName("X:Y"));
}

test "untrusted peer: forwarding headers are ignored" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const trusted = try parseCidrList(a, "10.0.0.0/8");
    try testing.expectEqualStrings("203.0.113.7", try clientAddress(a, trusted, ip4(203, 0, 113, 7, 5), "X-Forwarded-For", "1.1.1.1"));
    try testing.expectEqualStrings("203.0.113.7", try clientAddress(a, trusted, ip4(203, 0, 113, 7, 5), "CF-Connecting-IP", "1.1.1.1"));
    try testing.expect(!peerIsTrusted(trusted, ip4(203, 0, 113, 7, 5)));
    try testing.expect(peerIsTrusted(trusted, ip4(10, 1, 2, 3, 5)));
}

test "X-Forwarded-For from a trusted peer: right-most untrusted element" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const trusted = try parseCidrList(a, "10.0.0.0/8");
    const peer = ip4(10, 0, 0, 2, 1000);
    // client, then a Cloudflare-like edge that is not a configured proxy: the edge wins (why CLIENT_IP_HEADER exists)
    try testing.expectEqualStrings("198.51.100.1", try clientAddress(a, trusted, peer, "x-forwarded-for", "203.0.113.1, 198.51.100.1"));
    // a forged left part never wins over the right-most untrusted element
    try testing.expectEqualStrings("203.0.113.1", try clientAddress(a, trusted, peer, "X-Forwarded-For", "6.6.6.6, 203.0.113.1, 10.0.0.9"));
    // all trusted: the left-most
    try testing.expectEqualStrings("10.0.0.5", try clientAddress(a, trusted, peer, "X-Forwarded-For", "10.0.0.5, 10.0.0.9"));
    // an unparsable element, or no header: the peer
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "X-Forwarded-For", "garbage"));
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "X-Forwarded-For", "1.2.3.4, garbage"));
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "X-Forwarded-For", null));
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "X-Forwarded-For", ""));
    // ports and IPv6
    try testing.expectEqualStrings("203.0.113.1", try clientAddress(a, trusted, peer, "X-Forwarded-For", "203.0.113.1:4711"));
    try testing.expectEqualStrings("2001:db8:0:0:0:0:0:1", try clientAddress(a, trusted, peer, "X-Forwarded-For", "[2001:db8::1]:80"));
}

test "a single-value header from a trusted peer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const trusted = try parseCidrList(a, "10.0.0.0/8");
    const peer = ip4(10, 0, 0, 2, 1000);
    try testing.expectEqualStrings("203.0.113.9", try clientAddress(a, trusted, peer, "CF-Connecting-IP", " 203.0.113.9 "));
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "CF-Connecting-IP", "nope"));
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "CF-Connecting-IP", null));
}

test "no peer address" {
    try testing.expectEqualStrings("unknown", try clientAddress(testing.allocator, &loopback_default, null, "X-Forwarded-For", "1.2.3.4"));
    try testing.expect(!peerIsTrusted(&loopback_default, null));
}
```

- [ ] **Step 3: `src/all_tests.zig` に足す**

```diff
--- a/src/all_tests.zig
+++ b/src/all_tests.zig
@@ -9,6 +9,7 @@
     _ = @import("listen.zig");
     _ = @import("multipart.zig");
     _ = @import("names.zig");
+    _ = @import("proxy.zig");
     _ = @import("server.zig");
     _ = @import("slug.zig");
     _ = @import("storage.zig");
```

- [ ] **Step 4: 検証する**

```sh
zig fmt --check src build.zig build.zig.zon
zig build test --summary all "${OPT[@]}"
```

期待: `82/82 tests passed`(`proxy.zig` の 9 件が増える)。

- [ ] **Step 5: 変異で、テストが本当に落ちることを確認する**

(a) `clientAddress` の `std.mem.splitBackwardsScalar(u8, value, ',')` を `std.mem.splitScalar(u8, value, ',')` に変えて `zig build test` を実行する。
期待: `proxy.test.X-Forwarded-For from a trusted peer: right-most untrusted element` が失敗する。

(b) 元に戻してから、`if (!isTrusted(trusted, peer_ip)) return format(arena, peer_ip);` の行を `_ = 0;` に変えて実行する。
期待: `proxy.test.untrusted peer: forwarding headers are ignored` が失敗する。

どちらも手で元に戻し(まだコミットしていないので `git checkout` は使えない)、`82/82` に戻ることを確認する。

- [ ] **Step 6: コミットする**

```sh
git add src/proxy.zig src/all_tests.zig
git commit -m "feat: add the trusted-proxy and client-address module" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

### Task 2: `LISTEN` を任意の IP リテラルにする(警告つき)

**Files:**
- Modify: `src/listen.zig`(全面的に置き換える)
- Modify: `src/main.zig`

**Interfaces:**
- Consumes: なし。
- Produces: `listen.Error = error{InvalidListenAddress}`、`listen.parse(host: []const u8, port: u16) Error!Io.net.IpAddress`、`listen.isLoopback(Io.net.IpAddress) bool`。`listen.loopbackAddress` と `error.NotLoopback` は**なくなる**(使っているのは `main.zig` だけ)。

- [ ] **Step 1: `src/listen.zig` を、次の全文に置き換える**(テストを含む)

```zig
//! Listen address. See docs/superpowers/specs/2026-12-18-zup-docker-design.md
//! section 4.1: any IP literal is allowed, a non-loopback one is only warned about.
const std = @import("std");
const Io = std.Io;

pub const Error = error{InvalidListenAddress};

/// Parses `host` (an IP literal, optionally bracketed as in `[::1]`, or the
/// name `localhost`) and returns the address to bind.
/// Pure: no name resolution, so a host that is not a literal is rejected.
pub fn parse(host: []const u8, port: u16) Error!Io.net.IpAddress {
    var text = host;
    if (text.len >= 2 and text[0] == '[' and text[text.len - 1] == ']') text = text[1 .. text.len - 1];
    if (std.mem.eql(u8, text, "localhost")) text = "127.0.0.1";
    return Io.net.IpAddress.parse(text, port) catch return error.InvalidListenAddress;
}

pub fn isLoopback(addr: Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| std.mem.allEqual(u8, a.bytes[0..15], 0) and a.bytes[15] == 1,
    };
}

test "listen addresses are parsed" {
    for ([_][]const u8{ "127.0.0.1", "127.1.2.3", "localhost", "[::1]", "::1", "0.0.0.0", "::", "[::]", "192.168.1.5" }) |h| {
        _ = parse(h, 8080) catch |err| {
            std.debug.print("rejected {s}: {s}\n", .{ h, @errorName(err) });
            return err;
        };
    }
    const a = try parse("[::1]", 8080);
    try std.testing.expectEqual(@as(u16, 8080), a.getPort());
    const l = try parse("localhost", 9);
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, l.ip4.bytes);
}

test "names and malformed hosts are rejected" {
    for ([_][]const u8{ "example.com", "", "[", "[::1", "::1]", "1.2.3", "999.0.0.1" }) |h| {
        try std.testing.expectError(error.InvalidListenAddress, parse(h, 8080));
    }
}

test "loopback detection" {
    for ([_][]const u8{ "127.0.0.1", "127.1.2.3", "localhost", "[::1]" }) |h| {
        try std.testing.expect(isLoopback(try parse(h, 1)));
    }
    for ([_][]const u8{ "0.0.0.0", "::", "192.168.1.5", "128.0.0.1", "::ffff:127.0.0.1", "::2" }) |h| {
        try std.testing.expect(!isLoopback(try parse(h, 1)));
    }
}
```

- [ ] **Step 2: `src/main.zig` を変える**

```diff
--- a/src/main.zig
+++ b/src/main.zig
@@ -39,12 +39,14 @@
         log.err("invalid configuration: {s}", .{@errorName(err)});
         return err;
     };
-    // The app trusts X-Forwarded-* from its peer, so the peer must be the local proxy.
     // Checked first: nothing is opened or swept for a configuration that cannot run.
-    const addr = listen.loopbackAddress(cfg.listen_host, cfg.listen_port) catch {
-        log.err("LISTEN must be a loopback address (got {s}); put nginx in front", .{cfg.listen_host});
-        return error.ListenNotLoopback;
+    const addr = listen.parse(cfg.listen_host, cfg.listen_port) catch {
+        log.err("LISTEN must be an IP address or localhost (got {s})", .{cfg.listen_host});
+        return error.InvalidListenAddress;
     };
+    if (!listen.isLoopback(addr)) {
+        log.warn("listening on a non-loopback address ({s}): put a reverse proxy in front and do not expose zup to the internet directly", .{cfg.listen_host});
+    }
 
     var db = try mysql.Db.init(init.gpa, io, .{
         .host = cfg.db_host,
```

- [ ] **Step 3: 検証する**

```sh
zig fmt --check src build.zig build.zig.zon
zig build test --summary all "${OPT[@]}"
```

期待: `83/83 tests passed`(`listen.zig` が 2 件から 3 件になる)。

- [ ] **Step 4: 起動時の拒否を目で確認する**(DB 不要。設定の検査は、DB に触れる前に終わる)

```sh
zig build "${OPT[@]}"
env DB_CONNECTION=mysql DB_DATABASE=x DB_USERNAME=x STORAGE_PATH=/nonexistent LISTEN=example.com:8080 ./zig-out/bin/zup; echo "exit=$?"
```

期待: `LISTEN must be an IP address or localhost (got example.com)` のエラーで終了する(`exit` は 0 でない)。

- [ ] **Step 5: コミットする**

```sh
git add src/listen.zig src/main.zig
git commit -m "feat: allow any IP literal in LISTEN and warn when it is not loopback" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

### Task 3: `TRUSTED_PROXIES` と `CLIENT_IP_HEADER`、サーバーへの配線

**Files:**
- Modify: `src/config.zig`
- Modify: `src/server.zig`

**Interfaces:**
- Consumes: タスク1の `proxy.Cidr`、`proxy.loopback_default`、`proxy.parseCidrList`、`proxy.isHeaderName`、`proxy.isTrusted`、`proxy.parseAddr`、`proxy.peerIsTrusted`、`proxy.clientAddress`、`proxy.unknown`。
- Produces: `Config.trusted_proxies: []const proxy.Cidr`(既定 `&proxy.loopback_default`)、`Config.client_ip_header: []const u8`(既定 `"X-Forwarded-For"`)。`server.zig` の `Headers.forwarded_for` は**なくなり**、`Headers.client_ip: []const u8` になる。`Headers.forwarded_proto` は、信頼する接続元のときだけ値を持つ。`server.zig` の `clientIp` 関数はなくなる(`proxy.clientAddress` が代わりをする)。

- [ ] **Step 1: `src/config.zig` を変える**

```diff
--- a/src/config.zig
+++ b/src/config.zig
@@ -3,6 +3,7 @@
 //! need no process environment.
 const std = @import("std");
 const names = @import("names.zig");
+const proxy = @import("proxy.zig");
 
 pub const Sendfile = enum { none, x_accel, x_sendfile };
 
@@ -25,6 +26,10 @@
     storage_path: []const u8,
     listen_host: []const u8,
     listen_port: u16,
+    /// Peers whose forwarding headers are believed (CIDR list). Default: loopback.
+    trusted_proxies: []const proxy.Cidr = &proxy.loopback_default,
+    /// Header that carries the client address when the peer is trusted.
+    client_ip_header: []const u8 = "X-Forwarded-For",
 };
 
 pub const Error = error{ MissingSetting, InvalidSetting, UnsupportedDb, OutOfMemory };
@@ -72,6 +77,13 @@
         return error.InvalidSetting;
     };
 
+    const trusted_proxies = proxy.parseCidrList(arena, lookup.get("TRUSTED_PROXIES") orelse "127.0.0.0/8,::1") catch |err| switch (err) {
+        error.OutOfMemory => return error.OutOfMemory,
+        error.InvalidAddress => return error.InvalidSetting,
+    };
+    const client_ip_header = lookup.get("CLIENT_IP_HEADER") orelse "X-Forwarded-For";
+    if (!proxy.isHeaderName(client_ip_header)) return error.InvalidSetting;
+
     return .{
         .db_host = try arena.dupe(u8, lookup.get("DB_HOST") orelse "localhost"),
         .db_port = try parseInt(u16, lookup.get("DB_PORT"), 3306),
@@ -89,6 +101,8 @@
         .storage_path = try arena.dupe(u8, lookup.get("STORAGE_PATH") orelse return error.MissingSetting),
         .listen_host = try arena.dupe(u8, listen_host),
         .listen_port = listen_port,
+        .trusted_proxies = trusted_proxies,
+        .client_ip_header = try arena.dupe(u8, client_ip_header),
     };
 }
 
@@ -175,6 +189,24 @@
     try std.testing.expectEqual(Sendfile.x_accel, cfg.sendfile);
     try std.testing.expectEqualStrings("127.0.0.1", cfg.listen_host);
     try std.testing.expectEqual(@as(u16, 8080), cfg.listen_port);
+    try std.testing.expectEqual(@as(usize, 2), cfg.trusted_proxies.len);
+    try std.testing.expectEqualStrings("X-Forwarded-For", cfg.client_ip_header);
+}
+
+test "TRUSTED_PROXIES and CLIENT_IP_HEADER" {
+    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena_state.deinit();
+    const arena = arena_state.allocator();
+    const cfg = try loadWith(arena, "TRUSTED_PROXIES=172.18.0.0/16, 10.0.0.0/8\nCLIENT_IP_HEADER=CF-Connecting-IP\n");
+    try std.testing.expectEqual(@as(usize, 2), cfg.trusted_proxies.len);
+    try std.testing.expect(proxy.isTrusted(cfg.trusted_proxies, try proxy.parseAddr("172.18.3.4")));
+    try std.testing.expect(!proxy.isTrusted(cfg.trusted_proxies, try proxy.parseAddr("127.0.0.1")));
+    try std.testing.expectEqualStrings("CF-Connecting-IP", cfg.client_ip_header);
+    // empty list: nobody is trusted
+    try std.testing.expectEqual(@as(usize, 0), (try loadWith(arena, "TRUSTED_PROXIES=\n")).trusted_proxies.len);
+    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "TRUSTED_PROXIES=10.0.0.0/8,nope\n"));
+    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "CLIENT_IP_HEADER=\n"));
+    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "CLIENT_IP_HEADER=X Bad\n"));
 }
 
 test "SENDFILE_METHOD=null means none; trailing slashes are normalised" {
```

- [ ] **Step 2: `src/server.zig` を変える**

接続ごとに `stream.socket.address`(`accept` が返す接続元のアドレス。Zig 0.17.1 の `std.Io.Threaded` が `accept4` の結果から入れる)を取り、`handle` と `copyHeaders` に渡す。複数行の転送ヘッダは、カンマでつないで1つのリストにする。

```diff
--- a/src/server.zig
+++ b/src/server.zig
@@ -11,6 +11,7 @@
 const json = @import("json.zig");
 const multipart = @import("multipart.zig");
 const names = @import("names.zig");
+const proxy = @import("proxy.zig");
 const upload = @import("upload.zig");
 
 const log = std.log.scoped(.zup);
@@ -57,6 +58,7 @@
             defer stream.close(self.io);
             var rbuf: [read_buffer_len]u8 = undefined;
             var wbuf: [write_buffer_len]u8 = undefined;
+            const peer: ?Io.net.IpAddress = stream.socket.address;
             var sr = stream.reader(self.io, &rbuf);
             var sw = stream.writer(self.io, &wbuf);
             var server = http.Server.init(&sr.interface, &sw.interface);
@@ -66,7 +68,7 @@
                 const client_keep_alive = req.head.keep_alive;
                 var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                 defer arena_state.deinit();
-                const keep = self.handle(arena_state.allocator(), &req) catch |err| {
+                const keep = self.handle(arena_state.allocator(), &req, peer) catch |err| {
                     log.err("request failed: {s}", .{@errorName(err)});
                     return;
                 };
@@ -76,26 +78,37 @@
 
         const Headers = struct {
             host: []const u8 = "",
+            /// Only set when the peer is a trusted proxy.
             forwarded_proto: ?[]const u8 = null,
-            forwarded_for: ?[]const u8 = null,
+            /// The client address (view counter, logs), see proxy.clientAddress.
+            client_ip: []const u8 = proxy.unknown,
             range: ?[]const u8 = null,
         };
 
-        fn copyHeaders(arena: std.mem.Allocator, req: *http.Server.Request) !Headers {
+        fn copyHeaders(self: *Self, arena: std.mem.Allocator, req: *http.Server.Request, peer: ?Io.net.IpAddress) !Headers {
             var h: Headers = .{};
+            const trusted = proxy.peerIsTrusted(self.cfg.trusted_proxies, peer);
+            var ip_header: ?[]const u8 = null;
             var it = req.iterateHeaders();
             while (it.next()) |hd| {
                 if (std.ascii.eqlIgnoreCase(hd.name, "host")) h.host = try arena.dupe(u8, hd.value);
-                if (std.ascii.eqlIgnoreCase(hd.name, "x-forwarded-proto")) h.forwarded_proto = try arena.dupe(u8, hd.value);
-                if (std.ascii.eqlIgnoreCase(hd.name, "x-forwarded-for")) h.forwarded_for = try arena.dupe(u8, hd.value);
+                if (trusted and std.ascii.eqlIgnoreCase(hd.name, "x-forwarded-proto")) h.forwarded_proto = try arena.dupe(u8, hd.value);
+                if (trusted and std.ascii.eqlIgnoreCase(hd.name, self.cfg.client_ip_header)) {
+                    // Several lines of one header are one comma separated list (RFC 9110 5.3).
+                    ip_header = if (ip_header) |prev|
+                        try std.fmt.allocPrint(arena, "{s}, {s}", .{ prev, hd.value })
+                    else
+                        try arena.dupe(u8, hd.value);
+                }
                 if (std.ascii.eqlIgnoreCase(hd.name, "range")) h.range = try arena.dupe(u8, hd.value);
             }
+            h.client_ip = try proxy.clientAddress(arena, self.cfg.trusted_proxies, peer, self.cfg.client_ip_header, ip_header);
             return h;
         }
 
         /// Returns whether the connection may be reused.
-        fn handle(self: *Self, arena: std.mem.Allocator, req: *http.Server.Request) !bool {
-            const headers = try copyHeaders(arena, req);
+        fn handle(self: *Self, arena: std.mem.Allocator, req: *http.Server.Request, peer: ?Io.net.IpAddress) !bool {
+            const headers = try self.copyHeaders(arena, req, peer);
             const target = try arena.dupe(u8, req.head.target);
             const q = std.mem.indexOfScalar(u8, target, '?');
             const path = if (q) |i| target[0..i] else target;
@@ -189,7 +202,7 @@
                 .found => |f| f,
             };
 
-            const ip = clientIp(headers.forwarded_for);
+            const ip = headers.client_ip;
             const now_ms: i64 = Io.Timestamp.now(self.io, .real).toMilliseconds();
             if (self.debounce.shouldCount(self.io, now_ms, ip, found.name)) {
                 self.db.incrementViews(found.upload_id) catch |err| log.warn("view counter failed: {s}", .{@errorName(err)});
@@ -370,24 +383,13 @@
     return null;
 }
 
-/// First element of X-Forwarded-For (set by the trusted nginx), or a
-/// placeholder so a missing header still debounces consistently.
-fn clientIp(forwarded_for: ?[]const u8) []const u8 {
-    const v = forwarded_for orelse return "unknown";
-    const comma = std.mem.indexOfScalar(u8, v, ',') orelse v.len;
-    const ip = std.mem.trim(u8, v[0..comma], " \t");
-    return if (ip.len == 0 or ip.len > 64) "unknown" else ip;
-}
-
 test "hostOnly strips ports" {
     try std.testing.expectEqualStrings("a.example.com", hostOnly("a.example.com:8443"));
     try std.testing.expectEqualStrings("a.example.com", hostOnly("a.example.com"));
     try std.testing.expectEqualStrings("[::1]", hostOnly("[::1]:80"));
 }
 
-test "queryParam and clientIp" {
+test "queryParam" {
     try std.testing.expectEqualStrings("K1", queryParam("a=1&key=K1", "key").?);
     try std.testing.expect(queryParam("a=1", "key") == null);
-    try std.testing.expectEqualStrings("1.2.3.4", clientIp("1.2.3.4, 10.0.0.1"));
-    try std.testing.expectEqualStrings("unknown", clientIp(null));
 }
```

- [ ] **Step 3: 検証する**

```sh
zig fmt --check src build.zig build.zig.zon
zig build test --summary all "${OPT[@]}"
zig build dev-build "${OPT[@]}" && scripts/smoke.sh
scripts/test-db.sh start && zig build test-db --summary all "${OPT[@]}"; scripts/test-db.sh stop
```

期待: `84/84 tests passed`(`config.zig` に `TRUSTED_PROXIES and CLIENT_IP_HEADER` が増え、`server.zig` の `queryParam and clientIp` が `queryParam` になる)、`smoke.sh` が `36 passed, 0 failed`、`test-db` が `17 pass`。

- [ ] **Step 4: コミットする**

```sh
git add src/config.zig src/server.zig
git commit -m "feat: believe forwarding headers only from TRUSTED_PROXIES" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

### Task 4: 実バイナリでの end-to-end に、接続元の扱いを足す

**Files:**
- Modify: `scripts/e2e.sh`

**Interfaces:**
- Consumes: タスク2と3の挙動(`LISTEN`、`TRUSTED_PROXIES`、`CLIENT_IP_HEADER`、複数行ヘッダ、`X-Forwarded-Proto`)。
- Produces: `e2e.sh` のケースが 28 件から 38 件になる。

- [ ] **Step 1: `scripts/e2e.sh` を変える**

追加するケース: 既定(ループバックを信頼)で3つの `X-Forwarded-For` が3人と数えられる、複数行の `X-Forwarded-For` が1つのリストとして読まれる、信頼する接続元の `X-Forwarded-Proto: https` が `delete_url` に効く、信頼されない接続元(別のポートで起動した追加のインスタンス)では偽の `X-Forwarded-For` と `X-Forwarded-Proto` が効かない、`CLIENT_IP_HEADER=CF-Connecting-IP` で `CF-Connecting-IP` が効き `X-Forwarded-For` が無視される、`LISTEN=0.0.0.0:...` で起動して警告が出る、`LISTEN=example.com:...` は起動を拒否される。

```diff
--- a/scripts/e2e.sh
+++ b/scripts/e2e.sh
@@ -12,7 +12,8 @@
 WORK="$(mktemp -d)"
 ST="$WORK/storage"
 PID=""
-cleanup() { [ -n "$PID" ] && kill "$PID" 2>/dev/null; rm -rf "$WORK"; }
+EXTRA_PID=""
+cleanup() { [ -n "$PID" ] && kill "$PID" 2>/dev/null; [ -n "$EXTRA_PID" ] && kill "$EXTRA_PID" 2>/dev/null; rm -rf "$WORK"; }
 trap cleanup EXIT
 sql() { "$HERE/test-db.sh" sql "$1" 2>&1 | grep -v 'Using a password'; }
 md5() { printf '%s' "$1" | md5sum | cut -d' ' -f1; }
@@ -89,6 +90,46 @@
 check "orphan row is not reused" "different" "$([ "$NAME2" != "$NAME" ] && echo different || echo same)"
 check "the new url serves the content" "same" "$(curl -s -m 10 -H "$H" "$U/$NAME2" | cmp -s - "$WORK/rand.bin" && echo same || echo different)"
 
+# Client address (spec docker-design 4.2): who counts as a distinct viewer depends on TRUSTED_PROXIES.
+start_extra() { # port, then VAR=value pairs for the extra instance
+  p="$1"; shift
+  env DB_CONNECTION=mysql DB_HOST=127.0.0.1 DB_PORT=13306 DB_DATABASE=upste DB_USERNAME=zup DB_PASSWORD=zup-test-pw \
+      UPLOAD_URL="http://files.localhost:$p" STORAGE_PATH="$ST" LISTEN="127.0.0.1:$p" PER_UPLOAD_LIMIT=1 "$@" \
+      "$BIN" > "$WORK/server-$p.log" 2>&1 &
+  EXTRA_PID=$!
+  wait_for_port "$p" || { cat "$WORK/server-$p.log"; exit 1; }
+}
+stop_extra() { kill "$EXTRA_PID" 2>/dev/null; wait "$EXTRA_PID" 2>/dev/null; EXTRA_PID=""; }
+views() { sql "SELECT views FROM uploads WHERE name='old.txt'" | tail -1; }
+# view_delta port header-name value1 value2 value3: three requests, each with another header value
+view_delta() {
+  b=$(views)
+  for v in "$3" "$4" "$5"; do curl -s -m 5 -o /dev/null -H "$H" -H "$2: $v" "http://127.0.0.1:$1/old.txt"; done
+  a=$(views)
+  echo $((a - b))
+}
+check "default (loopback trusted): three clients behind the proxy count three times" "3" "$(view_delta "$PORT" X-Forwarded-For 9.8.0.1 9.8.0.2 9.8.0.3)"
+# Two X-Forwarded-For lines are one list: the client is the right-most untrusted element (loopback is trusted here).
+b=$(views)
+for v in 9.8.4.1 9.8.4.2 9.8.4.3; do curl -s -m 5 -o /dev/null -H "$H" -H "X-Forwarded-For: $v" -H "X-Forwarded-For: 127.0.0.1" "$U/old.txt"; done
+check "default: a header split over two lines is read as one list" "3" "$(($(views) - b))"
+# X-Forwarded-Proto only counts from a trusted peer (it decides the scheme of delete_url).
+echo hello > "$WORK/proto.txt"
+check "trusted peer: X-Forwarded-Proto https is used" "https" "$(curl -s -m 5 -H 'X-Forwarded-Proto: https' -F key=E2EKEY -F "file=@$WORK/proto.txt" "$U/api/upload" | sed 's/.*"delete_url":"\([a-z]*\):.*/\1/')"
+start_extra 18081 TRUSTED_PROXIES=10.255.255.255/32
+check "peer not trusted: forged X-Forwarded-For does not create extra viewers" "1" "$(view_delta 18081 X-Forwarded-For 9.8.1.1 9.8.1.2 9.8.1.3)"
+check "peer not trusted: X-Forwarded-Proto is ignored" "http" "$(curl -s -m 5 -H 'X-Forwarded-Proto: https' -F key=E2EKEY -F "file=@$WORK/proto.txt" "http://127.0.0.1:18081/api/upload" | sed 's/.*"delete_url":"\([a-z]*\):.*/\1/')"
+stop_extra
+start_extra 18082 TRUSTED_PROXIES=127.0.0.0/8 CLIENT_IP_HEADER=CF-Connecting-IP
+check "CLIENT_IP_HEADER: three CF-Connecting-IP values count three times" "3" "$(view_delta 18082 CF-Connecting-IP 9.8.2.1 9.8.2.2 9.8.2.3)"
+check "CLIENT_IP_HEADER: X-Forwarded-For is ignored then" "1" "$(view_delta 18082 X-Forwarded-For 9.8.3.1 9.8.3.2 9.8.3.3)"
+stop_extra
+start_extra 18083 LISTEN=0.0.0.0:18083
+check "non-loopback LISTEN starts" "yes" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "http://127.0.0.1:18083/old.txt" | grep -q 200 && echo yes || echo no)"
+check "non-loopback LISTEN is warned about" "1" "$(grep -c 'non-loopback' "$WORK/server-18083.log")"
+stop_extra
+check "a name instead of an IP in LISTEN is refused" "refused" "$(env DB_CONNECTION=mysql DB_DATABASE=upste DB_USERNAME=zup STORAGE_PATH="$ST" LISTEN=example.com:18084 "$BIN" >/dev/null 2>&1 && echo started || echo refused)"
+
 # Outage: the database goes away, zup answers 503 (not 500, not a hang), and recovers by itself.
 printf 'z' > "$WORK/three"
 "$HERE/test-db.sh" down
```

- [ ] **Step 2: 本番と同じビルドで検証する**

```sh
zig build --release=safe "${OPT[@]}"
scripts/test-db.sh start && scripts/e2e.sh; scripts/test-db.sh stop
```

期待: `38 passed, 0 failed`。

- [ ] **Step 3: 変異で、複数行のケースが本当に落ちることを確認する**

`src/server.zig` の `copyHeaders` で、`ip_header = if (ip_header) |prev| ... else ...;`(複数行をつなぐ部分)を `ip_header = try arena.dupe(u8, hd.value);`(最後の行だけを使う)に変え、`zig build --release=safe` して `scripts/e2e.sh` を実行する。
期待: `FAIL - default: a header split over two lines is read as one list`(`expected: 3`、`actual: 0`)。元に戻して、`38 passed` を確認する。

- [ ] **Step 4: コミットする**

```sh
git add scripts/e2e.sh
git commit -m "test: cover trusted proxies, client headers and LISTEN in the end-to-end test" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

### Task 5: コンテナイメージ、compose の例、コンテナのスモークテスト

**Files:**
- Create: `Dockerfile`
- Create: `.dockerignore`
- Create: `deploy/docker/compose.example.yml`
- Create: `deploy/docker/zup.env.example`
- Create: `scripts/docker-smoke.sh`
- Modify: `.gitignore`

**Interfaces:**
- Consumes: タスク2と3の設定(`LISTEN`、`TRUSTED_PROXIES`)、`scripts/test-db.sh`(コンテナ名 `zup-test-mysql`、`127.0.0.1:13306`)、`scripts/lib.sh`(`check`、`summary`、`json_name`、`wait_for_port`)。
- Produces: `scripts/docker-smoke.sh`(`ZUP_IMAGE` が未設定なら、`zup:smoke` をビルドして使う)が `9 passed`。

- [ ] **Step 1: `Dockerfile` を作る**

Zig の SHA-256 は、https://ziglang.org/download/index.json の `0.17.1` の値(`x86_64-linux` と `aarch64-linux`)。
**Zig の版を上げるときは、`ZIG_VERSION` と両方のチェックサムを一緒に更新する。** `TARGETARCH` は BuildKit だけが埋める。classic builder では空なので `amd64` を既定にしている。

```dockerfile
# zup container image. See docs/superpowers/specs/2026-12-18-zup-docker-design.md section 5.

ARG ZIG_VERSION=0.17.1

FROM debian:bookworm-slim AS build
ARG ZIG_VERSION
ARG TARGETARCH
# Official checksums from https://ziglang.org/download/index.json (0.17.1).
ARG ZIG_SHA256_AMD64=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
ARG ZIG_SHA256_ARM64=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl xz-utils libmariadb-dev \
 && rm -rf /var/lib/apt/lists/*
RUN set -eu; \
    case "${TARGETARCH:-amd64}" in \
      amd64) zarch=x86_64;  sha="$ZIG_SHA256_AMD64" ;; \
      arm64) zarch=aarch64; sha="$ZIG_SHA256_ARM64" ;; \
      *) echo "unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /tmp/zig.tar.xz "https://ziglang.org/download/${ZIG_VERSION}/zig-${zarch}-linux-${ZIG_VERSION}.tar.xz"; \
    echo "${sha}  /tmp/zig.tar.xz" | sha256sum -c -; \
    mkdir /opt/zig; \
    tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1; \
    rm /tmp/zig.tar.xz
WORKDIR /src
COPY build.zig build.zig.zon ./
COPY src ./src
RUN /opt/zig/zig build --release=safe

FROM debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends libmariadb3 \
 && rm -rf /var/lib/apt/lists/*
COPY --from=build /src/zig-out/bin/zup /usr/local/bin/zup
# No .env is read from "/" and nothing is written here: configure with environment variables.
WORKDIR /
USER 65534:65534
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/zup"]
```

- [ ] **Step 2: `.dockerignore` を作る**

```text
.git
.github
.zig-cache
zig-out
docs
deploy
scripts
tests
.superpowers
```

- [ ] **Step 3: `deploy/docker/compose.example.yml` と `deploy/docker/zup.env.example` を作る**

compose の `rule` の正規表現の末尾の `$$` は、compose の変数展開のためのエスケープ(`$` 1 文字の意味)。

```yaml
# Example only: replace example.com, the UID:GID, the NFS address/path and the Traefik details with your own.
# Design and caveats: docs/docker.md and docs/superpowers/specs/2026-12-18-zup-docker-design.md.
#
#   cp deploy/docker/zup.env.example deploy/docker/zup.env   # then edit; keep it out of git
#   docker compose -f deploy/docker/compose.example.yml up -d --build
services:
  zup:
    build:
      context: ../..
    image: zup:local
    init: true # PID 1 would ignore SIGTERM (docker stop would wait 10 s, then SIGKILL)
    restart: unless-stopped
    user: "33:33" # the UID:GID of the PHP container's www-data (check: docker exec <php> id)
    read_only: true
    tmpfs:
      - /tmp
    cap_drop: [ALL]
    security_opt:
      - no-new-privileges:true
    env_file: zup.env
    volumes:
      - uploads:/data # the same NFS export the PHP container mounts at storage/app
    networks:
      - traefik
    labels:
      - traefik.enable=true
      - traefik.docker.network=traefik_traefik
      # Single domain: zup takes the upload API and one-segment names with an extension; PHP keeps the rest.
      - traefik.http.routers.zup.rule=Host(`files.example.com`) && ((Method(`POST`) && Path(`/api/upload`)) || PathRegexp(`^/[A-Za-z0-9]+\.[A-Za-z0-9.]+$$`))
      - traefik.http.routers.zup.priority=100
      - traefik.http.routers.zup.entrypoints=websecure
      - traefik.http.routers.zup.tls=true
      - traefik.http.services.zup.loadbalancer.server.port=8080

networks:
  traefik:
    name: traefik_traefik
    external: true

volumes:
  uploads:
    driver: local
    driver_opts:
      type: nfs
      o: addr=nfs.example.com,nfsvers=4,rw
      device: ":/export/upste/storage/app"
```

```sh
# Environment file for the zup container (see docs/ops.md for every variable).
DB_CONNECTION=mysql
DB_HOST=db.example.com
DB_PORT=3306
DB_DATABASE=upste
DB_USERNAME=zup
DB_PASSWORD=change-me
UPLOAD_URL=https://files.example.com
UPLOAD_SLUG_LENGTH=3
PER_UPLOAD_LIMIT=20
USER_STORAGE_QUOTA=0
REQUIRE_USER_APPROVAL=true
REQUIRE_EMAIL_VERIFICATION=false
# No nginx in this setup, so zup streams the files itself.
SENDFILE_METHOD=null
STORAGE_PATH=/data
# Inside the container zup must listen on a non-loopback address (a warning is logged at startup).
LISTEN=0.0.0.0:8080
# Peers whose X-Forwarded-* / CLIENT_IP_HEADER are believed: the Docker network Traefik is on
# (docker network inspect traefik_traefik). Anyone else's forwarding headers are ignored.
TRUSTED_PROXIES=172.16.0.0/12
# Behind Cloudflare: only with Authenticated Origin Pulls or a Cloudflare Tunnel in front of the origin
# (docs/docker.md). Without that, keep the default.
#CLIENT_IP_HEADER=CF-Connecting-IP
```

- [ ] **Step 4: `.gitignore` に足す**(秘密を含む `zup.env` を入れないため)

```sh
printf '\n# compose env file with secrets (deploy/docker/zup.env.example is the template)\ndeploy/docker/zup.env\n' >> .gitignore
```

- [ ] **Step 5: `scripts/docker-smoke.sh` を作る**

compose の例と同じ設定(非 root、`--read-only`、`--cap-drop ALL`、`no-new-privileges`、`--init`、ユーザー定義ネットワーク、公開ポート)で、イメージを起動し、同じネットワークにつなぎ直した使い捨ての MySQL に対してアップロードと配信を通す。
**期待値の注意**: 直前の配信で、Docker のゲートウェイのアドレスが1人の閲覧者として数えられているので、信頼されない接続元からの偽の `X-Forwarded-For` を3つ送っても、増える数は `0`(60 分のデバウンス)。「1」ではない。

```sh
#!/bin/sh
# The container image against the throwaway MySQL, run the way deploy/docker/compose.example.yml runs it
# (non-root, read-only root, no capabilities, init, a user-defined network).
#   scripts/test-db.sh start && scripts/docker-smoke.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/lib.sh"
IMAGE="${ZUP_IMAGE:-zup:smoke}"
NET=zup-smoke-net
APP=zup-smoke-app
DB=zup-test-mysql
PORT=18090
U="http://127.0.0.1:$PORT"
H='Host: files.localhost'
WORK="$(mktemp -d)"
ST="$WORK/storage"
cleanup() {
  docker rm -f "$APP" >/dev/null 2>&1
  docker network disconnect "$NET" "$DB" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT
sql() { "$HERE/test-db.sh" sql "$1" 2>&1 | grep -v 'Using a password'; }
mkdir -p "$ST"

[ -z "${ZUP_IMAGE:-}" ] && docker build -q -t "$IMAGE" "$HERE/.." >/dev/null
docker network create "$NET" >/dev/null && docker network connect "$NET" "$DB"
sql "DELETE FROM uploads; DELETE FROM users;
INSERT INTO users (id,name,email,apikey,password,admin,enabled,banned,confirmed) VALUES (1,'me','me@example.com','DKEY','x',1,1,0,1);" >/dev/null

# run_app [extra docker run args...] [-- VAR=value ...]
run_app() {
  docker rm -f "$APP" >/dev/null 2>&1
  docker run -d --name "$APP" --network "$NET" -p "127.0.0.1:$PORT:8080" \
    --init --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges:true \
    --user "$(id -u):$(id -g)" -v "$ST:/data" \
    -e DB_CONNECTION=mysql -e DB_HOST="$DB" -e DB_PORT=3306 -e DB_DATABASE=upste -e DB_USERNAME=zup -e DB_PASSWORD=zup-test-pw \
    -e UPLOAD_URL="http://files.localhost:$PORT" -e STORAGE_PATH=/data -e LISTEN=0.0.0.0:8080 -e SENDFILE_METHOD=null \
    "$@" "$IMAGE" >/dev/null
  wait_for_port "$PORT" || { docker logs "$APP"; return 1; }
}
views() { sql "SELECT views FROM uploads WHERE name='$NAME'" | tail -1; }
view_delta() { # three requests, each with a different X-Forwarded-For
  b=$(views)
  for ip in 9.9.0.1 9.9.0.2 9.9.0.3; do curl -s -m 5 -o /dev/null -H "$H" -H "X-Forwarded-For: $ip" "$U/$NAME"; done
  echo $(($(views) - b))
}

run_app || exit 1
check "the container runs as the requested non-root user" "$(id -u)" "$(docker exec "$APP" id -u)"
check "non-loopback LISTEN is warned about" "1" "$(docker logs "$APP" 2>&1 | grep -c 'non-loopback')"
head -c 300000 /dev/urandom > "$WORK/rand.bin"
R=$(curl -s -m 10 -w ' %{http_code}' -F key=DKEY -F "file=@$WORK/rand.bin;filename=rand.bin" "$U/api/upload")
check "upload through the published port" "201" "${R##* }"
NAME=$(json_name "${R% *}")
check "the file is served from the mounted storage" "same" "$(curl -s -m 10 -H "$H" "$U/$NAME" | cmp -s - "$WORK/rand.bin" && echo same || echo different)"
check "no temp files left" "0" "$(ls "$ST/tmp" 2>/dev/null | wc -l | tr -d ' ')"
# The download above already counted the gateway address as a viewer (60 minute debounce), so forged
# X-Forwarded-For values from this untrusted peer must add nothing.
check "default TRUSTED_PROXIES: forged X-Forwarded-For from the gateway adds no viewers" "0" "$(view_delta)"

run_app -e TRUSTED_PROXIES=172.16.0.0/12,192.168.0.0/16,10.0.0.0/8 || exit 1
check "gateway in TRUSTED_PROXIES: X-Forwarded-For is honoured" "3" "$(view_delta)"

t0=$(date +%s)
docker stop "$APP" >/dev/null
t1=$(date +%s)
check "docker stop with init finishes within 5 seconds (SIGTERM is delivered)" "fast" "$([ $((t1 - t0)) -le 5 ] && echo fast || echo slow)"
check "exit status after docker stop is not an error from a crash" "no-panic" "$(docker logs "$APP" 2>&1 | grep -q panic && echo panic || echo no-panic)"
summary
```

- [ ] **Step 6: 検証する**

```sh
chmod +x scripts/docker-smoke.sh
cp deploy/docker/zup.env.example deploy/docker/zup.env
docker compose -f deploy/docker/compose.example.yml config >/dev/null && echo compose-ok
rm deploy/docker/zup.env
scripts/test-db.sh start && scripts/docker-smoke.sh; scripts/test-db.sh stop
```

期待: `compose-ok`(構文だけの確認)。スモークテストは、ビルドが通り(初回は Zig の取得と `apt-get` で数分かかる)、`9 passed, 0 failed`。
`zup.env` はコミットしない(`.gitignore` 済み。`git status` に出ないことを確認する)。

`init` が要る根拠(参考): `init` なしで、同じイメージの `docker stop` は 10 秒かかった(SIGTERM が PID 1 に無視され、SIGKILL で終わる)。

- [ ] **Step 7: コミットする**

```sh
git add Dockerfile .dockerignore .gitignore deploy/docker scripts/docker-smoke.sh
git commit -m "feat: add the container image, a compose example and a container smoke test" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

### Task 6: CI でイメージのビルドとコンテナのスモークテストを走らせる

**Files:**
- Modify: `.github/workflows/ci.yml`

**Interfaces:**
- Consumes: タスク5の `scripts/docker-smoke.sh`(`scripts/test-db.sh start` のあとで動く)。
- Produces: `MySQL integration and end-to-end` ジョブの新しいステップ。**ジョブ名は変えない**(ブランチ保護の必須チェック)。

- [ ] **Step 1: `integration` ジョブの `End-to-end test against MySQL` のあと、`Remove the test MySQL` の前に足す**

```diff
       - name: End-to-end test against MySQL
         run: scripts/e2e.sh
+      - name: Container image smoke test
+        run: scripts/docker-smoke.sh
       - name: Remove the test MySQL
         if: always()
         run: scripts/test-db.sh stop
```

- [ ] **Step 2: コミットする**

```sh
git add .github/workflows/ci.yml
git commit -m "ci: build the container image and smoke-test it" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

**CI での確認は、PR を出してから**。`ubuntu-latest` の Docker は BuildKit が既定なので、`TARGETARCH` が埋まる経路でも通ることを、そこで確認する(手元では、変数が空のときの既定 `amd64` の経路だけを確認した)。


### Task 7: 文書(運用手引き、コア仕様の置き換え、既存文書の更新)

**Files:**
- Create: `docs/docker.md`
- Modify: `docs/superpowers/specs/2026-12-18-zup-core-design.md`
- Modify: `docs/ops.md`
- Modify: `docs/cutover.md`
- Modify: `deploy/zup.env.example`
- Modify: `README.md`

**Interfaces:**
- Consumes: タスク1〜6の挙動と名前(`TRUSTED_PROXIES`、`CLIENT_IP_HEADER`、`scripts/docker-smoke.sh`、`deploy/docker/`)。
- Produces: 文書だけ。

- [ ] **Step 1: `docs/docker.md` を作る**(全文)

````markdown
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
- 実行段は `debian:bookworm-slim` + `libmariadb3`(`mysql_native_password` は組み込み。`MARIADB_PLUGIN_DIR` は不要)。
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
| `TRUSTED_PROXIES` | Traefik のネットワークの CIDR | `docker network inspect traefik_traefik` の Subnet。ここにない接続元の転送ヘッダは無視される |
| `CLIENT_IP_HEADER` | 既定(`X-Forwarded-For`)。条件を満たせば `CF-Connecting-IP` | 次の「Cloudflare とクライアント IP」 |
| `DB_HOST` | MariaDB のアドレス | 旧 PHP の `.env` と同じ |

zup のポートは、ホストに公開しない(`ports:` を書かない)。Traefik とのあいだは Docker ネットワークだけでつなぐ。

## ルーティング(単一ドメイン)

URL を変えられないので、旧 PHP と同じドメインで振り分ける。zup が受けるのは次の2つだけ。

- `POST /api/upload`
- 拡張子を含む1階層のパス(`^/[A-Za-z0-9]+\.[A-Za-z0-9.]+$`)。zup が作る名前は必ず拡張子を持つので、`/login` などと衝突しない。

compose の例は、この条件を zup のルーター(`priority=100`)に書いている。残りは、これまでの PHP のルーターが受ける。

- **拡張子つきの1階層のパスを PHP が返しているもの**(`/robots.txt`、`/favicon.ico` など)は、zup のルーターに取られる。
  旧 PHP の `public/` を確認し(`ls public | grep '\.'`)、該当するものは、zup より高い `priority` を持つ別のルーターで PHP に振る。
- 切り替え前に、既存の名前に拡張子のないものがないか確認する(`docs/cutover.md` の事前確認)。

**Traefik の版は、手元では未確認。** `PathRegexp`、`priority`、ラベルの書式は、使っている版の公式ドキュメントで確認する。
compose の例は `docker compose config` で構文だけを確認した。Traefik での振り分けは、実機で確認していない。

## Traefik 側で補うもの(nginx が担っていた守り)

zup は、タイムアウト、同時接続数、レート制限を持たない(コア仕様 第10節)。nginx がなくなるので、Traefik 側で補う。

- エントリポイントの読み取り・書き込みのタイムアウト(スロークライアント対策)。
- リクエスト本文のバッファリング(`buffering` ミドルウェア)と、本文の上限(`PER_UPLOAD_LIMIT` に合わせる)。
- 同時接続数の制限(`inFlightReq`)とレート制限(`rateLimit`)。
- 配信レスポンスの `Content-Security-Policy: sandbox`(nginx の例では PDF・動画・音声を除いて付けていた)。
  zup は、HTML、SVG、JS などを `text/plain` に固定し、`X-Content-Type-Options: nosniff` を付ける。CSP はその上の多層防御。
  Traefik の `headers` ミドルウェアは、Content-Type で出し分けられないので、PDF・動画・音声の拡張子を別のルーターに分けて、CSP なしにする。

**ミドルウェアの名前、オプション、既定値は、Traefik の版で異なる。未検証。** 版を確認して、公式ドキュメントから設定する。

## Cloudflare とクライアント IP

クライアント IP は、ビューカウンタの重複排除(同じ IP から同じファイルを60分に1回だけ数える)とログにだけ使う。
偽装されても、影響は閲覧数の増減にとどまる。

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
- 導入したあとは、`CLIENT_IP_HEADER=CF-Connecting-IP` にできる。Traefik が `CF-Connecting-IP` を書き換えないこと(通過させること)を、
  実機で確認する。

## DB

- DB ユーザーのホスト部は、**zup のコンテナが動く Docker ホストを、MariaDB から見たアドレス**にする。`127.0.0.1` ではない。
  Docker の既定のネットワークでは、コンテナからの接続はホストのアドレスに変換されて見える(一般的な挙動。手元の実機では未確認)。
  確認: MariaDB 側で `SELECT USER(), @@hostname;` を zup と同じ接続で実行するか、接続の失敗ログの `'zup'@'<アドレス>'` を見る。

```sql
CREATE USER 'zup'@'<Docker ホストのアドレス>' IDENTIFIED BY '<password>';
GRANT SELECT ON upste.users TO 'zup'@'<Docker ホストのアドレス>';
GRANT SELECT, INSERT, UPDATE, DELETE ON upste.uploads TO 'zup'@'<Docker ホストのアドレス>';
```

- 既存の `upste` ユーザー(旧 PHP 用)を流用してもつながるが、権限が広いので、専用ユーザーを勧める。

## Redis(旧 PHP のキャッシュ)

旧 PHP は、`uploads_size:{id}` などの集計を `Cache::rememberForever` で持つ。zup はこれを無効化できない。
並行運用のあいだ、旧 PHP の `CACHE_DRIVER` を `array` にするか、Redis のそのキーを消す(`docs/cutover.md` の第2節)。

## NFS

- 一時ファイルは `STORAGE_PATH` の下(同じファイルシステム)に置くので、`rename` の置き換えは同じ NFS の中で完結する。
  NFS 上で原子的に置き換わるかは、**手元では未確認**。
- 古い一時ファイルの掃除(`sweepTemp`)は、ファイルの `mtime` と現在時刻の差で判定する。
  NFS サーバーと zup のコンテナの時計がずれていると判定が狂うので、時刻同期を確認する。
- UID:GID の対応(`root_squash`、NFSv4 の idmapping)は、実機で確認する。zup のコンテナの UID が、旧 PHP が作ったファイルを読め、
  新しいファイルを旧 PHP が読み書きできることを確認する。旧 PHP と同じ UID:GID なら、権限の問題は起きにくい(実機で未確認)。

## 検証済みと未検証

| 項目 | 状況 |
|---|---|
| イメージのビルド、Zig のチェックサム検証、linux/amd64 | 手元で検証済み(`scripts/docker-smoke.sh`)。BuildKit での `TARGETARCH` の経路は、CI で確認する |
| 非 root・読み取り専用・`cap_drop: ALL`・`init` での動作、アップロードと配信、`docker stop` の速さ | 検証済み(同上) |
| 信頼リストによる転送ヘッダの扱い | 単体テストと `scripts/e2e.sh` で検証済み |
| linux/arm64 | 未検証 |
| Traefik での振り分け、優先度、ミドルウェア | 未検証(版が不明) |
| `CF-Connecting-IP` の上書き | ドキュメントに明記なし。実機で未確認 |
| NFS 上の `rename`、`mtime`、UID | 実機で未確認 |
| Docker の NAT 越しの MariaDB から見た接続元 | 実機で未確認 |
| MariaDB 10.8.3 との接続 | 10.6 と 10.11 で確認。10.8.3 そのものは未確認 |
````

- [ ] **Step 2: コア仕様を置き換える**(6 か所。各 `old` は、ファイルの中に**ちょうど1回**だけある)

`docs/superpowers/specs/2026-12-18-zup-core-design.md`:

(a) 第5節の表の `LISTEN` の行を、3 行にする。

old:
```text
| `LISTEN` | 待ち受け先(zup で追加)。ループバックの IP リテラル(`127.0.0.0/8`、`::1`)か `localhost` と、ポート。UNIX ソケットは実装していない | `127.0.0.1:8080` |
```
new:
```text
| `LISTEN` | 待ち受け先(zup で追加)。IP リテラル(`127.0.0.1`、`[::1]`、`0.0.0.0`、`[::]` など)か `localhost` と、ポート。ループバック以外では、起動時に警告を出す。UNIX ソケットは実装していない | `127.0.0.1:8080` |
| `TRUSTED_PROXIES` | 転送ヘッダ(`X-Forwarded-Proto`、`CLIENT_IP_HEADER`)を信じる接続元。CIDR のカンマ区切り(zup で追加。Docker 仕様 4.2) | `127.0.0.0/8,::1` |
| `CLIENT_IP_HEADER` | 信頼する接続元からの、クライアント IP を渡すヘッダ名(zup で追加) | `X-Forwarded-For` |
```

(b) 同じ節の次の段落。

- old: `zup で追加する2つ(`STORAGE_PATH` と `LISTEN`)以外は現行と同じ意味にする。`
- new: `zup で追加する4つ(`STORAGE_PATH`、`LISTEN`、`TRUSTED_PROXIES`、`CLIENT_IP_HEADER`)以外は現行と同じ意味にする。`

(c) 第7.1節の `delete_url` の項。

- old: `URL の生成に使う scheme は信頼するプロキシ(ループバック)からの `X-Forwarded-Proto`、ホストは `Host` ヘッダから取る。`
- new: `URL の生成に使う scheme は、信頼する接続元(`TRUSTED_PROXIES`)からの `X-Forwarded-Proto` だけから取り、ホストは `Host` ヘッダから取る。`

(d) 第7.4節のクライアント IP の項。

- old: `- クライアント IP は、信頼するプロキシ(ループバック)からの `X-Forwarded-For` の先頭要素のみから取る。それ以外のソースからのヘッダは無視する。`
- new: `- クライアント IP は、Docker 仕様 4.2 の規則で決める。接続元が `TRUSTED_PROXIES` にないときは接続元のアドレス。あるときは `CLIENT_IP_HEADER` の値(`X-Forwarded-For` なら、右から見て信頼リストにない最初の要素。先頭要素は、クライアントが送った値が残るので使わない)。ヘッダがない、または不正なら接続元。`

(e) 第10節の項目 1。

- old: `1. **信頼境界は nginx とアプリの間**。zup はループバックでのみ待ち受ける(`LISTEN` がループバックの IP リテラルか `localhost` でなければ起動を拒否する)。`
- new: `1. **信頼境界は、リバースプロキシとアプリの間**。zup の既定の待ち受け先はループバックで、ループバック以外で待ち受けるときは、起動時に警告を出す。転送ヘッダ(`X-Forwarded-Proto`、`CLIENT_IP_HEADER`)は、接続元が `TRUSTED_PROXIES` にあるときだけ信じる。`

(f) 第10節の項目 2 の末尾の文。

- old: `zup を nginx なしで公開してはならない(`LISTEN` がループバック以外だと起動を拒否するのはこのため)。`
- new: `zup をリバースプロキシなしでインターネットに公開してはならない(ループバック以外で待ち受けると起動時に警告するのはこのため)。`

- [ ] **Step 3: `docs/ops.md` を変える**(2 か所)

(a) `LISTEN` の項目(3 行)を、次に置き換える。

old:
```text
- `LISTEN` は **ループバックの IP リテラル**(`127.0.0.0/8`、`::1`、または `localhost`)の `host:port` のみ受け付ける(`X-Forwarded-*` を信頼するため)。
  IPv6 は `[::1]:8080` と書く。ホスト名(`localhost` 以外)や `0.0.0.0` は起動時に拒否される。
  **nginx の `upstream zup` のポートは `LISTEN` のポートと同じにする**(`deploy/nginx.conf.example` は 8080)。
```
new:
```text
- `LISTEN` は IP リテラル(`127.0.0.1`、`[::1]`、`0.0.0.0`、`[::]` など)か `localhost` の `host:port`。IPv6 は `[::1]:8080` と書く。
  ホスト名(`localhost` 以外)は起動時に拒否される。ループバック以外では、起動時に警告が出る(リバースプロキシの背後に置き、直接公開しない)。
  **nginx の `upstream zup` のポートは `LISTEN` のポートと同じにする**(`deploy/nginx.conf.example` は 8080)。
- `TRUSTED_PROXIES`(CIDR のカンマ区切り。既定 `127.0.0.0/8,::1`)は、`X-Forwarded-Proto` と `CLIENT_IP_HEADER` を信じる接続元。ここにない接続元のヘッダは無視する。
  `CLIENT_IP_HEADER` の既定は `X-Forwarded-For`(右から見て、信頼リストにない最初の要素を使う)。Docker と Cloudflare の構成は `docs/docker.md`。
```

(b) `## DB ユーザー` の見出しの直後に、1 段落を足す。

- old: `## DB ユーザー` の行(ファイルにちょうど1回)
- new:

```text
## DB ユーザー

zup を別のホスト(Docker のコンテナを含む)から接続させるときは、下の `'zup'@'127.0.0.1'` を、MariaDB から見た接続元のアドレスに読み替える(`docs/docker.md`)。
```

- [ ] **Step 4: `docs/cutover.md` を変える**(2 か所)

(a) 第1節の事前確認の項目 2(許可リスト)の説明の直後に、補足を足す(単一ドメインの振り分けは、ドットを含む名前だけを zup に送るため)。

- old: `   0 行ならそのまま進める。行があれば、名前を直す(ファイルの移動を伴う)か、許可リストを広げるかを、先に判断する。`(ファイルにちょうど1回)
- new: 同じ行のあとに、空行を1つ置いて、次を足す。

```text
   なお、**ドットを含まない名前**は、単一ドメインの振り分け(`docs/docker.md`)で zup に届かず、PHP が配信し続ける:

   ```sql
   SELECT id, name FROM uploads WHERE name NOT LIKE '%.%';
   ```

   0 行であること。行があれば、zup だけに切り替える段階の前に、名前を直すか、振り分けの条件を広げるかを判断する。
```

(b) 第2節に、Redis の注意を足す。

- old: `ファイルキャッシュを使っていた場合は、`php artisan cache:clear` も実行する。`
- new:

```text
ファイルキャッシュを使っていた場合は、`php artisan cache:clear` も実行する。

キャッシュに Redis を使っている場合(Docker 構成など)は、`CACHE_DRIVER=array` にしたうえで、Redis に残った古い集計(`uploads_size:{id}` など)も消す。
`php artisan cache:clear` は、Redis のキャッシュストアの接続に対して `FLUSHDB` を実行する実装のはずだが、**手元では未確認**。
セッションやキューを同じ Redis の DB に置いていると、それらも消える。実行する前に、Laravel 5.2 のソース(`Illuminate\Cache\RedisStore::flush`)と、`.env` の `REDIS_*` と `config/database.php` を確認する。
```

- [ ] **Step 5: `deploy/zup.env.example` を変える**

old:
```text
# Loopback IP literal only (127.0.0.0/8, [::1]:port, or localhost). nginx's upstream port must match.
LISTEN=127.0.0.1:8080
```
new:
```text
# An IP literal (127.0.0.1, [::1], 0.0.0.0, [::]) or localhost, with the port. A non-loopback address logs a warning
# at startup (put a reverse proxy in front). nginx's upstream port must match.
LISTEN=127.0.0.1:8080
# Peers whose X-Forwarded-Proto and CLIENT_IP_HEADER are believed (CIDR list). Anyone else's headers are ignored.
#TRUSTED_PROXIES=127.0.0.0/8,::1
# The header carrying the client address from a trusted peer. X-Forwarded-For: the right-most entry that is not
# itself a trusted proxy is used. Other headers (CF-Connecting-IP): see docs/docker.md before using one.
#CLIENT_IP_HEADER=X-Forwarded-For
```

- [ ] **Step 6: `README.md` に足す**

- old: `- `docs/cutover.md`: 旧 uPste からの切り替え手順`
- new:

```text
- `docs/cutover.md`: 旧 uPste からの切り替え手順
- `docs/docker.md`: Docker での運用(イメージ、compose の例、Traefik と Cloudflare の前提、未検証の点)
```

- [ ] **Step 7: 検証する**

```sh
# 機密の混入がないこと。文書と設定の例に、プライベートアドレス(192.168.x.x)が1つもないこと。結果は空であること
# (src と scripts のテストにある 192.168.1.5 などは、RFC 1918 の一般的なテスト値で、問題ない)
git diff main --name-only -- docs deploy README.md | xargs grep -n -E '192\.168\.' || true
# 加えて、ユーザーの本物のドメイン、NFS のアドレス、ホストのアドレスが、どのファイルにも入っていないことを、目で確認する
# 置換のあとで、古い文言が残っていないこと
grep -c 'ループバックでのみ待ち受ける' docs/superpowers/specs/2026-12-18-zup-core-design.md          # 期待: 0
grep -c 'zup を nginx なしで公開してはならない' docs/superpowers/specs/2026-12-18-zup-core-design.md   # 期待: 0
# 文書が参照するファイルがある
ls docs/docker.md deploy/docker/compose.example.yml deploy/docker/zup.env.example scripts/docker-smoke.sh
```

- [ ] **Step 8: コミットする**

```sh
git add docs README.md deploy/zup.env.example
git commit -m "docs: document the Docker deployment and replace the loopback-only trust boundary" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

### Task 8: 全体の確認、PR

- [ ] **Step 1: 全部を、まっさらな状態で通す**

```sh
git status --short                           # 空であること
zig fmt --check src build.zig build.zig.zon
zig build test --summary all "${OPT[@]}"     # 84/84
zig build dev-build "${OPT[@]}" && scripts/smoke.sh   # 36 passed
scripts/test-db.sh start
zig build test-db --summary all "${OPT[@]}"  # 17 pass(結果がキャッシュされる。DB の版を変えたときは src/db_tests.zig に一時的に1行足す)
zig build --release=safe "${OPT[@]}" && scripts/e2e.sh   # 38 passed
scripts/docker-smoke.sh                      # 9 passed
scripts/test-db.sh stop
```

- [ ] **Step 2: push して PR を出す**(**ユーザーの指示を待つ**。push と PR は外部に出る操作)

PR の本文の末尾は `🤖 Generated with [Claude Code](https://claude.com/claude-code)`。CI の2つの必須チェックが通ることを確認する。マージは、ユーザーの指示があるまでしない。

- [ ] **Step 3: ユーザーが実機で確認する項目(この計画の範囲外)を、PR の本文に書く**

Traefik の版と振り分け・優先度・ミドルウェア、Authenticated Origin Pulls か Tunnel の導入と `CF-Connecting-IP` の扱い、NFS 上の `rename`・`mtime`・UID、Docker の NAT 越しの MariaDB から見た接続元、MariaDB 10.8.3、arm64。
