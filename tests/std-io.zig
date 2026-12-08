//! Runs `wasi3.Io` through plain `std.Io` calls: scheduling, files and directories in the preopen, stdin, TCP, UDP and DNS.
//! Each check prints one line, and tests/components.py compares the whole output against STD_IO_CHECKS.

const std = @import("std");
const bindings = @import("bindings");
const zwc = @import("zig_wasi_components");
const wasi3 = zwc.wasi3.Wasi3(bindings);
const checks = @import("checks.zig");
const Checks = checks.Checks;
const Io = std.Io;

comptime {
    _ = bindings;
}

var io_runtime: wasi3.Io = .init(std.heap.wasm_allocator, .{});
pub const std_options_debug_io = io_runtime.io();

/// `cabi_realloc` takes its memory from here, so the checks can watch it come and go.
var realloc_counter: std.testing.FailingAllocator = .init(std.heap.wasm_allocator, .{});
pub const wit_allocator = realloc_counter.allocator();

fn reallocBytes() usize {
    return realloc_counter.allocated_bytes - realloc_counter.freed_bytes;
}

fn millis(ms: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

fn Payload(comptime Func: type) type {
    return @typeInfo(@typeInfo(Func).@"fn".return_type.?).error_union.payload;
}

/// Runs `func` against a deadline and returns null if it is still blocked after `ms`.
/// A call that never returns then fails its check instead of hanging the test.
fn within(io: Io, ms: i64, func: anytype, args: std.meta.ArgsTuple(@TypeOf(func))) !?Payload(@TypeOf(func)) {
    const Outcome = union(enum) {
        done: @typeInfo(@TypeOf(func)).@"fn".return_type.?,
        timeout: Io.Cancelable!void,
    };
    var buf: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(io, &buf);
    defer while (select.cancel()) |_| {};
    try select.concurrent(.done, func, args);
    try select.concurrent(.timeout, Io.sleep, .{ io, .fromMilliseconds(ms), .awake });
    const first = try select.await();
    return switch (first) {
        .done => |result| try result,
        .timeout => null,
    };
}

fn napper(io: Io, ms: i64) error{Canceled}!u32 {
    var steps: u32 = 0;
    while (steps < 3) : (steps += 1) try io.sleep(.fromMilliseconds(ms), .awake);
    return steps;
}

fn forever(io: Io) error{Canceled}!void {
    try io.sleep(.fromSeconds(3600), .awake);
}

fn producer(io: Io, q: *Io.Queue(u32), base: u32) void {
    for (0..3) |i| {
        q.putOne(io, base + @as(u32, @intCast(i))) catch return;
        io.sleep(.fromMilliseconds(2), .awake) catch return;
    }
}

fn incrementLocked(io: Io, mutex: *Io.Mutex, total: *u32) void {
    for (0..50) |_| {
        mutex.lock(io) catch return;
        defer mutex.unlock(io);
        const before = total.*;
        // Yield with the lock held, so broken exclusion shows up as lost increments.
        io.sleep(.fromNanoseconds(1), .awake) catch {};
        total.* = before + 1;
    }
}

fn holdUntil(io: Io, mutex: *Io.Mutex, release: *Io.Event) void {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    release.waitUncancelable(io);
}

fn lockOnce(io: Io, mutex: *Io.Mutex) error{Canceled}!void {
    try mutex.lock(io);
    mutex.unlock(io);
}

/// The holder is released before the first waiter is canceled, so the unlock happens while that waiter is still queued.
/// The second waiter must still get the lock.
fn cancelRacesUnlock(io: Io) !bool {
    var mutex: Io.Mutex = .init;
    var release: Io.Event = .unset;
    var holder = try io.concurrent(holdUntil, .{ io, &mutex, &release });
    try io.sleep(.fromMilliseconds(1), .awake);
    var first = try io.concurrent(lockOnce, .{ io, &mutex });
    try io.sleep(.fromMilliseconds(1), .awake);
    var second = try io.concurrent(lockOnce, .{ io, &mutex });
    try io.sleep(.fromMilliseconds(1), .awake);
    release.set(io);
    first.cancel(io) catch {};
    const second_done = second.await(io);
    holder.await(io);
    return if (second_done) |_| true else |_| false;
}

const Wide = struct {
    value: u64 align(64),
};

fn checkAlignment(wide: Wide) bool {
    return wide.value == 7;
}

fn scheduling(io: Io, c: *Checks) !void {
    var a = io.async(napper, .{ io, 6 });
    var b = io.async(napper, .{ io, 4 });
    const a_steps = try a.await(io);
    const b_steps = try b.await(io);
    try c.expect(a_steps == 3 and b_steps == 3, "async tasks run to completion");

    var sleeper = try io.concurrent(forever, .{io});
    try io.sleep(.fromMilliseconds(3), .awake);
    try c.expect(sleeper.cancel(io) == error.Canceled, "canceling a sleeping task");

    var queue_buf: [4]u32 = undefined;
    var queue: Io.Queue(u32) = .init(&queue_buf);
    var producers: Io.Group = .init;
    producers.async(io, producer, .{ io, &queue, 100 });
    producers.async(io, producer, .{ io, &queue, 200 });
    var sum: u32 = 0;
    for (0..6) |_| sum += try queue.getOne(io);
    try producers.await(io);
    try c.expect(sum == 906, "group producers feed a queue");

    var sleepers: Io.Group = .init;
    try sleepers.concurrent(io, forever, .{io});
    try sleepers.concurrent(io, forever, .{io});
    try io.sleep(.fromMilliseconds(2), .awake);
    sleepers.cancel(io);
    try c.expect(true, "canceling a group");

    // The member is woken first, so it finishes before the canceled awaiter runs again.
    var ready: Io.Event = .unset;
    var awaiter = try io.concurrent(awaitGroupOf, .{ io, &ready });
    try io.sleep(.fromMilliseconds(2), .awake);
    ready.set(io);
    try c.expect(awaiter.cancel(io) == error.Canceled, "a canceled Group.await reports it after its last member finishes");

    try c.expect(try within(io, 5, Io.sleep, .{ io, .fromMilliseconds(500), .awake }) == null, "select returns the first timeout");

    var mutex: Io.Mutex = .init;
    var total: u32 = 0;
    var contenders: Io.Group = .init;
    for (0..4) |_| try contenders.concurrent(io, incrementLocked, .{ io, &mutex, &total });
    try contenders.await(io);
    try c.expect(total == 200, "mutex under contention");
    try c.expect(try cancelRacesUnlock(io), "a canceled lock waiter does not swallow the unlock");

    var never: Io.Event = .unset;
    try c.expect(never.waitTimeout(io, millis(4)) == error.Timeout, "a timed event wait times out");

    // std's start thunk checks the context alignment in safe builds.
    var wide = try io.concurrent(checkAlignment, .{Wide{ .value = 7 }});
    try c.expect(wide.await(io), "over-aligned task arguments");
}

fn awaitGroupOf(io: Io, ready: *Io.Event) Io.Cancelable!void {
    var group: Io.Group = .init;
    group.async(io, Io.Event.waitUncancelable, .{ ready, io });
    return group.await(io);
}

fn standardInput(io: Io, c: *Checks) !void {
    var buf: [64]u8 = undefined;
    var reader = Io.File.stdin().reader(io, &buf);
    var input: [16]u8 = undefined;
    const n = try reader.interface.readSliceShort(&input);
    try c.expect(std.mem.eql(u8, input[0..n], "one\ntwo\n"), "stdin lines until end of stream");
}

const seek_flood_len = 8 * 1024 * 1024;

fn streamingFlood(io: Io, file: Io.File) !void {
    const n = try file.writeStreaming(io, "", &.{"a"}, seek_flood_len);
    if (n != seek_flood_len) return error.ShortWrite;
}

fn filesystem(io: Io, gpa: std.mem.Allocator, c: *Checks) !void {
    const cwd = Io.Dir.cwd();
    cwd.deleteTree(io, "std-io") catch {};
    try cwd.createDirPath(io, "std-io/a/b");
    try cwd.writeFile(io, .{ .sub_path = "std-io/a/b/hello.txt", .data = "hello, wasi 0.3.3\n" });
    const back = try cwd.readFileAlloc(io, "std-io/a/b/hello.txt", gpa, .limited(1 << 20));
    defer gpa.free(back);
    try c.expect(std.mem.eql(u8, back, "hello, wasi 0.3.3\n"), "write a file and read it back");

    {
        var file = try cwd.createFile(io, "std-io/big.txt", .{ .read = true });
        defer file.close(io);
        var wbuf: [512]u8 = undefined;
        var writer = file.writer(io, &wbuf);
        for (0..1000) |i| try writer.interface.print("line {d}\n", .{i});
        try writer.interface.flush();
        const stat = try file.stat(io);
        try c.expect(stat.kind == .file and stat.size == writer.pos, "stat matches what was written");

        var rbuf: [64]u8 = undefined;
        var reader = file.reader(io, &rbuf);
        var lines: usize = 0;
        while (try reader.interface.takeDelimiter('\n')) |_| lines += 1;
        try c.expect(lines == 1000, "positional reads see every line");
    }

    {
        // The flood starts first, so the seek happens while its write is in flight.
        // The seek must wait for it, or the flood's length gets added to the new offset and the X lands past the end of the file.
        var file = try cwd.createFile(io, "std-io/seek.bin", .{ .read = true });
        defer file.close(io);
        var flood_task = try io.concurrent(streamingFlood, .{ io, file });
        try io.sleep(.fromMilliseconds(1), .awake);
        var wbuf: [16]u8 = undefined;
        var writer = file.writerStreaming(io, &wbuf);
        try writer.seekTo(100);
        try writer.interface.writeAll("X");
        try writer.interface.flush();
        try flood_task.await(io);
        var byte: [1]u8 = undefined;
        _ = try file.readPositionalAll(io, &byte, 100);
        const len = try file.length(io);
        try c.expect(byte[0] == 'X' and len == seek_flood_len, "a seek waits for a streaming write in flight");
    }

    {
        var atomic = try cwd.createFileAtomic(io, "std-io/a/config.json", .{ .replace = true });
        defer atomic.deinit(io);
        var wbuf: [64]u8 = undefined;
        var writer = atomic.file.writer(io, &wbuf);
        try writer.interface.writeAll("{\"atomic\":true}");
        try writer.interface.flush();
        try atomic.replace(io);
    }
    const config = try cwd.readFileAlloc(io, "std-io/a/config.json", gpa, .limited(1024));
    defer gpa.free(config);
    try c.expect(std.mem.eql(u8, config, "{\"atomic\":true}"), "atomic file replaced into place");

    try cwd.symLink(io, "nowhere", "std-io/dangling", .{});
    const through_link = cwd.createFile(io, "std-io/dangling", .{ .exclusive = true });
    if (through_link) |file| file.close(io) else |_| {}
    try c.expect(through_link == error.PathAlreadyExists and cwd.statFile(io, "std-io/nowhere", .{}) == error.FileNotFound, "exclusive create refuses a dangling symlink");

    try cwd.symLink(io, "b/hello.txt", "std-io/a/link", .{});
    var link_buf: [64]u8 = undefined;
    const link_len = try cwd.readLink(io, "std-io/a/link", &link_buf);
    try c.expect(std.mem.eql(u8, link_buf[0..link_len], "b/hello.txt"), "symlink and readLink");

    try cwd.rename("std-io/big.txt", cwd, "std-io/a/moved.txt", io);
    try c.expect((try cwd.statFile(io, "std-io/a/moved.txt", .{})).size > 8_000, "rename keeps the contents");

    var dir = try cwd.openDir(io, "std-io/a", .{ .iterate = true });
    defer dir.close(io);
    const expected = [_][]const u8{ "b", "config.json", "link", "moved.txt" };
    var seen: [expected.len]bool = @splat(false);
    var listed: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| : (listed += 1) {
        for (expected, &seen) |name, *found| {
            if (std.mem.eql(u8, entry.name, name)) found.* = true;
        }
    }
    try c.expect(listed == expected.len and std.mem.allEqual(bool, &seen, true), "directory listing");

    const live = live: {
        var again = dir.iterate();
        while (try again.next(io)) |_| {}
        break :live reallocBytes();
    };
    for (0..100) |_| {
        var again = dir.iterate();
        while (try again.next(io)) |_| {}
        _ = try cwd.readLink(io, "std-io/a/link", &link_buf);
    }
    try c.expect(realloc_counter.allocations > 0, "cabi_realloc uses the root's wit_allocator");
    try c.expect(reallocBytes() == live, "copied import results do not pile up");

    try c.expect(cwd.openFile(io, "std-io/missing", .{}) == error.FileNotFound, "missing file is FileNotFound");
    try c.expect(cwd.createDir(io, "std-io/a", .default_dir) == error.PathAlreadyExists, "existing directory is PathAlreadyExists");
    const outside = Io.Dir.openDirAbsolute(io, "/nowhere/at/all", .{});
    try c.expect(outside == error.AccessDenied or outside == error.FileNotFound, "paths outside the preopens are refused");

    try cwd.deleteTree(io, "std-io");
    try c.expect(cwd.statFile(io, "std-io", .{}) == error.FileNotFound, "deleteTree removes everything");

    const retried = for (0..8) |fail_index| {
        if (!retryAfterFailedLoad(fail_index)) break false;
    } else true;
    try c.expect(retried, "a failed preopen load can be retried");
}

/// Fails allocation number `fail_index` of the first handle-table load.
/// A failed load must leave the table untouched, so the retry finds both preopens at the right handles.
fn retryAfterFailedLoad(fail_index: usize) bool {
    var failing: std.testing.FailingAllocator = .init(std.heap.wasm_allocator, .{ .fail_index = fail_index });
    var runtime: wasi3.Io = .init(failing.allocator(), .{});
    defer runtime.deinit();
    const io = runtime.io();
    _ = Io.Dir.cwd().statFile(io, ".", .{}) catch {};
    failing.fail_index = std.math.maxInt(usize);
    const root = Io.Dir.cwd().statFile(io, ".", .{}) catch return false;
    // Go through the handle std gives for /data, not its path, which resolves by name and would hide a shifted handle.
    // Only /data has the marker.
    var arena: std.heap.ArenaAllocator = .init(std.heap.wasm_allocator);
    defer arena.deinit();
    const preopens = runtime.preopens(arena.allocator()) catch return false;
    const data = (preopens.get("/data") orelse return false).dir;
    _ = data.statFile(io, "marker", .{}) catch return false;
    return root.kind == .directory;
}

fn echoOnce(io: Io, server: *Io.net.Server) !void {
    var stream = try server.accept(io);
    defer stream.close(io);
    var rbuf: [64]u8 = undefined;
    var wbuf: [64]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var writer = stream.writer(io, &wbuf);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    try writer.interface.print("echo: {s}\n", .{line});
    try writer.interface.flush();
}

fn acceptForever(io: Io, server: *Io.net.Server) !void {
    while (true) {
        var stream = try server.accept(io);
        stream.close(io);
    }
}

const flood_len = 4 * 1024 * 1024;

fn flood(io: Io, stream: Io.net.Stream, byte: u8) !void {
    var buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &buf);
    try writer.interface.splatByteAll(byte, flood_len);
    try writer.interface.flush();
}

fn discardAll(io: Io, stream: Io.net.Stream) Io.net.Stream.Reader.Error!usize {
    var buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &buf);
    return reader.interface.discardRemaining() catch reader.err.?;
}

/// Accepts one connection and counts the bytes until the peer closes it.
/// Reading starts late, so the socket buffers fill up and the writers block.
/// With a deadline, returns null if the FIN doesn't come within `deadline_ms`.
fn drain(io: Io, server: *Io.net.Server, deadline_ms: ?i64) !?usize {
    var stream = try server.accept(io);
    defer stream.close(io);
    try io.sleep(.fromMilliseconds(30), .awake);
    const ms = deadline_ms orelse return try discardAll(io, stream);
    return within(io, ms, discardAll, .{ io, stream });
}

fn readOnce(io: Io, stream: Io.net.Stream) Io.net.Stream.Reader.Error!usize {
    var buf: [16]u8 = undefined;
    var data: [1][]u8 = .{&buf};
    return stream.read(io, &data);
}

/// By the time the flood ends, the late writer is queued on the stream, so the shutdown comes right as the gate is handed over to it.
fn floodThenShutdown(io: Io, stream: Io.net.Stream) !void {
    try flood(io, stream, 'a');
    try stream.shutdown(io, .send);
}

/// The batch's second launch fails, so its first read must be stopped before the error comes back.
/// Otherwise it would take the bytes the peer sends afterwards.
fn batchLaunchFailure(io: Io, server: *Io.net.Server) !bool {
    var failing: std.testing.FailingAllocator = .init(std.heap.wasm_allocator, .{});
    var runtime: wasi3.Io = .init(failing.allocator(), .{});
    defer runtime.deinit();
    const rio = runtime.io();
    var stream = try server.socket.address.connect(rio, .{ .mode = .stream });
    defer stream.close(rio);
    {
        var peer = try server.accept(io);
        defer peer.close(io);
        var bufs: [2][8]u8 = undefined;
        var data: [2][1][]u8 = .{ .{&bufs[0]}, .{&bufs[1]} };
        var storage: [2]Io.Operation.Storage = undefined;
        var batch: Io.Batch = .init(&storage);
        for (&data) |*d| _ = batch.add(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = d } });
        failing.fail_index = failing.alloc_index + 1;
        const launched = batch.awaitConcurrent(rio, .none);
        failing.fail_index = std.math.maxInt(usize);
        if (launched) |_| return false else |err| if (err != error.ConcurrencyUnavailable) return false;
        var writer = peer.writer(io, &.{});
        try writer.interface.writeAll("hi");
    }
    return try readOnce(rio, stream) == 2;
}

fn shutDownReadsAfter(io: Io, stream: Io.net.Stream, ms: i64) !void {
    try io.sleep(.fromMilliseconds(ms), .awake);
    try stream.shutdown(io, .recv);
}

fn writeLate(io: Io, stream: Io.net.Stream) void {
    var writer = stream.writer(io, &.{});
    writer.interface.writeAll("late") catch {};
}

fn exchange(io: Io, stream: Io.net.Stream, message: []const u8, reply_buf: []u8) ![]const u8 {
    var wbuf: [64]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    var reader = stream.reader(io, reply_buf);
    try writer.interface.print("{s}\n", .{message});
    try writer.interface.flush();
    return reader.interface.takeDelimiterExclusive('\n');
}

fn lookupAll(io: Io, host: Io.net.HostName) !void {
    var buf: [8]Io.net.HostName.LookupResult = undefined;
    var results: Io.Queue(Io.net.HostName.LookupResult) = .init(&buf);
    try host.lookup(io, &results, .{ .port = 80 });
    while (results.getOne(io)) |_| {} else |err| switch (err) {
        error.Closed => {},
        else => |e| return e,
    }
}

fn tcp(io: Io, c: *Checks) !void {
    const loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try loopback.listen(io, .{});
    defer server.deinit(io);
    const localhost: Io.net.HostName = try .init("localhost");

    var echo = try io.concurrent(echoOnce, .{ io, &server });
    {
        var stream = try localhost.connect(io, server.socket.address.ip4.port, .{ .mode = .stream });
        defer stream.close(io);
        var reply_buf: [64]u8 = undefined;
        const reply = try exchange(io, stream, "by name", &reply_buf);
        try c.expect(std.mem.eql(u8, reply, "echo: by name"), "tcp echo through HostName.connect");
    }
    try echo.await(io);

    {
        // Both writers block on full socket buffers, so their copies on the shared send stream overlap.
        var reader = try io.concurrent(drain, .{ io, &server, null });
        var stream = try server.socket.address.connect(io, .{ .mode = .stream });
        var first = try io.concurrent(flood, .{ io, stream, 'a' });
        var second = try io.concurrent(flood, .{ io, stream, 'b' });
        const first_done = first.await(io);
        const second_done = second.await(io);
        stream.close(io);
        const received = try reader.await(io);
        try first_done;
        try second_done;
        try c.expect(received == 2 * flood_len, "concurrent writers share one tcp stream");
    }

    {
        var reader = try io.concurrent(drain, .{ io, &server, 2000 });
        var stream = try server.socket.address.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var first = try io.concurrent(floodThenShutdown, .{ io, stream });
        var second = try io.concurrent(writeLate, .{ io, stream });
        const first_done = first.await(io);
        second.await(io);
        const received = try reader.await(io);
        try first_done;
        try c.expect((received orelse 0) >= flood_len, "a shutdown during a gate handoff still sends the FIN");
    }

    {
        // The read is blocked on a quiet peer when another task shuts the receive side down.
        var stream = try server.socket.address.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var peer = try server.accept(io);
        defer peer.close(io);
        var shutter = try io.concurrent(shutDownReadsAfter, .{ io, stream, 5 });
        const woken = try within(io, 2000, readOnce, .{ io, stream });
        try shutter.await(io);
        const late = try within(io, 2000, readOnce, .{ io, stream });
        try c.expect(late == 0, "a read after shutdown(recv) ends at once");
        try c.expect(woken == 0, "shutdown(recv) ends a read blocked on a quiet peer");
    }

    try c.expect(try batchLaunchFailure(io, &server), "a batch that can't launch everything leaves nothing running");

    var acceptor = try io.concurrent(acceptForever, .{ io, &server });
    try io.sleep(.fromMilliseconds(5), .awake);
    try c.expect(acceptor.cancel(io) == error.Canceled, "canceling a blocked accept");

    const live = live: {
        try lookupAll(io, localhost);
        break :live reallocBytes();
    };
    for (0..20) |_| try lookupAll(io, localhost);
    try c.expect(reallocBytes() == live, "lookup results do not pile up");
}

/// A `Call` used twice must return the second result, not the one it kept from the first.
/// Both lists are kept until the end, so the second can't reuse the first one's memory and hide a stale result.
fn reusedCall(c: *Checks) !void {
    const lookup = bindings.wasi_sockets_ip_name_lookup;
    const Address = bindings.wasi_sockets_types.types.ip_address;
    var call: lookup.intrinsics_resolve_addresses.Call = .{};
    var lists: [2][]const Address = @splat(&.{});
    defer for (lists) |list| zwc.abi.realloc_state.release(list);
    for ([_][]const u8{ "127.0.0.1", "::1" }, &lists) |name, *list| {
        if (zwc.abi.awaitSubtask(call.start(name)) != .returned) continue;
        switch (call.result()) {
            .ok => |addresses| list.* = addresses,
            .err => {},
        }
    }
    const ok = lists[0].len != 0 and lists[0][0] == .ipv4 and lists[1].len != 0 and lists[1][0] == .ipv6;
    try c.expect(ok, "a reused Call returns its new result");
}

fn udp(io: Io, c: *Checks) !void {
    const loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const a = try loopback.bind(io, .{ .mode = .dgram });
    defer a.close(io);
    const b = try loopback.bind(io, .{ .mode = .dgram });
    defer b.close(io);

    var buf: [64]u8 = undefined;
    try c.expect(b.receiveTimeout(io, &buf, millis(20)) == error.Timeout, "receiveTimeout on a quiet socket");

    try a.send(io, &b.address, "datagram one");
    const message = try b.receive(io, &buf);
    try c.expect(std.mem.eql(u8, message.data, "datagram one") and message.from.ip4.port == a.address.ip4.port, "udp send and receive");

    try a.send(io, &b.address, "this one does not fit");
    var small: [4]u8 = undefined;
    const cut = try b.receive(io, &small);
    try c.expect(cut.flags.trunc and std.mem.eql(u8, cut.data, "this"), "oversized datagram is truncated");

    const connected = try b.address.connect(io, .{ .mode = .dgram });
    defer connected.close(io);
    var wbuf: [16]u8 = undefined;
    var writer = connected.writer(io, &wbuf);
    try writer.interface.writeAll("one ");
    try writer.interface.writeAll("datagram, sent through a connected UDP stream");
    try writer.interface.flush();
    const whole = try b.receive(io, &buf);
    try b.send(io, &whole.from, "reply!");
    var head: [3]u8 = undefined;
    var tail: [8]u8 = undefined;
    var data: [2][]u8 = .{ &head, &tail };
    const reply_len = try connected.read(io, &data);
    const reply_ok = reply_len == 6 and std.mem.eql(u8, &head, "rep") and std.mem.eql(u8, tail[0..3], "ly!");
    try c.expect(std.mem.eql(u8, whole.data, "one datagram, sent through a connected UDP stream") and reply_ok, "connected UDP stream reads and writes datagrams");
}

fn exercise(io: Io, c: *Checks) !void {
    try scheduling(io, c);
    try standardInput(io, c);
    try filesystem(io, std.heap.wasm_allocator, c);
    try tcp(io, c);
    try reusedCall(c);
    try udp(io, c);
}

pub const wit_exports = struct {
    pub const run = struct {
        pub fn run() bindings.run_run_result {
            return if (checks.run(io_runtime.io(), exercise)) .{ .ok = {} } else .{ .err = {} };
        }
    };
};
