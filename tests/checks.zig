//! The check list the std.Io fixtures print, one "ok: <check>" line each, which tests/components.py compares with its own list.

const std = @import("std");
const Io = std.Io;

pub const Checks = struct {
    out: *Io.Writer,
    failed: bool = false,

    pub fn expect(c: *Checks, ok: bool, name: []const u8) !void {
        if (!ok) c.failed = true;
        try c.out.print("{s}: {s}\n", .{ if (ok) "ok" else "FAIL", name });
        try c.out.flush();
    }
};

/// Runs `exercise(io, &checks)` with its lines going to stdout, and says whether every check passed.
/// An error that stops it early counts as a failed check.
pub fn run(io: Io, exercise: anytype) bool {
    var buf: [256]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buf);
    var c: Checks = .{ .out = &stdout.interface };
    exercise(io, &c) catch |err| {
        stdout.interface.print("FAIL: {t}\n", .{err}) catch {};
        c.failed = true;
    };
    stdout.interface.flush() catch return false;
    return !c.failed;
}
