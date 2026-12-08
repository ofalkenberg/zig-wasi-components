//! `wasi3.Io` in a world that imports nothing but stdout and the clocks.
//! The backend must still build there, run tasks, and shut down cleanly with `deinit`.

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

fn square(io: Io, x: u32) u32 {
    io.sleep(.fromMilliseconds(1), .awake) catch {};
    return x * x;
}

fn exercise(io: Io, c: *Checks) !void {
    var task = io.async(square, .{ io, 7 });
    try c.expect(task.await(io) == 49, "a task runs and sleeps");

    var buf: [8]u8 = undefined;
    var input: [8]u8 = undefined;
    var stdin = Io.File.stdin().reader(io, &buf);
    try c.expect(try stdin.interface.readSliceShort(&input) == 0, "stdin is empty when the world has none");
}

pub const wit_exports = struct {
    pub const run = struct {
        pub fn run() bindings.run_run_result {
            defer io_runtime.deinit();
            return if (checks.run(io_runtime.io(), exercise)) .{ .ok = {} } else .{ .err = {} };
        }
    };
};
