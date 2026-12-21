//! The mail settings (spec 2d, section 3), shared by config.zig, which fills them, and the transport.
pub const Encryption = enum {
    /// `MAIL_ENCRYPTION=tls`: STARTTLS, required. A server that cannot do it gets no mail.
    starttls,
    /// `ssl`: TLS from the first byte (`smtps://`).
    smtps,
    /// `null` or empty: no encryption.
    none,
};

pub const Settings = struct {
    host: []const u8,
    port: u16,
    encryption: Encryption,
    /// Empty: no authentication.
    username: []const u8,
    /// Never logged, never in an error.
    password: []const u8,
    /// `MAIL_FROM`: the envelope sender and the From header.
    from: []const u8,
    /// A CA file to trust instead of the system's; empty: the system's.
    ca_file: []const u8,
};
