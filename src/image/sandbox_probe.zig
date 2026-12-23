//! A test program, not part of zup: optionally enters the sandbox of the image worker, then does one thing the
//! sandbox must forbid. The tests start it and look at how it ended. Every action is harmless without the
//! sandbox (the same thing runs unconfined as a control): it opens a file for reading, makes a socket, forks a
//! child that ends at once, runs `/bin/true`, and sends a signal to, or traces, a process that does not exist.
//!
//!     zup-sandbox-probe confined|unconfined open|socket|fork|clone|execve|kill|ptrace|write3|nothing
const std = @import("std");
const linux = std.os.linux;
const sandbox = @import("sandbox.zig");

pub fn main(init: std.process.Init.Minimal) void {
    var it = init.args.iterate();
    _ = it.next();
    const mode = it.next() orelse "confined";
    const action = it.next() orelse "nothing";
    if (!std.mem.eql(u8, mode, "unconfined")) sandbox.enter();
    if (std.mem.eql(u8, action, "open")) {
        _ = linux.open("/dev/null", .{}, 0);
    } else if (std.mem.eql(u8, action, "socket")) {
        _ = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    } else if (std.mem.eql(u8, action, "fork")) {
        if (linux.fork() == 0) linux.exit_group(0);
    } else if (std.mem.eql(u8, action, "clone")) {
        // Flags SIGCHLD only: a fork by another name. The child ends at once.
        if (linux.syscall5(.clone, @backingInt(linux.SIG.CHLD), 0, 0, 0, 0) == 0) linux.exit_group(0);
    } else if (std.mem.eql(u8, action, "execve")) {
        _ = linux.execve("/bin/true", &.{null}, &.{null});
    } else if (std.mem.eql(u8, action, "kill")) {
        _ = linux.kill(0x7fffffff, linux.SIG.TERM); // no such process
    } else if (std.mem.eql(u8, action, "ptrace")) {
        _ = linux.ptrace(1, 0x7fffffff, 0, 0, 0); // PTRACE_PEEKTEXT of no such process
    } else if (std.mem.eql(u8, action, "write3")) {
        _ = linux.write(3, "x", 1);
    }
    linux.exit_group(0);
}
