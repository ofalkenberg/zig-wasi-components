//! A WASI 0.3 command written against `std.Io` alone.
//! It hashes every regular file in the directory it was given, one task per file, and prints the digests sorted by name.
//!
//! Only the runtime setup below and the `wit_exports` glue at the bottom are specific to components.

const std = @import("std");
const bindings = @import("bindings");
const wasi3 = @import("zig_wasi_components").wasi3.Wasi3(bindings);
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

comptime {
    _ = bindings;
}

var io_runtime: wasi3.Io = .init(std.heap.wasm_allocator, .{});

// Sends std.debug.print, std.log and panic messages through the same runtime.
// It also keeps WASI preview 1 out of the component.
pub const std_options_debug_io = io_runtime.io();

const Digest = struct {
    name: []const u8,
    hash: [Sha256.digest_length]u8 = undefined,
    size: u64 = 0,
    err: ?anyerror = null,

    fn lessThan(_: void, a: Digest, b: Digest) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

fn hashFile(io: Io, dir: Io.Dir, digest: *Digest) void {
    hashFileInner(io, dir, digest) catch |err| {
        digest.err = err;
    };
}

fn hashFileInner(io: Io, dir: Io.Dir, digest: *Digest) !void {
    const file = try dir.openFile(io, digest.name, .{});
    defer file.close(io);
    // The file is read straight into the hasher's buffer, so the reader needs none of its own.
    var reader = file.reader(io, &.{});
    var buf: [4096]u8 = undefined;
    var hashing: Io.Writer.Hashing(Sha256) = .init(&buf);
    digest.size = try reader.interface.streamRemaining(&hashing.writer);
    try hashing.writer.flush();
    digest.hash = hashing.hasher.finalResult();
}

fn hashDirectory(io: Io, gpa: std.mem.Allocator) !void {
    var buf: [512]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buf);
    const out = &stdout.interface;

    var dir = try Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);

    var digests: std.ArrayList(Digest) = .empty;
    defer {
        for (digests.items) |d| gpa.free(d.name);
        digests.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        try digests.append(gpa, .{ .name = try gpa.dupe(u8, entry.name) });
    }

    // One task per file, so the reads overlap while they wait on the host.
    var group: Io.Group = .init;
    for (digests.items) |*digest| group.async(io, hashFile, .{ io, dir, digest });
    try group.await(io);

    std.mem.sort(Digest, digests.items, {}, Digest.lessThan);
    for (digests.items) |d| {
        if (d.err) |err| {
            try out.print("{s}: {t}\n", .{ d.name, err });
        } else {
            try out.print("{x}  {s} ({d} bytes)\n", .{ &d.hash, d.name, d.size });
        }
    }
    try out.flush();
}

pub const wit_exports = struct {
    pub const run = struct {
        pub fn run() bindings.run_run_result {
            hashDirectory(io_runtime.io(), std.heap.wasm_allocator) catch |err| {
                std.log.err("{t}", .{err});
                return .{ .err = {} };
            };
            return .{ .ok = {} };
        }
    };
};
