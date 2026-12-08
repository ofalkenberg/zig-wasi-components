//! Reads stdin from and writes stderr to `held-verdict-provider.zig`, which ends each stream but holds its verdict back.
//! A read or write waiting for that verdict must be cancelable, and the verdict must then go to the next one.

const std = @import("std");
const bindings = @import("bindings");
const wasi3 = @import("zig_wasi_components").wasi3.Wasi3(bindings);
const checks = @import("checks.zig");
const Checks = checks.Checks;
const Io = std.Io;

comptime {
    _ = bindings;
}

var io_runtime: wasi3.Io = .init(std.heap.wasm_allocator, .{});
pub const std_options_debug_io = io_runtime.io();

const control = bindings.wasi_cli_held_verdict;

fn readStdin(io: Io, buf: []u8) Io.File.ReadStreamingError!usize {
    return Io.File.stdin().readStreaming(io, &.{buf});
}

/// Lets a task that was just started run until it blocks.
fn settle(io: Io) !void {
    try io.sleep(.fromMilliseconds(5), .awake);
}

fn writeStderr(io: Io, bytes: []const u8) Io.File.Writer.Error!usize {
    return Io.File.stderr().writeStreaming(io, "", &.{bytes}, 1);
}

fn failedWith(result: anytype, expected: anyerror) bool {
    return if (result) |_| false else |err| err == expected;
}

fn exercise(io: Io, c: *Checks) !void {
    var buf: [16]u8 = undefined;

    // The provider can only write into a read that is already waiting.
    var first = try io.concurrent(readStdin, .{ io, &buf });
    try settle(io);
    control.feed_stdin();
    const n = try first.await(io);
    try c.expect(std.mem.eql(u8, buf[0..n], "abc"), "the data comes without waiting for the verdict");

    var held = try io.concurrent(readStdin, .{ io, &buf });
    try settle(io);
    try c.expect(failedWith(held.cancel(io), error.Canceled), "a read waiting for the verdict can be canceled");

    var failing = try io.concurrent(readStdin, .{ io, &buf });
    try settle(io);
    control.fail_stdin();
    try c.expect(failedWith(failing.await(io), error.InputOutput), "the verdict goes to the next read");
    try c.expect(failedWith(readStdin(io, &buf), error.EndOfStream), "then stdin is at end of stream");

    // Nobody reads stderr, so the write waits until the provider stops reading, and then for the verdict.
    var blocked = try io.concurrent(writeStderr, .{ io, "x" });
    try settle(io);
    control.stop_reading_stderr();
    try settle(io);
    try c.expect(failedWith(blocked.cancel(io), error.Canceled), "a write waiting for the verdict can be canceled");

    var refused = try io.concurrent(writeStderr, .{ io, "y" });
    try settle(io);
    control.fail_stderr();
    try c.expect(failedWith(refused.await(io), error.InputOutput), "the verdict goes to the next write");
    try c.expect(failedWith(writeStderr(io, "z"), error.InputOutput), "then every write reports it");
}

pub const wit_exports = struct {
    pub const run = struct {
        pub fn run() bindings.run_run_result {
            defer io_runtime.deinit();
            return if (checks.run(io_runtime.io(), exercise)) .{ .ok = {} } else .{ .err = {} };
        }
    };
};
