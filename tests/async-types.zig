const b = @import("bindings");
const abi = @import("zig_wasi_components").abi;
comptime {
    _ = b;
}
pub const wit_exports = struct {
    pub fn run() bool {
        const api = b.test_async_types_api;
        const nested = api.nested();
        const outer = api.intrinsics_nested.stream1;
        defer outer.dropReadable(nested);
        var buf: [outer.elem_size]u8 align(outer.elem_align) = undefined;
        const read = outer.readRaw(nested, @intFromPtr(&buf), 1);
        if (read != .done or read.done.result != .dropped or read.done.progress != 0) @trap();

        const ns = api.intrinsics_repeated;
        const a = ns.stream0.new();
        const c = ns.stream1.new();
        ns.stream0.dropWritable(a.writable);
        ns.stream1.dropWritable(c.writable);
        const result = api.repeated(a.readable, c.readable);
        defer ns.stream2.dropReadable(result);
        var values: [1]u64 = undefined;
        const repeated = ns.stream2.read(result, &values);
        if (repeated != .done or repeated.done.result != .dropped or repeated.done.progress != 0) @trap();

        const future = api.intrinsics_signal.future0;
        const ends = future.new();
        var delivery: abi.FutureDelivery(future) = undefined;
        delivery.start(ends.writable, {});
        const signalled = api.signal(ends.readable);
        delivery.finish();
        return signalled and listsOfRecords() and startingCalls() and emptySlices();
    }
};

/// Lists of records are converted into `cabi_realloc` memory on their way to the other component.
/// Both sides have to free those copies once they've been read, so a loop of calls doesn't keep any.
/// The provider also has to free each call's arguments when it ends, even while another of its exports is parked.
fn listsOfRecords() bool {
    const api = b.test_async_types_api;
    const hold = api.intrinsics_hold;
    const ends = hold.future0.new();
    var parked: hold.Call = .{};
    const started = parked.start(ends.readable, false);
    if (started.status != .started) return false;

    const items = [_]api.types.pair{
        .{ .name = "a", .tags = &.{ .{ "x", 1 }, .{ "y", 2 } } },
        .{ .name = "bc", .tags = &.{.{ "z", 3 }} },
    };
    const live = abi.realloc_state.blocks.items.len;
    for (0..50) |_| {
        if (api.total(&items) != 12 or api.total_later(&items) != 12) return false;
        if (api.units(&.{ .only, .only, .only }) != 3) return false;
        for ([_][]const api.types.pair{ api.pairs(3), api.pairs_now(3) }) |got| {
            defer abi.realloc_state.releaseValue(got);
            if (got.len != 3) return false;
            for (got, 0..) |p, i| {
                if (p.name.len != i + 1 or p.tags.len != 1 or p.tags[0][1] != i) return false;
            }
        }
    }

    var delivery: abi.FutureDelivery(hold.future0) = undefined;
    delivery.start(ends.writable, {});
    const status = abi.awaitSubtask(started);
    delivery.finish();
    return status == .returned and parked.result() == 0 and abi.realloc_state.blocks.items.len == live;
}

/// A call the callee isn't ready for yet returns `.starting`.
/// Its lowered arguments have to stay until the callee reads them, and go away when the call is canceled before it starts.
fn startingCalls() bool {
    const api = b.test_async_types_api;
    const hold = api.intrinsics_hold;
    const later = api.intrinsics_total_later;
    const tally = api.resources.tally;
    const live = abi.realloc_state.blocks.items.len;
    // Made before calls are held back, since the constructor would have to wait too.
    const counter = tally.new(100);
    defer tally.drop(counter);
    const ends = hold.future0.new();
    var parked: hold.Call = .{};
    const started = parked.start(ends.readable, true);
    if (started.status != .started) return false;

    const items = [_]api.types.pair{.{ .name = "a", .tags = &.{ .{ "x", 1 }, .{ "y", 2 } } }};
    // Lowered after the first calls' copies, so these would take their place if those were freed too early, and change their totals.
    const others = [_]api.types.pair{.{ .name = "bcd", .tags = &.{.{ "zz", 30 }} }};
    var queued: later.Call = .{};
    var queued_add: tally.intrinsics_add.Call = .{};
    var dropped: later.Call = .{};
    var dropped_add: tally.intrinsics_add.Call = .{};
    const first = queued.start(&items);
    const first_add = queued_add.start(counter, &items, &items);
    const second = dropped.start(&others);
    const second_add = dropped_add.start(counter, &others, &others);
    for ([_]abi.SubtaskResult{ first, first_add, second, second_add }) |call| {
        if (call.status != .starting) return false;
    }
    for ([_]abi.SubtaskResult{ second, second_add }) |call| {
        if (abi.cancelSubtask(call.subtask) != .start_cancelled) return false;
        abi.dropSubtask(call.subtask);
    }
    dropped.releaseArguments();
    dropped_add.releaseArguments();

    var delivery: abi.FutureDelivery(hold.future0) = undefined;
    delivery.start(ends.writable, {});
    const held = abi.awaitSubtask(started);
    delivery.finish();
    if (held != .returned) return false;
    _ = parked.result();
    if (abi.awaitSubtask(first) != .returned or queued.result() != 6) return false;
    if (abi.awaitSubtask(first_add) != .returned or queued_add.result() != 112) return false;
    return abi.realloc_state.blocks.items.len == live;
}

/// A zero-length allocation points past the end of memory, and the canonical ABI checks the bounds of empty lists too.
fn emptySlices() bool {
    const api = b.test_async_types_api;
    const s = abi.allocator.alloc(u8, 0) catch return false;
    const xs = abi.allocator.alloc(u32, 0) catch return false;
    if (api.sizes(s, xs) != 0) return false;
    abi.ErrorContextValue.new(s).drop();
    var later: api.intrinsics_sizes_later.Call = .{};
    const started = later.start(s, xs);
    return abi.awaitSubtask(started) == .returned and later.result() == 0;
}
