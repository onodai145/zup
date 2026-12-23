//! The confinement of the image worker (3a spec, section 5.2). Entered first, before the worker reads
//! its input; everything it does not allow ends the process (`SECCOMP_RET_KILL_PROCESS`: SIGSYS).
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const protocol = @import("protocol.zig");

const SYS = linux.SYS;
const SECCOMP = linux.SECCOMP;

/// A classic BPF instruction (`struct sock_filter`) and program (`struct sock_fprog`).
const Insn = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
const Prog = extern struct { len: u16, filter: [*]const Insn };

const BPF_LD_W_ABS: u16 = 0x20; // BPF_LD | BPF_W | BPF_ABS
const BPF_JEQ_K: u16 = 0x15; // BPF_JMP | BPF_JEQ | BPF_K
const BPF_RET_K: u16 = 0x06; // BPF_RET | BPF_K

/// Offsets in `struct seccomp_data`.
const off_nr = @offsetOf(SECCOMP.data, "nr");
const off_arch = @offsetOf(SECCOMP.data, "arch");

/// Where the sandbox can be made: Linux on x86_64 or aarch64 (the two the kernel's `seccomp_data.arch` is
/// checked for). Anywhere else the worker is never started.
pub const supported = builtin.os.tag == .linux and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);

/// `AUDIT_ARCH_*` of the kernel headers: the ELF machine number, with the 64 bit and little endian flags.
/// (`std.os.linux.AUDIT.ARCH` does not compile in Zig 0.17.1: its table names an `elf.EM` member that is gone.)
const audit_arch: u32 = switch (builtin.cpu.arch) {
    .x86_64 => 62 | 0x80000000 | 0x40000000,
    .aarch64 => 183 | 0x80000000 | 0x40000000,
    else => 0,
};

/// What the worker may do: read its input and write its output, get memory and give it back, and end.
pub const allowed = [_]SYS{
    .read,          .write,
    .exit,          .exit_group,
    .brk,           .mmap,
    .munmap,        .mremap,
    .mprotect,      .madvise,
    .rt_sigreturn,  .futex,
    .clock_gettime, .getrandom,
};

fn stmt(code: u16, k: u32) Insn {
    return .{ .code = code, .jt = 0, .jf = 0, .k = k };
}

/// The filter: the architecture must be this one, the system call must be on the list, else the process dies.
pub const filter: [4 + allowed.len + 1 + 1]Insn = blk: {
    var f: [4 + allowed.len + 1 + 1]Insn = undefined;
    f[0] = stmt(BPF_LD_W_ABS, off_arch);
    f[1] = .{ .code = BPF_JEQ_K, .jt = 1, .jf = 0, .k = audit_arch };
    f[2] = stmt(BPF_RET_K, SECCOMP.RET.KILL_PROCESS);
    f[3] = stmt(BPF_LD_W_ABS, off_nr);
    for (allowed, 0..) |s, i| {
        // On a match, jump over the remaining comparisons and the kill to the allow at the end.
        const remaining: u8 = @intCast(allowed.len - 1 - i + 1);
        f[4 + i] = .{ .code = BPF_JEQ_K, .jt = remaining, .jf = 0, .k = @backingInt(s) };
    }
    f[4 + allowed.len] = stmt(BPF_RET_K, SECCOMP.RET.KILL_PROCESS);
    f[4 + allowed.len + 1] = stmt(BPF_RET_K, SECCOMP.RET.ALLOW);
    break :blk f;
};

fn limit(res: linux.rlimit_resource, n: u64) void {
    const l: linux.rlimit = .{ .cur = n, .max = n };
    if (linux.errno(linux.setrlimit(res, &l)) != .SUCCESS) protocol.die(.sandbox);
}

/// The most descriptors `closeByLoop` will walk. A hard limit above it is a refusal to start, not a leak.
const max_walk: u64 = 1 << 20;

/// What `close_range` does, for kernels (or container profiles) that refuse it: every descriptor from
/// `first` up to the hard limit on descriptors (a descriptor cannot be above it, however it was opened).
pub fn closeByLoop(first: i32) void {
    var lim: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.NOFILE, &lim)) != .SUCCESS) protocol.die(.sandbox);
    if (lim.max > max_walk) protocol.die(.sandbox);
    var fd: i32 = first;
    while (fd < lim.max) : (fd += 1) _ = linux.close(fd);
}

/// Everything that confines the worker. Any step that fails ends the process with the `sandbox` status.
pub fn enter() void {
    if (!supported) protocol.die(.sandbox);
    // No descriptor above standard error is inherited, however the parent opened it.
    if (linux.errno(linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS) closeByLoop(3);
    if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) protocol.die(.sandbox);
    limit(.AS, 768 * 1024 * 1024);
    limit(.CPU, 10);
    limit(.NOFILE, 8);
    limit(.CORE, 0);
    const prog: Prog = .{ .len = filter.len, .filter = &filter };
    if (linux.errno(linux.seccomp(SECCOMP.SET_MODE_FILTER, 0, &prog)) != .SUCCESS) protocol.die(.sandbox);
}

// ---- tests: the filter is run by a small interpreter of classic BPF, without the kernel -----------------

const testing = std.testing;

fn number(s: SYS) u32 {
    return @intCast(@backingInt(s));
}

/// Runs `filter` on a system call, as the kernel would: the verdict is the value of the `ret` it reaches.
fn verdict(arch: u32, nr: u32) u32 {
    var acc: u32 = 0;
    var pc: usize = 0;
    while (true) : (pc += 1) {
        const i = filter[pc];
        switch (i.code) {
            BPF_LD_W_ABS => acc = switch (i.k) {
                off_arch => arch,
                off_nr => nr,
                else => unreachable,
            },
            BPF_JEQ_K => pc += if (acc == i.k) i.jt else i.jf,
            BPF_RET_K => return i.k,
            else => unreachable,
        }
    }
}

test "the filter lets through what the worker needs" {
    if (!supported) return error.SkipZigTest;
    for (allowed) |s| try testing.expectEqual(@as(u32, SECCOMP.RET.ALLOW), verdict(audit_arch, number(s)));
}

test "the filter kills for everything else: files, sockets, processes, programs, signals" {
    if (!supported) return error.SkipZigTest;
    // Some of these numbers exist on x86_64 only (aarch64 has only the newer forms).
    const forbidden = [_][]const u8{ "open", "openat", "socket", "connect", "fork", "vfork", "clone", "clone3", "execve", "execveat", "kill", "tgkill", "ptrace", "mkdir", "unlink", "ioctl", "prctl", "seccomp", "setrlimit", "prlimit64", "close", "dup", "pipe", "poll", "mount", "chdir", "rt_sigaction", "nanosleep", "getpid" };
    inline for (forbidden) |name| {
        if (@hasField(SYS, name)) {
            const s = @field(SYS, name);
            try testing.expectEqual(@as(u32, SECCOMP.RET.KILL_PROCESS), verdict(audit_arch, number(s)));
        }
    }
}

test "another architecture's numbers, and the 32 bit and x32 numbers, are killed, even where they equal an allowed one" {
    if (!supported) return error.SkipZigTest;
    const read: u32 = @backingInt(SYS.read);
    try testing.expectEqual(@as(u32, SECCOMP.RET.KILL_PROCESS), verdict(0x40000003, read)); // AUDIT_ARCH_I386
    try testing.expectEqual(@as(u32, SECCOMP.RET.KILL_PROCESS), verdict(audit_arch ^ 1, read));
    try testing.expectEqual(@as(u32, SECCOMP.RET.KILL_PROCESS), verdict(audit_arch, read | 0x40000000)); // the x32 flag
}

test "the allowed numbers are all different" {
    for (allowed, 0..) |a, i| for (allowed[i + 1 ..]) |b| try testing.expect(a != b);
}

test "without close_range, every descriptor up to the hard limit is closed, not only the first 1023" {
    var lim: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.NOFILE, &lim)) != .SUCCESS) return error.SkipZigTest;
    if (lim.max < 2100) return error.SkipZigTest;
    const saved = lim;
    lim.cur = 2100;
    if (linux.errno(linux.setrlimit(.NOFILE, &lim)) != .SUCCESS) return error.SkipZigTest;
    defer _ = linux.setrlimit(.NOFILE, &saved);
    var fds: [2]i32 = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{})));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.dup3(fds[1], 2000, 0)));
    defer _ = linux.close(2000);
    // A child, because the loop closes every descriptor the test process itself may still use.
    const pid = linux.fork();
    if (pid == 0) {
        closeByLoop(3);
        const r = linux.fcntl(2000, linux.F.GETFD, 0);
        linux.exit_group(if (linux.errno(r) == .BADF) 0 else 1);
    }
    try testing.expect(@as(isize, @bitCast(pid)) > 0);
    var status: i32 = 0;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.waitpid(@intCast(pid), &status, 0)));
    try testing.expectEqual(@as(i32, 0), status);
}
