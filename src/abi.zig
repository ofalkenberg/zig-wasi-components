//! Canonical ABI runtime helpers.
//!
//! The generated bindings use them to lift and lower WIT values across the component boundary.

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");
const is_wasm = builtin.target.cpu.arch == .wasm32 or builtin.target.cpu.arch == .wasm64;

pub const MAX_FLAT_PARAMS: usize = 16;
pub const MAX_FLAT_RESULTS: usize = 1;
pub const MAX_FLAT_ASYNC_PARAMS: usize = 4;

pub const BLOCKED: u32 = 0xFFFF_FFFF;

pub const Event = enum(u32) {
    none = 0,
    subtask = 1,
    stream_read = 2,
    stream_write = 3,
    future_read = 4,
    future_write = 5,
    task_cancelled = 6,
    _,
};

pub const CallbackCode = enum(u32) {
    exit = 0,
    yield = 1,
    wait = 2,

    pub fn pack(code: CallbackCode, waitable_set_index: u32) u32 {
        return @backingInt(code) | (waitable_set_index << 4);
    }
};

pub const Status = enum(u32) {
    starting = 0,
    started = 1,
    returned = 2,
    start_cancelled = 3,
    return_cancelled = 4,
    _,

    /// True once the subtask is over, whether it returned or was cancelled.
    pub fn isTerminal(status: Status) bool {
        return switch (status) {
            .returned, .start_cancelled, .return_cancelled => true,
            else => false,
        };
    }
};

pub const CopyResult = enum(u32) {
    completed = 0,
    dropped = 1,
    cancelled = 2,
    _,
};

pub const SubtaskResult = struct {
    status: Status,
    subtask: u32,

    pub fn unpack(packed_value: u32) SubtaskResult {
        return .{
            .status = @fromBackingInt(@intCast(packed_value & 0xF)),
            .subtask = packed_value >> 4,
        };
    }
};

pub const CopyOutcome = union(enum) {
    blocked,
    done: struct { result: CopyResult, progress: u32 },

    pub fn unpack(packed_value: u32) CopyOutcome {
        if (packed_value == BLOCKED) return .blocked;
        return .{ .done = .{
            .result = @fromBackingInt(@intCast(packed_value & 0xF)),
            .progress = packed_value >> 4,
        } };
    }
};

pub const StreamEndsI64 = struct {
    readable: u32,
    writable: u32,

    pub fn unpack(packed_value: u64) StreamEndsI64 {
        return .{
            .readable = @truncate(packed_value),
            .writable = @truncate(packed_value >> 32),
        };
    }
};

pub const ErrorContext = enum(u32) { _ };

pub const Stream = enum(u32) { _ };

pub const Future = enum(u32) { _ };

pub const Realloc = struct {
    gpa: std.mem.Allocator,
    /// Number of export tasks currently in flight.
    /// The blocks back lifted parameters and import results of every task in the instance, and tasks interleave, so only the last one out may free them all.
    live_tasks: u32 = 0,
    /// Every block handed out and not freed yet, oldest first.
    blocks: std.ArrayList(Block) = .empty,
    /// Serial number of the next block.
    next_serial: u64 = 0,
    /// Never wraps in practice, so an owner can't be handed out again while its task still runs.
    next_owner: u64 = 1,

    const Block = struct { ptr: [*]u8, len: usize, alignment: std.mem.Alignment, serial: u64, owner: Owner = .none };

    /// The export task whose lifted arguments a block holds, so they go when that task ends rather than when every task has.
    pub const Owner = enum(u64) { none = 0, _ };

    /// The blocks allocated between two points, such as the copies an import call made of its list arguments.
    pub const Span = struct {
        from: u64 = 0,
        to: u64 = 0,
    };

    pub fn init(gpa: std.mem.Allocator) Realloc {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Realloc) void {
        self.reset();
        self.blocks.deinit(self.gpa);
    }

    pub fn enterTask(self: *Realloc) void {
        self.live_tasks += 1;
    }

    /// Ends an export task, freeing the arguments `adopt` gave to `owner` and the result copies in `lowered`.
    /// The last task out frees every block instead.
    pub fn endTask(self: *Realloc, owner: Owner, lowered: Span) void {
        std.debug.assert(self.live_tasks > 0);
        self.live_tasks -= 1;
        if (self.live_tasks == 0) return self.reset();
        self.releaseOwned(owner);
        self.releaseSpan(lowered);
    }

    pub fn realloc(self: *Realloc, old_ptr: ?*anyopaque, old_size: usize, alignment: u32, new_size: usize) ?*anyopaque {
        std.debug.assert(alignment != 0);
        const old_bytes: ?[*]u8 = if (old_size == 0) null else @ptrCast(old_ptr);
        // Empty lists and strings still call realloc, but Zig allocators need a positive size.
        // The alignment itself makes a suitably aligned dangling pointer.
        if (new_size == 0) {
            if (old_bytes) |old| self.retire(old);
            return @ptrFromInt(alignment);
        }
        const block_alignment: std.mem.Alignment = .fromByteUnits(alignment);
        self.blocks.ensureUnusedCapacity(self.gpa, 1) catch return null;
        const new_bytes = self.gpa.rawAlloc(new_size, block_alignment, @returnAddress()) orelse return null;
        self.blocks.appendAssumeCapacity(.{ .ptr = new_bytes, .len = new_size, .alignment = block_alignment, .serial = self.next_serial });
        self.next_serial += 1;
        if (old_bytes) |old| {
            const copy_len = @min(old_size, new_size);
            @memcpy(new_bytes[0..copy_len], old[0..copy_len]);
            self.retire(old);
        }
        return @ptrCast(new_bytes);
    }

    pub fn reset(self: *Realloc) void {
        while (self.blocks.pop()) |block| self.gpa.rawFree(block.ptr[0..block.len], block.alignment, @returnAddress());
    }

    /// Give back an import result once it has been copied elsewhere, in any order.
    ///
    /// Without this, a long-running export that keeps listing directories or resolving names holds on to every result until it returns.
    pub fn release(self: *Realloc, result: anytype) void {
        if (startOf(result)) |ptr| self.retire(ptr);
    }

    /// Where a lifted slice's block starts, or null for an empty slice, which has none.
    /// A list lifted in place may be shorter than its allocation, or have elements Zig gives no size, so only the start counts.
    fn startOf(slice: anytype) ?[*]const u8 {
        if (slice.len == 0) return null;
        return @ptrCast(slice.ptr);
    }

    /// Starts a span, for `spanSince`.
    pub fn mark(self: *const Realloc) u64 {
        return self.next_serial;
    }

    /// The blocks allocated since `from` was taken with `mark`.
    pub fn spanSince(self: *const Realloc, from: u64) Span {
        return .{ .from = from, .to = self.next_serial };
    }

    /// Frees the blocks of `span` that are still there.
    pub fn releaseSpan(self: *Realloc, span: Span) void {
        if (span.from == span.to) return;
        // Blocks stay in allocation order, so the ones in the span sit next to each other.
        const items = self.blocks.items;
        var end = items.len;
        while (end > 0 and items[end - 1].serial >= span.to) end -= 1;
        var start = end;
        while (start > 0 and items[start - 1].serial >= span.from) start -= 1;
        for (items[start..end]) |block| self.gpa.rawFree(block.ptr[0..block.len], block.alignment, @returnAddress());
        self.blocks.replaceRangeAssumeCapacity(start, end - start, &.{});
    }

    /// Frees the block starting at `ptr`, if it is one of ours.
    fn retire(self: *Realloc, ptr: [*]const u8) void {
        const i = self.indexBelow(ptr, self.blocks.items.len) orelse return;
        const block = self.blocks.orderedRemove(i);
        self.gpa.rawFree(block.ptr[0..block.len], block.alignment, @returnAddress());
    }

    /// Finds the block starting at `ptr` among the first `end` ones.
    /// The search starts from the newest end, since results are usually released soon after they arrive.
    fn indexBelow(self: *const Realloc, ptr: [*]const u8, end: usize) ?usize {
        var i = end;
        while (i > 0) {
            i -= 1;
            if (self.blocks.items[i].ptr == ptr) return i;
        }
        return null;
    }

    /// Gives back every string and list a lifted value holds, nested ones included.
    pub fn releaseValue(self: *Realloc, value: anytype) void {
        forEachSlice(value, self, retire);
    }

    /// Marks the blocks behind the lifted arguments of a new export task as its own, so that `endTask` frees them.
    /// The host allocates them in order and `forEachSlice` visits them newest first, so each one usually sits right below the previous one.
    pub fn adopt(self: *Realloc, args: anytype) Owner {
        const Claim = struct {
            state: *Realloc,
            owner: Owner,
            /// Where the previous block was found.
            cursor: usize,
            taken: bool = false,

            fn take(claim: *@This(), ptr: [*]const u8) void {
                const state = claim.state;
                const i = state.indexBelow(ptr, claim.cursor) orelse state.indexBelow(ptr, state.blocks.items.len) orelse return;
                state.blocks.items[i].owner = claim.owner;
                claim.cursor = i;
                claim.taken = true;
            }
        };
        var claim: Claim = .{ .state = self, .owner = @fromBackingInt(self.next_owner), .cursor = self.blocks.items.len };
        forEachSlice(args, &claim, Claim.take);
        if (!claim.taken) return .none;
        self.next_owner += 1;
        return claim.owner;
    }

    /// Frees the blocks `adopt` gave to `owner` that are still there.
    fn releaseOwned(self: *Realloc, owner: Owner) void {
        if (owner == .none) return;
        var kept: usize = 0;
        for (self.blocks.items) |block| {
            if (block.owner == owner) {
                self.gpa.rawFree(block.ptr[0..block.len], block.alignment, @returnAddress());
            } else {
                self.blocks.items[kept] = block;
                kept += 1;
            }
        }
        self.blocks.shrinkRetainingCapacity(kept);
    }

    /// Calls `visit` with the start of every non-empty slice in `value`, nested ones first.
    /// The host allocates a list before its contents and fields in order, so walking backwards finds each block near the newest end.
    fn forEachSlice(value: anytype, context: anytype, comptime visit: fn (@TypeOf(context), [*]const u8) void) void {
        switch (@typeInfo(@TypeOf(value))) {
            .pointer => |p| if (p.size == .slice) {
                if (comptime holdsSlices(p.child)) {
                    var i = value.len;
                    while (i > 0) {
                        i -= 1;
                        forEachSlice(value[i], context, visit);
                    }
                }
                if (startOf(value)) |ptr| visit(context, ptr);
            },
            .array => |a| if (comptime holdsSlices(a.child)) {
                var i = value.len;
                while (i > 0) {
                    i -= 1;
                    forEachSlice(value[i], context, visit);
                }
            },
            .optional => if (value) |v| forEachSlice(v, context, visit),
            .@"union" => |u| if (u.tag_type != null) switch (value) {
                inline else => |payload| forEachSlice(payload, context, visit),
            },
            .@"struct" => |info| {
                comptime var i = info.field_names.len;
                inline while (i > 0) {
                    i -= 1;
                    forEachSlice(@field(value, info.field_names[i]), context, visit);
                }
            },
            else => {},
        }
    }

    fn holdsSlices(comptime T: type) bool {
        return switch (@typeInfo(T)) {
            .pointer => |p| p.size == .slice,
            inline .array, .optional => |info| holdsSlices(info.child),
            inline .@"union", .@"struct" => |info| for (info.field_types) |F| {
                if (holdsSlices(F)) break true;
            } else false,
            else => false,
        };
    }
};

/// The allocator the bindings and the convenience modules use when nobody passed them one.
/// It is `wit_allocator` when the root source file declares one, and `std.heap.wasm_allocator` otherwise.
/// The host calls `cabi_realloc` before any export runs, so the choice has to be known at compile time.
pub const allocator: std.mem.Allocator = if (@hasDecl(root, "wit_allocator"))
    root.wit_allocator
else if (is_wasm)
    std.heap.wasm_allocator
else
    std.heap.page_allocator;

/// The memory behind the generated `cabi_realloc` export: lifted export parameters and every import result.
pub var realloc_state: Realloc = .init(allocator);

fn testAlloc(state: *Realloc, comptime T: type, n: usize) []T {
    const ptr: [*]T = @ptrCast(@alignCast(state.realloc(null, 0, @alignOf(T), n * @sizeOf(T)).?));
    return ptr[0..n];
}

fn testDupe(state: *Realloc, text: []const u8) []const u8 {
    const copy = testAlloc(state, u8, text.len);
    @memcpy(copy, text);
    return copy;
}

test "releaseValue hands back a lifted result and everything in it" {
    var state: Realloc = .init(std.testing.allocator);
    defer state.deinit();
    const Entry = struct { name: []const u8, tags: [2][]const u8 };
    const list = testAlloc(&state, Entry, 2);
    for (list, [_][]const u8{ "a", "bc" }) |*e, name| e.* = .{ .name = testDupe(&state, name), .tags = .{ testDupe(&state, "x"), testDupe(&state, "yz") } };
    const result: union(enum) { ok: []const Entry, err: ?[]const u8 } = .{ .ok = list };
    state.releaseValue(result);
    try std.testing.expectEqual(0, state.blocks.items.len);
}

test "release frees a list lifted in place, whatever its elements became" {
    var state: Realloc = .init(std.testing.allocator);
    defer state.deinit();
    const narrowed = testAlloc(&state, u64, 4);
    state.release(@as([*]u32, @ptrCast(narrowed.ptr))[0..4]);
    const Unit = union(enum) { only };
    const sizeless = testAlloc(&state, u8, 3);
    state.release(@as([*]const Unit, @ptrCast(sizeless.ptr))[0..3]);
    try std.testing.expectEqual(0, state.blocks.items.len);
}

test "results released in a rolling order don't pile up" {
    var state: Realloc = .init(std.testing.allocator);
    defer state.deinit();
    var held = testAlloc(&state, u64, 1);
    for (0..100) |_| {
        const next = testAlloc(&state, u8, 3);
        state.release(held);
        held = testAlloc(&state, u64, 1);
        state.release(next);
    }
    try std.testing.expectEqual(1, state.blocks.items.len);
}

test "releaseSpan frees what was allocated in between, and only that" {
    var state: Realloc = .init(std.testing.allocator);
    defer state.deinit();
    const before = testAlloc(&state, u8, 1);
    const from = state.mark();
    _ = testAlloc(&state, u64, 2);
    state.release(testAlloc(&state, u8, 3));
    _ = testAlloc(&state, u32, 1);
    const span = state.spanSince(from);
    const after = testAlloc(&state, u8, 1);
    state.releaseSpan(span);
    state.releaseSpan(span);
    const blocks = state.blocks.items;
    try std.testing.expect(blocks.len == 2 and blocks[0].ptr == before.ptr and blocks[1].ptr == after.ptr);
}

test "endTask frees a task's arguments, and everything once the last task ends" {
    var state: Realloc = .init(std.testing.allocator);
    defer state.deinit();
    state.enterTask();
    state.enterTask();
    const other = testDupe(&state, "someone else's");
    const name = testDupe(&state, "name");
    const list = testAlloc(&state, []const u8, 1);
    list[0] = testDupe(&state, "item");
    // Out of allocation order on purpose.
    const owner = state.adopt(.{ @as([]const []const u8, list), name, @as(u32, 7) });
    try std.testing.expect(owner != .none);
    try std.testing.expectEqual(.none, state.adopt(.{@as(u32, 7)}));
    const lowering = state.mark();
    _ = testDupe(&state, "result copy");
    state.endTask(owner, state.spanSince(lowering));
    const blocks = state.blocks.items;
    try std.testing.expect(blocks.len == 1 and blocks[0].ptr == other.ptr);
    state.endTask(.none, .{});
    try std.testing.expectEqual(0, state.blocks.items.len);
}

test "realloc hands back the block it replaces" {
    var state: Realloc = .init(std.testing.allocator);
    defer state.deinit();
    const first = state.realloc(null, 0, 8, 16).?;
    const grown = state.realloc(first, 16, 8, 32).?;
    try std.testing.expectEqual(1, state.blocks.items.len);
    _ = state.realloc(grown, 32, 8, 0);
    try std.testing.expectEqual(0, state.blocks.items.len);
}

test "a failed realloc leaves the old block alone" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 2 });
    var state: Realloc = .init(failing.allocator());
    defer state.deinit();
    const old = state.realloc(null, 0, 1, 16).?;
    try std.testing.expect(state.realloc(old, 16, 1, 32) == null);
    const blocks = state.blocks.items;
    try std.testing.expect(blocks.len == 1 and blocks[0].ptr == @as([*]u8, @ptrCast(old)));
}

test "canonical realloc accepts zero-size allocations and shrinking to zero" {
    var state: Realloc = .init(std.testing.allocator);
    defer state.deinit();
    for ([_]u32{ 1, 2, 4, 8 }) |alignment| {
        const empty = state.realloc(null, 0, alignment, 0).?;
        try std.testing.expectEqual(0, @intFromPtr(empty) % alignment);
        const allocated = state.realloc(null, 0, alignment, 32).?;
        const shrunk = state.realloc(allocated, 32, alignment, 0).?;
        try std.testing.expectEqual(0, @intFromPtr(shrunk) % alignment);
    }
}

/// Canonical built-ins that wit-component provides in the `$root` module.
/// Native builds, such as the unit tests, get stubs instead.
pub const root_async = if (is_wasm) struct {
    pub extern "$root" fn @"[waitable-set-new]"() callconv(.c) u32;
    pub extern "$root" fn @"[waitable-set-wait]"(set: u32, ptr: u32) callconv(.c) u32;
    pub extern "$root" fn @"[waitable-set-poll]"(set: u32, ptr: u32) callconv(.c) u32;
    pub extern "$root" fn @"[waitable-set-drop]"(set: u32) callconv(.c) void;
    pub extern "$root" fn @"[waitable-join]"(waitable: u32, set: u32) callconv(.c) void;
    pub extern "$root" fn @"[backpressure-inc]"() callconv(.c) void;
    pub extern "$root" fn @"[backpressure-dec]"() callconv(.c) void;
    pub extern "$root" fn @"[thread-yield]"() callconv(.c) u32;
    pub extern "$root" fn @"[subtask-drop]"(subtask: u32) callconv(.c) void;
    pub extern "$root" fn @"[subtask-cancel]"(subtask: u32) callconv(.c) u32;
    pub extern "$root" fn @"[context-get-0]"() callconv(.c) u32;
    pub extern "$root" fn @"[context-set-0]"(value: u32) callconv(.c) void;
    pub extern "$root" fn @"[error-context-new-utf8]"(ptr: u32, len: u32) callconv(.c) u32;
    pub extern "$root" fn @"[error-context-debug-message-utf8]"(handle: u32, out_ptr: u32) callconv(.c) void;
    pub extern "$root" fn @"[error-context-drop]"(handle: u32) callconv(.c) void;
    pub extern "[export]$root" fn @"[task-cancel]"() callconv(.c) void;
} else struct {
    pub fn @"[waitable-set-new]"() callconv(.c) u32 {
        unreachable;
    }
    pub fn @"[waitable-set-wait]"(_: u32, _: u32) callconv(.c) u32 {
        unreachable;
    }
    pub fn @"[waitable-set-poll]"(_: u32, _: u32) callconv(.c) u32 {
        unreachable;
    }
    pub fn @"[waitable-set-drop]"(_: u32) callconv(.c) void {
        unreachable;
    }
    pub fn @"[waitable-join]"(_: u32, _: u32) callconv(.c) void {
        unreachable;
    }
    pub fn @"[backpressure-inc]"() callconv(.c) void {
        unreachable;
    }
    pub fn @"[backpressure-dec]"() callconv(.c) void {
        unreachable;
    }
    pub fn @"[thread-yield]"() callconv(.c) u32 {
        unreachable;
    }
    pub fn @"[subtask-drop]"(_: u32) callconv(.c) void {
        unreachable;
    }
    pub fn @"[subtask-cancel]"(_: u32) callconv(.c) u32 {
        unreachable;
    }
    pub fn @"[context-get-0]"() callconv(.c) u32 {
        unreachable;
    }
    pub fn @"[context-set-0]"(_: u32) callconv(.c) void {
        unreachable;
    }
    pub fn @"[error-context-new-utf8]"(_: u32, _: u32) callconv(.c) u32 {
        unreachable;
    }
    pub fn @"[error-context-debug-message-utf8]"(_: u32, _: u32) callconv(.c) void {
        unreachable;
    }
    pub fn @"[error-context-drop]"(_: u32) callconv(.c) void {
        unreachable;
    }
    pub fn @"[task-cancel]"() callconv(.c) void {
        unreachable;
    }
};

/// Canonical built-ins that callers only reach through the wrappers below.
/// The threading ones must stay out of guests that never spawn threads, since a runtime without the threading gate rejects any component importing them.
const root_extra = if (is_wasm) struct {
    extern "$root" fn @"[thread-index]"() callconv(.c) u32;
    extern "$root" fn @"[thread-new-indirect-v0]"(function_index: u32, context: u32) callconv(.c) u32;
    extern "$root" fn @"[thread-resume-later]"(thread: u32) callconv(.c) void;
    extern "$root" fn @"[thread-suspend]"() callconv(.c) u32;
    extern "$root" fn @"[context-get-1]"() callconv(.c) u32;
    extern "$root" fn @"[context-set-1]"(value: u32) callconv(.c) void;
} else struct {
    fn @"[thread-index]"() callconv(.c) u32 {
        unreachable;
    }
    fn @"[thread-new-indirect-v0]"(_: u32, _: u32) callconv(.c) u32 {
        unreachable;
    }
    fn @"[thread-resume-later]"(_: u32) callconv(.c) void {
        unreachable;
    }
    fn @"[thread-suspend]"() callconv(.c) u32 {
        unreachable;
    }
    fn @"[context-get-1]"() callconv(.c) u32 {
        unreachable;
    }
    fn @"[context-set-1]"(_: u32) callconv(.c) void {
        unreachable;
    }
};

/// Reads `__stack_pointer`, the global where LLVM-compiled code keeps its shadow stack pointer.
pub inline fn stackPointer() usize {
    if (comptime !is_wasm) return 0;
    return asm volatile (
        \\ .globaltype __stack_pointer, i32
        \\ global.get __stack_pointer
        \\ local.set %[sp]
        : [sp] "=r" (-> usize),
    );
}

pub inline fn setStackPointer(sp: usize) void {
    if (comptime !is_wasm) return;
    asm volatile (
        \\ .globaltype __stack_pointer, i32
        \\ local.get %[sp]
        \\ global.set __stack_pointer
        :
        : [sp] "r" (sp),
    );
}

/// Where the shadow stack pointer should be for code the runtime enters while every thread is parked.
///
/// The whole module shares one stack pointer global, but each cooperative thread has its own stack.
/// Exports, callbacks and `cabi_realloc` start from whatever the global holds, so a thread about to park must not leave its own value there, or an export that blocks would end up sharing that thread's stack.
const stacks = struct {
    /// True while a thread created by `Thread.spawn` runs.
    /// Every switch point clears it, so code entered by the runtime reads false.
    var spawned: bool = false;
    /// Lowest frame of the export parked on the main stack, or 0 if none is, in which case entered code starts at the top of the main stack.
    ///
    /// One value is enough because at most one export can be parked there.
    /// Every async export is lifted with a callback, and the runtime lets no other such call into the instance until the one holding it returns to its callback loop, which leaves the main stack empty.
    /// A sync export can still come in, but it can't block, so it is gone before anything resumes.
    var entry_sp: usize = 0;

    extern const __stack_high: u8;

    fn entry() usize {
        return if (entry_sp != 0) entry_sp else @intFromPtr(&__stack_high);
    }
};

fn CallResult(comptime F: type) type {
    const info = switch (@typeInfo(F)) {
        .pointer => |p| @typeInfo(p.child).@"fn",
        .@"fn" => |f| f,
        else => @compileError("abi.call expects a function or function pointer, got " ++ @typeName(F)),
    };
    return info.return_type.?;
}

/// Call an import or a canonical built-in that may switch to another cooperative thread before it returns.
///
/// During the call, the stack pointer global is moved to where code the runtime enters can't overwrite a parked thread's frames, and it is restored when the call returns.
/// Generated bindings route every blocking call through here.
/// Without threads it costs a few loads and stores and changes nothing.
pub inline fn call(func: anytype, args: anytype) CallResult(@TypeOf(func)) {
    if (comptime !is_wasm) return @call(.auto, func, args);
    const sp = stackPointer();
    const spawned = stacks.spawned;
    const entry_sp = stacks.entry_sp;
    if (spawned) {
        stacks.spawned = false;
        setStackPointer(stacks.entry());
    } else {
        stacks.entry_sp = sp;
    }
    defer {
        setStackPointer(sp);
        if (spawned) stacks.spawned = true else stacks.entry_sp = entry_sp;
    }
    return @call(.auto, func, args);
}

/// A cooperative thread of this component instance, identified by its index in the runtime's thread table.
///
/// Threads only switch at explicit points: the built-ins below, waitable-set waits, synchronous stream and future copies, and import calls.
/// There is no preemption, so plain loads and stores are enough to share state between threads.
///
/// A component that spawns threads must export its function table (`export_table = true` on the module, `--export-table` on the CLI).
/// The runtime must also enable the threading gate that WASI 0.3.3 adopts, e.g. wasmtime's `-W component-model-threading`.
pub const Thread = enum(u32) {
    _,

    /// What a new thread runs, which must stay alive until `func` returns.
    /// The usual pattern is to embed it in a larger struct and get that back with `@fieldParentPtr` inside `func`.
    pub const Start = extern struct {
        /// One past the highest byte of the thread's own stack, 16-byte aligned.
        /// The memory must stay allocated until the thread has exited, and only then can another thread free it.
        stack_top: usize,
        func: *const fn (start: *Start) callconv(.c) void,
    };

    pub fn current() Thread {
        return @fromBackingInt(root_extra.@"[thread-index]"());
    }

    /// The `Start` the calling thread was spawned with, or null on the implicit thread of an export call.
    pub fn currentStart() ?*Start {
        const value = root_extra.@"[context-get-1]"();
        if (value == implicit_mark) return null;
        return @ptrFromInt(value);
    }

    /// The implicit thread of an export call has no `Start`, so its context slot can hold one bit of state instead.
    /// Every new thread starts with the slot cleared, so the bit never outlives its thread.
    pub fn implicitMark() bool {
        return root_extra.@"[context-get-1]"() == implicit_mark;
    }

    pub fn setImplicitMark(on: bool) void {
        std.debug.assert(currentStart() == null);
        root_extra.@"[context-set-1]"(if (on) implicit_mark else 0);
    }

    /// Never a `Start` pointer, which is aligned.
    const implicit_mark = 1;

    /// Create a thread that runs `start.func(start)` on its own stack.
    /// It starts suspended, so hand it to `resumeLater`.
    /// Returns null when the runtime declines to create a thread, which it may do at any time.
    pub fn spawn(start: *Start) ?Thread {
        const entry = trampoline.__zwc_thread_entry;
        const index = root_extra.@"[thread-new-indirect-v0]"(@intCast(@intFromPtr(&entry)), @intCast(@intFromPtr(start)));
        if (index == std.math.maxInt(u32)) return null;
        return @fromBackingInt(index);
    }

    /// Mark a suspended thread ready so the runtime resumes it later.
    /// Traps if `t` is not suspended, which includes the caller itself and a thread blocked in a waitable-set wait.
    pub fn resumeLater(t: Thread) void {
        root_extra.@"[thread-resume-later]"(@backingInt(t));
    }
};

/// The thread entry point handed to `thread.new-indirect`.
///
/// It is written in assembly because a Zig function may push a frame on the shadow stack before its first statement runs (Debug builds always do), and at that point the stack pointer still belongs to someone else.
/// It switches to the `Start`'s stack, runs the thread, and leaves the global where code entered by the runtime expects it.
const trampoline = struct {
    comptime {
        if (builtin.cpu.arch != .wasm32) @compileError("cooperative threads need wasm32");
        @export(&threadMain, .{ .name = "__zwc_thread_main", .visibility = .hidden });
        asm (
            \\ .globaltype __stack_pointer, i32
            \\ .functype __zwc_thread_main (i32) -> (i32)
            \\ .globl __zwc_thread_entry
            \\ .hidden __zwc_thread_entry
            \\ .type __zwc_thread_entry,@function
            \\ __zwc_thread_entry:
            \\ .functype __zwc_thread_entry (i32) -> ()
            \\ local.get 0
            \\ i32.load 0
            \\ global.set __stack_pointer
            \\ local.get 0
            \\ call __zwc_thread_main
            \\ global.set __stack_pointer
            \\ end_function
        );
    }

    extern fn __zwc_thread_entry(context: u32) callconv(.c) void;

    fn threadMain(context: u32) callconv(.c) usize {
        const start: *Thread.Start = @ptrFromInt(context);
        root_extra.@"[context-set-1]"(context);
        stacks.spawned = true;
        start.func(start);
        stacks.spawned = false;
        return stacks.entry();
    }
};

/// Suspend the calling thread until another thread resumes it with `Thread.resumeLater`.
pub fn suspendThread() void {
    _ = call(root_extra.@"[thread-suspend]", .{});
}

/// One cleanup step for an eager async export, run after it has called `task.return`.
///
/// An export that returns a stream or a future writes into the writable end before `task.return`, but the host can only read once the task yields back to the runtime.
/// The writable end can't be dropped while that write is pending either, since wasmtime refuses to drop a busy stream.
/// So the export calls `schedule` before returning, the generated `[async-lift]` yields or waits instead of exiting, and the `[callback]` runs the cleanup, which usually drops the writable end.
///
/// Concurrent tasks each get their own slot, found again through the task-local `[context-get-0]` register, so per-task state has to travel through `ctx` rather than globals.
/// A task producing two streams chains both cleanups into one closure.
pub const async_cleanup = struct {
    pub const Fn = *const fn (ctx: ?*anyopaque) void;

    pub const Pending = struct {
        /// The waitable set to wait on before running `cleanup`, or 0 to yield once and run it anyway.
        set: u32,
        cleanup: Fn,
        /// Per-task state handed back to `cleanup`.
        ctx: ?*anyopaque,
        /// The task's arguments, freed when it ends.
        owner: Realloc.Owner = .none,
    };

    /// How many tasks can have a cleanup pending at once.
    pub const MAX_PENDING = 16;
    var slots: [MAX_PENDING]?Pending = @splat(null);

    /// Schedules a cleanup for the current task.
    /// It shares `[context-set-0]` with `StateSlots`, so a state-machine export can't use it.
    pub fn schedule(set: u32, cleanup: Fn, ctx: ?*anyopaque) void {
        std.debug.assert(root_async.@"[context-get-0]"() == 0);
        for (&slots, 0..) |*s, i| if (s.* == null) {
            s.* = .{ .set = set, .cleanup = cleanup, .ctx = ctx };
            root_async.@"[context-set-0]"(@intCast(i + 1));
            return;
        };
        @panic("async_cleanup: too many concurrent producers (>16)");
    }

    /// The callback code for the current task: EXIT when nothing is scheduled, YIELD when the cleanup has no set to wait on, and WAIT on that set otherwise.
    pub fn lift_outcome() i32 {
        const idx = root_async.@"[context-get-0]"();
        if (idx == 0) return 0;
        const p = slots[idx - 1] orelse return 0;
        if (p.set == 0) return 1;
        return @as(i32, @intCast(2 | (p.set << 4)));
    }

    /// The arguments of the task whose cleanup is pending, for the generated `[callback]` to read before `run`.
    pub fn owner() Realloc.Owner {
        const idx = root_async.@"[context-get-0]"();
        if (idx == 0) return .none;
        const p = slots[idx - 1] orelse return .none;
        return p.owner;
    }

    /// Closes the generated `[async-lift]` and `[callback]` of an eager export.
    /// The task ends unless a cleanup is still pending, which then keeps `task_owner` until it runs.
    pub fn finishTask(task_owner: Realloc.Owner) i32 {
        const outcome = lift_outcome();
        if (outcome == 0) {
            realloc_state.endTask(task_owner, .{});
        } else {
            slots[root_async.@"[context-get-0]"() - 1].?.owner = task_owner;
        }
        return outcome;
    }

    /// Runs the current task's pending cleanup, if there is one, and frees its slot.
    pub fn run() bool {
        const idx = root_async.@"[context-get-0]"();
        if (idx == 0) return false;
        const p = slots[idx - 1] orelse return false;
        slots[idx - 1] = null;
        root_async.@"[context-set-0]"(0);
        p.cleanup(p.ctx);
        return true;
    }
};

/// What a state-machine async export does next.
///
/// An async export is either a plain function, which runs to completion, or a struct like this one:
///
///     pub const greet = struct {
///         pub const State = struct { ... };
///
///         pub fn start(state: *State, taskReturn: anytype, name: []const u8) abi.Step {
///             const ends = greet_stream.new();
///             _ = greet_stream.writeAsync(ends.writable, "...");
///             taskReturn(ends.readable);
///             state.* = .{ .wait_set = abi.WaitableSet.init(), .writable = ends.writable };
///             state.wait_set.join(@intFromEnum(ends.writable));
///             return .{ .wait = state.wait_set.handle };
///         }
///
///         pub fn step(state: *State, event: abi.Event, p1: u32, p2: u32) abi.Step {
///             _ = .{ event, p1, p2 };
///             abi.WaitableSet.leave(@intFromEnum(state.writable));
///             greet_stream.dropWritable(state.writable);
///             state.wait_set.deinit();
///             return .exit;
///         }
///     };
///
/// `[async-lift]` calls `start` once with a fresh state, a typed `taskReturn` function, and the lifted parameters.
/// The `[callback]` calls `step` each time the runtime comes back, with `.none` after a `.yield` and the event itself after a `.wait`.
///
/// `.exit` ends the task and frees its state, `.yield` lets other work run first, and `.wait` waits for an event in the set.
/// `taskReturn` can be called at any point, and stream and future producers call it before the writable end has drained so the host can start reading.
pub const Step = union(enum) {
    exit,
    yield,
    wait: u32,
};

/// The states of the running tasks of a state-machine async export.
/// Each task keeps the 1-based index of its slot in `[context-set-0]`, which is how the `[callback]` finds it again.
/// `async_cleanup` uses the same register, so a state-machine export can't schedule cleanups.
pub fn StateSlots(comptime State: type) type {
    return struct {
        pub const MAX = 16;

        pub var slots: [MAX]State = undefined;
        pub var occupied: [MAX]bool = @splat(false);
        var owners: [MAX]Realloc.Owner = @splat(.none);

        /// Takes a slot for the current task, whose arguments `owner` holds.
        pub fn alloc(owner: Realloc.Owner) *State {
            std.debug.assert(root_async.@"[context-get-0]"() == 0);
            for (&occupied, 0..) |*o, i| if (!o.*) {
                o.* = true;
                owners[i] = owner;
                root_async.@"[context-set-0]"(@intCast(i + 1));
                return &slots[i];
            };
            @panic("abi.StateSlots: too many concurrent state-machine tasks (>16)");
        }

        pub fn current() *State {
            const idx = root_async.@"[context-get-0]"();
            std.debug.assert(idx != 0 and idx <= MAX);
            return &slots[idx - 1];
        }

        /// Frees the current task's slot and ends the task.
        pub fn free() void {
            const idx = root_async.@"[context-get-0]"();
            std.debug.assert(idx != 0 and idx <= MAX);
            occupied[idx - 1] = false;
            root_async.@"[context-set-0]"(0);
            realloc_state.endTask(owners[idx - 1], .{});
        }
    };
}

/// A waitable set: a host-owned multiplex over multiple stream/future/subtask
/// events that the guest can block on (`wait`) or peek (`poll`).
pub const WaitableSet = struct {
    handle: u32,

    pub fn init() WaitableSet {
        return .{ .handle = root_async.@"[waitable-set-new]"() };
    }

    pub fn deinit(self: WaitableSet) void {
        root_async.@"[waitable-set-drop]"(self.handle);
    }

    pub fn join(self: WaitableSet, waitable: u32) void {
        root_async.@"[waitable-join]"(waitable, self.handle);
    }

    pub fn leave(waitable: u32) void {
        root_async.@"[waitable-join]"(waitable, 0);
    }

    pub const Notification = struct {
        code: Event,
        p1: u32,
        p2: u32,
    };

    pub fn wait(self: WaitableSet) Notification {
        var payload: [2]u32 = undefined;
        const raw = call(root_async.@"[waitable-set-wait]", .{ self.handle, @as(u32, @intCast(@intFromPtr(&payload))) });
        const code: Event = @fromBackingInt(@intCast(raw));
        return .{ .code = code, .p1 = payload[0], .p2 = payload[1] };
    }

    pub fn poll(self: WaitableSet) Notification {
        var payload: [2]u32 = undefined;
        const code: Event = @fromBackingInt(@intCast(root_async.@"[waitable-set-poll]"(self.handle, @intCast(@intFromPtr(&payload)))));
        return .{ .code = code, .p1 = payload[0], .p2 = payload[1] };
    }
};

/// Let the runtime run any other ready thread before resuming this one.
/// Returns `false` if the task was cancelled.
/// Current runtimes always return `true`, since that result code is on its way out of the ABI.
pub fn threadYield() bool {
    return call(root_async.@"[thread-yield]", .{}) == 0;
}

/// The address to pass for a slice's contents.
/// An empty slice may point anywhere, even past the end of memory as a zero-length allocation does, but the canonical ABI still checks its bounds and alignment.
/// Address 0 passes both for any element type.
pub fn sliceAddress(slice: anytype) usize {
    if (slice.len == 0) return 0;
    return @intFromPtr(slice.ptr);
}

/// Block until an async-lowered call is done, then drop its subtask.
/// `started` is what the `[async-lower]` import returned.
/// Once this reports `.returned`, the results are in the call's return area; a cancelled call leaves them unwritten.
pub fn awaitSubtask(started: SubtaskResult) Status {
    if (started.status == .returned) return .returned;
    const set = spare_sets.take();
    defer spare_sets.give(set);
    set.join(started.subtask);
    const status = while (true) {
        if (subtaskEnded(set.wait(), started.subtask)) |st| break st;
    };
    dropSubtask(started.subtask);
    return status;
}

/// Waitable sets that `awaitSubtask` is done with, kept for the next blocking call.
/// Threads waiting at the same time each take their own.
const spare_sets = struct {
    var handles: [8]u32 = undefined;
    var len: usize = 0;

    fn take() WaitableSet {
        if (len == 0) return .init();
        len -= 1;
        return .{ .handle = handles[len] };
    }

    fn give(set: WaitableSet) void {
        if (len == handles.len) return set.deinit();
        handles[len] = set.handle;
        len += 1;
    }
};

/// The final status if `ev` says that `subtask` is over, or null for any other event.
pub fn subtaskEnded(ev: WaitableSet.Notification, subtask: u32) ?Status {
    if (ev.code != .subtask or ev.p1 != subtask) return null;
    const status: Status = @fromBackingInt(@intCast(ev.p2));
    return if (status.isTerminal()) status else null;
}

/// Cancels a subtask and waits, on this thread only, until it's over.
/// Returns its final status, which can still be `.returned` if it finished first.
/// The subtask leaves its waitable set, since a blocking cancel traps otherwise.
pub fn cancelSubtask(subtask: u32) Status {
    WaitableSet.leave(subtask);
    return @fromBackingInt(@intCast(call(root_async.@"[subtask-cancel]", .{subtask})));
}

/// Releases a subtask that has returned or was canceled, once you no longer need its status.
pub fn dropSubtask(subtask: u32) void {
    root_async.@"[subtask-drop]"(subtask);
}

/// Deterministic canonical-ABI trap (spec `trap()`) that survives all
/// release modes; used for invalid discriminants, enum values, and
/// char code points.
pub fn trap() noreturn {
    @trap();
}

/// Validate-and-lift a `char` per the spec's `convert_i32_to_char`:
/// traps on surrogates and code points past the Unicode range.
pub fn liftChar(v: u32) u21 {
    if (v >= 0x110000 or (v >= 0xD800 and v < 0xE000)) trap();
    return @intCast(v);
}

/// Validate-and-lift an enum discriminant, trapping out-of-range
/// values instead of invoking undefined behavior.
pub fn liftEnum(comptime E: type, v: u32) E {
    if (v >= @typeInfo(E).@"enum".field_names.len) trap();
    return @fromBackingInt(@intCast(v));
}

/// The most elements one stream copy can move: the canonical ABI traps on anything longer.
/// The generated stream helpers cut longer copies down to this and report the shorter progress.
pub const max_copy_len: u32 = (1 << 28) - 1;

pub const StreamCopyError = error{
    StreamClosed,
    StreamFailed,
};

/// Write every element of `data` to a stream's writable end using the
/// blocking canon built-in, suspending the task until the reader has
/// accepted it all. `ns` is a generated per-function intrinsics
/// namespace (`bindings.<iface>.intrinsics_<fn>.stream<i>`).
pub fn streamWriteAll(comptime ns: type, writable: Stream, data: []const ns.T) StreamCopyError!void {
    var off: usize = 0;
    while (off < data.len) {
        switch (ns.write(writable, data[off..])) {
            .blocked => return error.StreamFailed,
            .done => |d| {
                off += d.progress;
                switch (d.result) {
                    .completed => if (d.progress == 0) return error.StreamFailed,
                    .dropped => return error.StreamClosed,
                    else => return error.StreamFailed,
                }
            },
        }
    }
}

pub const DrainResult = struct {
    data: []u8,
    /// True when the writer dropped its end, after which reading the stream again traps.
    /// False when `max_bytes` stopped the drain first.
    eof: bool,
};

/// Read bytes from a `stream<u8>` readable end until the writer drops
/// its end (or `max_bytes` is reached), reporting which of the two
/// ended the drain. Reads land directly in the list's unused capacity,
/// so the per-call read size grows with it. Caller owns `data`.
pub fn streamDrainBytesEof(comptime ns: type, gpa: std.mem.Allocator, readable: Stream, max_bytes: usize) (StreamCopyError || std.mem.Allocator.Error)!DrainResult {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    while (out.items.len < max_bytes) {
        try out.ensureUnusedCapacity(gpa, 4096);
        const dst = out.unusedCapacitySlice();
        const want = @min(dst.len, max_bytes - out.items.len);
        switch (ns.read(readable, dst[0..want])) {
            .blocked => return error.StreamFailed,
            .done => |d| {
                out.items.len += d.progress;
                switch (d.result) {
                    .completed => {},
                    .dropped => return .{ .data = try out.toOwnedSlice(gpa), .eof = true },
                    else => return error.StreamFailed,
                }
            },
        }
    }
    return .{ .data = try out.toOwnedSlice(gpa), .eof = false };
}

/// `streamDrainBytesEof` for callers that don't reuse the stream end
/// and so don't care which condition ended the drain.
pub fn streamDrainBytes(comptime ns: type, gpa: std.mem.Allocator, readable: Stream, max_bytes: usize) (StreamCopyError || std.mem.Allocator.Error)![]u8 {
    return (try streamDrainBytesEof(ns, gpa, readable, max_bytes)).data;
}

/// A pending write of the one value of a future.
///
/// A writable future end can only be dropped once its value was delivered or the reader dropped its end, and `cancel-write` traps unless a write is in flight, so cancelling and then dropping is never an option.
/// `start` begins an async write from a buffer inside this struct, and `finish` waits until the reader takes the value or goes away, then drops the writable end.
///
/// The write points into the struct, so don't move it between `start` and `finish`.
pub fn FutureDelivery(comptime ns: type) type {
    const has_payload = @hasDecl(ns, "elem_size");
    return struct {
        writable: Future,
        pending: bool,
        disposed: bool,
        buf: Buf align(buf_align),

        const Buf = if (has_payload) [ns.elem_size]u8 else [0]u8;
        const buf_align = if (has_payload) ns.elem_align else 1;

        pub fn start(self: *@This(), writable: Future, value: ns.T) void {
            self.writable = writable;
            self.disposed = false;
            if (comptime has_payload) ns.lower(value, @intFromPtr(&self.buf));
            self.pending = switch (ns.writeRawAsync(writable, @intFromPtr(&self.buf))) {
                .blocked => true,
                .done => false,
            };
        }

        /// Like `abandon` and `reap`, it does nothing once one of them has run, so an `errdefer` can call it too.
        pub fn finish(self: *@This()) void {
            if (self.disposed) return;
            self.disposed = true;
            if (self.pending) {
                const set = WaitableSet.init();
                defer set.deinit();
                set.join(@backingInt(self.writable));
                while (true) {
                    const n = set.wait();
                    if (n.code == .future_write and n.p1 == @backingInt(self.writable)) break;
                }
                WaitableSet.leave(@backingInt(self.writable));
                self.pending = false;
            }
            ns.dropWritable(self.writable);
        }

        /// Gives up without blocking, for error paths where the reader may never show up.
        /// A pending write is cancelled, and if the cancel wins, dropping the end would trap, so the handle is leaked instead.
        pub fn abandon(self: *@This()) void {
            if (self.disposed) return;
            self.disposed = true;
            if (self.pending) {
                self.pending = false;
                switch (ns.cancelWrite(self.writable)) {
                    .blocked => unreachable,
                    .done => |d| switch (d.result) {
                        .completed, .dropped => {},
                        else => return,
                    },
                }
            }
            ns.dropWritable(self.writable);
        }

        /// Drops the end once something else has already received the write's completion event, typically the `[callback]` of a producer that joined the end to its waitable set.
        pub fn reap(self: *@This()) void {
            if (self.disposed) return;
            self.disposed = true;
            if (self.pending) {
                self.pending = false;
                WaitableSet.leave(@backingInt(self.writable));
            }
            ns.dropWritable(self.writable);
        }
    };
}

/// Block until the future resolves and return its payload lifted from
/// the canonical element layout, or null if the writable end was
/// dropped without a value.
pub fn futureAwait(comptime ns: type, handle: Future) ?ns.T {
    const has_payload = @hasDecl(ns, "elem_size");
    const buf_size = if (has_payload) ns.elem_size else 0;
    const buf_align = if (has_payload) ns.elem_align else 1;
    var buf: [buf_size]u8 align(buf_align) = undefined;
    switch (ns.readRaw(handle, @intFromPtr(&buf))) {
        .blocked => return null,
        .done => |d| {
            if (d.result != .completed) return null;
            return if (has_payload) ns.lift(@intFromPtr(&buf)) else {};
        },
    }
}

test "futureAwait supports futures without a payload" {
    const ns = struct {
        pub const T = void;
        pub var outcome: CopyOutcome = .{ .done = .{ .result = .completed, .progress = 0 } };

        pub fn readRaw(_: Future, _: usize) CopyOutcome {
            return outcome;
        }
    };
    try std.testing.expect(futureAwait(ns, @fromBackingInt(@intCast(1))) != null);
    ns.outcome = .{ .done = .{ .result = .cancelled, .progress = 0 } };
    try std.testing.expect(futureAwait(ns, @fromBackingInt(@intCast(1))) == null);
}

/// An `error-context` handle created by this component, e.g. to attach
/// a message to a failed stream or future.
pub const ErrorContextValue = struct {
    handle: u32,

    pub fn new(msg: []const u8) ErrorContextValue {
        return .{ .handle = root_async.@"[error-context-new-utf8]"(@intCast(sliceAddress(msg)), @intCast(msg.len)) };
    }

    pub fn drop(self: ErrorContextValue) void {
        root_async.@"[error-context-drop]"(self.handle);
    }
};

test {
    std.testing.refAllDecls(@This());
}
