//! The admin pages (2c spec, section 5). The markup is in views/admin.zt.
const std = @import("std");
const pages = @import("pages.zig");
const uploads_pages = @import("uploads_pages.zig");
const views = @import("views/admin.zig");

pub const UserRow = struct {
    id: u64,
    name: []const u8,
    email: []const u8,
    registered: []const u8,
    /// `2 (30 B)`
    usage: []const u8,
    admin: bool,
    banned: bool,
    /// May this viewer ban and delete the account.
    manageable: bool,
};

pub const UsersView = struct {
    signed: pages.Signed,
    message: ?pages.Message = null,
    rows: []const UserRow,
    page: u64,
    last_page: u64,
};

fn userPath(arena: std.mem.Allocator, id: u64, rest: []const u8) pages.Error![]const u8 {
    return std.fmt.allocPrint(arena, "/a/users/{d}{s}", .{ id, rest });
}

/// The last segment of the ban button's address.
pub fn banAction(banned: bool) []const u8 {
    return if (banned) "unban" else "ban";
}

pub fn users(arena: std.mem.Allocator, ctx: pages.Ctx, v: UsersView) pages.Error![]const u8 {
    return pages.render(arena, views.Users, .{ try pages.shell(arena, ctx, "Users", v.signed), v });
}

pub const ConfirmUserView = struct {
    signed: pages.Signed,
    id: u64,
    name: []const u8,
    email: []const u8,
    usage: []const u8,
};

pub fn confirmDeleteUser(arena: std.mem.Allocator, ctx: pages.Ctx, v: ConfirmUserView) pages.Error![]const u8 {
    return pages.render(arena, views.ConfirmUser, .{ try pages.shell(arena, ctx, "Delete user", v.signed), v, try userPath(arena, v.id, "/delete") });
}

pub const UserUploadsView = struct {
    signed: pages.Signed,
    message: ?pages.Message = null,
    name: []const u8,
    usage: []const u8,
    /// `delete_under` is also the address of this page.
    table: uploads_pages.TableView,
    page: u64,
    last_page: u64,
};

pub fn userUploads(arena: std.mem.Allocator, ctx: pages.Ctx, v: UserUploadsView) pages.Error![]const u8 {
    return pages.render(arena, views.UserUploads, .{ try pages.shell(arena, ctx, "User uploads", v.signed), v });
}

pub const ConfirmUploadView = struct {
    signed: pages.Signed,
    /// The owner's account.
    id: u64,
    owner: []const u8,
    /// Satisfies names.isValidName (the handler checked).
    name: []const u8,
    original_name: []const u8,
};

pub fn confirmDeleteUpload(arena: std.mem.Allocator, ctx: pages.Ctx, v: ConfirmUploadView) pages.Error![]const u8 {
    const under = try userPath(arena, v.id, "/uploads");
    const action = try std.fmt.allocPrint(arena, "{s}/{s}/delete", .{ under, v.name });
    return pages.render(arena, views.ConfirmUpload, .{ try pages.shell(arena, ctx, "Delete upload", v.signed), v, action, under });
}

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

const test_ctx: pages.Ctx = .{ .site_name = "uPste", .base = "/z" };
const me: pages.Signed = .{ .csrf = "TOKEN", .admin = true };

test "users: names and addresses are text, buttons only where allowed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const page = try users(a, test_ctx, .{ .signed = me, .page = 1, .last_page = 2, .rows = &.{
        .{ .id = 8, .name = "<script>x", .email = "u@example.com\"", .registered = "-", .usage = "2 (30 B)", .admin = false, .banned = false, .manageable = true },
        .{ .id = 9, .name = "banned", .email = "b@example.com", .registered = "-", .usage = "0 (0 B)", .admin = false, .banned = true, .manageable = true },
        .{ .id = 1, .name = "owner", .email = "o@example.com", .registered = "-", .usage = "0 (0 B)", .admin = true, .banned = false, .manageable = false },
    } });
    try testing.expect(has(page, "href=\"/z/a/users\">Admin</a>"));
    try testing.expect(has(page, "&lt;script&gt;x") and !has(page, "<script>x"));
    try testing.expect(has(page, "u@example.com&quot;") and !has(page, "mailto:"));
    try testing.expect(has(page, "href=\"/z/a/users/8/uploads\""));
    try testing.expect(has(page, "action=\"/z/a/users/8/ban\"") and has(page, "href=\"/z/a/users/8/delete\""));
    try testing.expect(has(page, "</form> <a role=\"button\" class=\"contrast\"")); // the two buttons stand apart
    try testing.expect(has(page, "action=\"/z/a/users/9/unban\"") and !has(page, "/a/users/9/ban\""));
    try testing.expect(!has(page, "/a/users/1/ban") and !has(page, "/a/users/1/delete"));
    try testing.expect(has(page, "href=\"/z/a/users?page=2\""));
    try testing.expect(!has(page, " style=") and !has(page, "<script"));
}

test "confirmations and a user's uploads: paths and escaping" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const user = try confirmDeleteUser(a, test_ctx, .{ .signed = me, .id = 8, .name = "<b>n", .email = "u@example.com", .usage = "2 (30 B)" });
    try testing.expect(has(user, "action=\"/z/a/users/8/delete\"") and has(user, "name=\"csrf\" value=\"TOKEN\""));
    try testing.expect(has(user, "&lt;b&gt;n") and has(user, "u@example.com") and has(user, "2 (30 B)"));
    try testing.expect(has(user, "href=\"/z/a/users\">Back to Users</a>"));

    const one = try confirmDeleteUpload(a, test_ctx, .{ .signed = me, .id = 8, .owner = "<i>o", .name = "aB3.png", .original_name = "<u>f" });
    try testing.expect(has(one, "action=\"/z/a/users/8/uploads/aB3.png/delete\""));
    try testing.expect(has(one, "&lt;i&gt;o") and has(one, "&lt;u&gt;f"));
    try testing.expect(has(one, "href=\"/z/a/users/8/uploads\""));

    const empty = try userUploads(a, test_ctx, .{ .signed = me, .name = "<b>n", .usage = "0 (0 B)", .page = 1, .last_page = 1, .table = .{ .csrf = "TOKEN", .upload_url = "https://files.example.com/", .rows = &.{}, .delete_under = "/a/users/8/uploads" } });
    try testing.expect(has(empty, "Uploads of &lt;b&gt;n") and has(empty, "No uploads found."));
    try testing.expect(!has(empty, "<table"));
}
