//! A file write the host only partly completes, staged by running Wasmtime under a file size limit.
//! The host writes each stream write on its own, so the header lands and the data runs into the limit.
//! The host's verdict doesn't say how much it stored, so the call must report its error rather than a count nobody confirmed.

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

/// Under the limit tests/components.py sets, which the data then crosses.
const header: [4096]u8 = @splat('h');
const data: [4096]u8 = @splat('d');

fn exercise(io: Io, c: *Checks) !void {
    const cwd = Io.Dir.cwd();
    var file = try cwd.createFile(io, "short.bin", .{ .read = true });
    defer file.close(io);

    const written = file.writeStreaming(io, &header, &.{&data}, 1);
    try c.expect(if (written) |_| false else |err| err == error.FileTooBig, "a write the host stops partway reports the host's error");

    // Otherwise the check above would pass for a write that failed before writing anything.
    const size = (try file.stat(io)).size;
    var back: [header.len + data.len]u8 = undefined;
    const read = try file.readPositional(io, &.{&back}, 0);
    const landed = size >= header.len and size < back.len and read == size and
        std.mem.eql(u8, back[0..header.len], &header) and std.mem.allEqual(u8, back[header.len..read], 'd');
    try c.expect(landed, "the host wrote part of it before failing");
}

pub const wit_exports = struct {
    pub const run = struct {
        pub fn run() bindings.run_run_result {
            defer io_runtime.deinit();
            return if (checks.run(io_runtime.io(), exercise)) .{ .ok = {} } else .{ .err = {} };
        }
    };
};
