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
    email: []const u8,
    apikey: []const u8,
    /// The stored hash (`$2y$...`), never shown.
    password: []const u8,
    admin: bool,
    enabled: bool,
    banned: bool,
    confirmed: bool,

    /// uPste User::isPrivilegedUser(): admins and the first user.
    pub fn isPrivileged(self: LoginUser) bool {
        return self.admin or self.id == 1;
    }
};

/// A row of `password_resets`, found by the hash of its token.
pub const ResetToken = struct {
    email: []const u8,
    /// Seconds from 1970 to the stored time (zup writes it in UTC); -1 when there is none.
    created: i64,
};

/// What a registration writes (2d spec, section 6). The account is made in one step: whether it is
/// the first, and so an admin, is decided by the statement itself.
pub const NewUser = struct {
    name: []const u8,
    email: []const u8,
    apikey: []const u8,
    /// The stored bcrypt hash.
    password: []const u8,
    /// 32 characters; kept only while the account is not confirmed.
    confirmation_code: []const u8,
    require_confirmation: bool,
    require_approval: bool,
    /// `Y-m-d H:i:s` in UTC, for `created_at` and `updated_at`.
    now: []const u8,
};

/// What the statement made of it.
pub const Registered = struct { id: u64, first: bool, enabled: bool, confirmed: bool };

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

/// A user's uploads in numbers, for the header of the signed-in pages.
pub const UploadStats = struct { count: u64, bytes: u64 };

/// One line of the upload list.
pub const UploadRow = struct {
    id: u64,
    name: []const u8,
    original_name: []const u8,
    size: u64,
    views: u64,
    /// `created_at` as epoch seconds (the column holds UTC); null when the column is NULL.
    created: ?i64,
};

/// What the upload list is narrowed to (Issue #37). Null: that condition is not asked.
pub const UploadFilter = struct {
    /// A part of the original name or of the public name.
    term: ?[]const u8 = null,
    /// The public name ends in `.` and this.
    ext: ?[]const u8 = null,
    min_size: ?u64 = null,
    max_size: ?u64 = null,
    /// `created_at` as epoch seconds: from this one on.
    from: ?i64 = null,
    /// ... and before this one.
    until: ?i64 = null,
};

/// The row of `preferences`, and uPste's defaults for a user without one.
pub const Preferences = struct {
    timezone: []const u8 = "UTC",
    pagination_items: i64 = 6,

    pub const min_items = 4;
    pub const max_items = 50;
};

/// One account as the admin pages see it (2c spec, section 5).
pub const Account = struct {
    id: u64,
    name: []const u8,
    email: []const u8,
    admin: bool,
    enabled: bool,
    banned: bool,
    confirmed: bool,
    /// `created_at` as epoch seconds; null when the column is NULL.
    created: ?i64,
    upload_count: u64,
    upload_bytes: u64,

    pub fn isPrivileged(self: Account) bool {
        return self.admin or self.id == 1;
    }
};

/// Which of the two waiting states hides an account, as the two config flags say.
pub const AccountFilter = struct { require_confirmed: bool, require_enabled: bool };
