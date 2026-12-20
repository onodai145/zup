//! Plain data exchanged between handlers and the database layer.
//! Handlers are generic over the DB type (duck-typed), so tests use an
//! in-memory fake and production uses db/mysql.zig. See plan "DB interface".
pub const User = struct {
    id: u64,
    admin: bool,
    enabled: bool,
    banned: bool,
    confirmed: bool,

    /// uPste User::isPrivilegedUser(): admins and the first user.
    pub fn isPrivileged(self: User) bool {
        return self.admin or self.id == 1;
    }
};

/// What the web UI needs of a user: the login check and the account page.
pub const LoginUser = struct {
    id: u64,
    name: []const u8,
    apikey: []const u8,
    /// The stored hash (`$2y$...`), never shown.
    password: []const u8,
    admin: bool,
    enabled: bool,
    banned: bool,
    confirmed: bool,
};

pub const Upload = struct {
    id: u64,
    user_id: u64,
    name: []const u8,
    original_name: []const u8,
};

pub const NewUpload = struct {
    user_id: u64,
    hash: []const u8,
    name: []const u8,
    size: u64,
    original_name: []const u8,
    original_hash: []const u8,
    /// `Y-m-d H:i:s` in UTC, used for created_at and updated_at.
    now: []const u8,
};

pub const InsertError = error{DuplicateName};

/// What GET /{name} needs: the upload joined with its owner's ban flag.
pub const DownloadTarget = struct {
    upload_id: u64,
    user_id: u64,
    name: []const u8,
    original_name: []const u8,
    user_banned: bool,
};
