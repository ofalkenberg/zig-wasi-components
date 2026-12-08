//! A `std.Io` implementation for WASI 0.3 components.
//!
//! Application code uses the standard library as usual: `std.Io.File`, `std.Io.Dir`, `io.sleep`, `io.async`, `io.concurrent`, `std.Io.Group`, `std.Io.Select`, `std.Io.Mutex`, `std.Io.Queue` and friends.
//! This file maps them onto the component model and the WASI 0.3 interfaces of a world's generated bindings.
//!
//! Concurrency comes from the cooperative threads that WASI 0.3.3 adopts.
//! Every task started with `async`, `concurrent` or a group runs on its own component-model thread with its own shadow stack.
//! If the runtime can't create one, `concurrent` fails and `async` runs the function right away, as std allows.
//! Threads only switch when they block, so the scheduler needs no atomics or locks.
//!
//! A blocked thread parks in one of two ways.
//! Waiting on another thread (a futex or an await) uses `thread.suspend`, and `thread.resume-later` wakes it up.
//! Waiting on I/O or a timer uses a waitable set that also holds a doorbell: a `stream<u8>` with a one-byte read pending, so another thread can interrupt the wait by writing a byte.
//! That is how cancellation reaches a task blocked in a read or a sleep.
//!
//! Build the guest for `wasm32-wasi` (std's `File.Handle` is `void` on freestanding), export its function table, and run it with component-model threading enabled, such as wasmtime's `-W component-model-threading`.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const common = @import("wasi_common.zig");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const StdIo = std.Io;
const File = StdIo.File;
const Dir = StdIo.Dir;
const Cancelable = StdIo.Cancelable;
const assert = std.debug.assert;

/// `std.Io` backed by the WASI 0.3 imports of the bindings `b`.
pub fn Io(comptime b: type) type {
    if (builtin.os.tag != .wasi) @compileError("wasi3.Io needs a wasm32-wasi guest: std.Io.File handles are void on other wasm targets");

    return struct {
        const Wasi3Io = @This();

        pub const Options = struct {
            /// Shadow stack size for each task started with `async`, `concurrent` or a group.
            /// There is no guard page, so size it for the deepest call chain a task can reach, including buffers on the stack.
            stack_size: usize = 256 * 1024,
        };

        gpa: Allocator,
        options: Options,
        /// Threads blocked in `futexWait`, oldest first.
        futex_waiters: std.DoublyLinkedList = .{},
        /// Standard-size fiber memory ready for reuse.
        free_fibers: ?*Fiber = null,
        /// Group tasks that have finished.
        /// Their threads have exited, but the memory is only recycled later, by the next spawn or `deinit`, because a fiber can't free the stack it is running on.
        finished_fibers: ?*Fiber = null,
        free_parking: ?*Parking = null,
        stdio: Stdio = .{},
        table: Table = .{},
        csprng: ?std.Random.DefaultCsprng = null,
        stderr: StderrLock = .{},

        pub fn init(gpa: Allocator, options: Options) Wasi3Io {
            return .{ .gpa = gpa, .options = options };
        }

        /// Every future must have been awaited, and every group awaited or canceled, before calling this.
        pub fn deinit(rt: *Wasi3Io) void {
            // Closing handles can wait on futures, which needs parking spots, so it has to happen before the pools are emptied.
            rt.deinitHandles();
            rt.reclaimFinished();
            while (rt.free_fibers) |f| {
                rt.free_fibers = f.next_free;
                rt.gpa.free(f.memory);
            }
            while (rt.free_parking) |p| {
                rt.free_parking = p.next;
                p.destroy(rt.gpa);
            }
            rt.* = undefined;
        }

        pub fn io(rt: *Wasi3Io) StdIo {
            return .{ .userdata = rt, .vtable = &vtable };
        }

        fn fromUserdata(userdata: ?*anyopaque) *Wasi3Io {
            return @ptrCast(@alignCast(userdata));
        }

        const Notification = abi.WaitableSet.Notification;

        /// The doorbell's stream type.
        /// Any `stream<u8>` the world mentions will do, since stream types are structural.
        const Bytes = if (@hasDecl(b, "wasi_cli_stdout"))
            b.wasi_cli_stdout.intrinsics_write_via_stream.stream0
        else if (@hasDecl(b, "wasi_cli_stderr"))
            b.wasi_cli_stderr.intrinsics_write_via_stream.stream0
        else
            @compileError("wasi3.Io needs a world that imports wasi:cli/stdout or wasi:cli/stderr");

        const monotonic = b.wasi_clocks_monotonic_clock;

        /// A waitable set plus a doorbell.
        /// The doorbell is a `stream<u8>` whose readable end sits in the set with a one-byte read pending, so another thread can wake up whoever waits on the set by writing a byte.
        const Parking = struct {
            set: abi.WaitableSet,
            bell_read: abi.Stream,
            bell_write: abi.Stream,
            armed: bool = false,
            /// The pending read targets this, so a `Parking` must not move once armed.
            byte: [1]u8 = undefined,
            next: ?*Parking = null,

            fn init() Parking {
                const ends = Bytes.new();
                const p: Parking = .{ .set = .init(), .bell_read = ends.readable, .bell_write = ends.writable };
                p.set.join(@backingInt(p.bell_read));
                return p;
            }

            fn deinit(p: *Parking) void {
                if (p.armed) switch (Bytes.cancelReadAsync(p.bell_read)) {
                    .done => {},
                    .blocked => unreachable, // nobody writes, so the read can't be mid-copy
                };
                Bytes.dropReadable(p.bell_read);
                Bytes.dropWritable(p.bell_write);
                p.set.deinit();
            }

            fn create(gpa: Allocator) Allocator.Error!*Parking {
                const p = try gpa.create(Parking);
                p.* = .init();
                return p;
            }

            fn destroy(p: *Parking, gpa: Allocator) void {
                p.deinit();
                gpa.destroy(p);
            }

            fn arm(p: *Parking) void {
                if (p.armed) return;
                switch (Bytes.readAsync(p.bell_read, &p.byte)) {
                    .blocked => p.armed = true,
                    // Only `ring` writes, and it never leaves a write pending.
                    .done => unreachable,
                }
            }

            fn ring(p: *Parking) void {
                const one: [1]u8 = .{1};
                switch (Bytes.writeAsync(p.bell_write, &one)) {
                    .done => {},
                    // The read already completed and its event is still queued, so the waiter wakes up anyway.
                    .blocked => switch (Bytes.cancelWriteAsync(p.bell_write)) {
                        .done => {},
                        .blocked => unreachable,
                    },
                }
            }
        };

        fn takeParking(rt: *Wasi3Io) Allocator.Error!*Parking {
            if (rt.free_parking) |p| {
                rt.free_parking = p.next;
                p.next = null;
                return p;
            }
            return Parking.create(rt.gpa);
        }

        fn releaseParking(rt: *Wasi3Io, p: *Parking) void {
            p.next = rt.free_parking;
            rt.free_parking = p;
        }

        /// A parking spot for the current thread.
        /// Fibers get theirs when they are created and keep it until they finish.
        /// Other threads borrow one from the pool for a single wait, or fall back to the caller's `spare` when there is no memory left.
        /// Nothing can cancel those threads, but they may still have a deadline to wait on.
        const ParkingLease = struct {
            parking: *Parking,
            source: enum { fiber, pool, spare },

            fn release(lease: ParkingLease, rt: *Wasi3Io) void {
                switch (lease.source) {
                    .fiber => {},
                    .pool => rt.releaseParking(lease.parking),
                    .spare => lease.parking.deinit(),
                }
            }
        };

        fn leaseParking(rt: *Wasi3Io, me: ?*Fiber, spare: *Parking) ParkingLease {
            if (me) |f| return .{ .parking = f.parking.?, .source = .fiber };
            if (rt.takeParking()) |p| return .{ .parking = p, .source = .pool } else |_| {}
            spare.* = .init();
            return .{ .parking = spare, .source = .spare };
        }

        /// One blocked thread.
        /// It lives on the waiting thread's stack and is linked wherever a waker can find it: a futex queue, a future's awaiter slot, a group, or `Fiber.wait` for cancellation.
        const Wait = struct {
            /// What a waker has to do to get the thread running again.
            how: How = .running,
            reason: Reason = .none,
            futex: usize = 0,
            node: std.DoublyLinkedList.Node = .{},

            const How = union(enum) { running, suspended: abi.Thread, in_set: *Parking };
            const Reason = enum { none, woken, canceled };

            fn of(node: *std.DoublyLinkedList.Node) *Wait {
                return @fieldParentPtr("node", node);
            }

            /// Wakes the waiter.
            /// The first reason sticks.
            fn poke(w: *Wait, reason: Reason) void {
                if (w.reason != .none) return;
                w.reason = reason;
                switch (w.how) {
                    .running => {},
                    .suspended => |thread| thread.resumeLater(),
                    .in_set => |p| p.ring(),
                }
            }

            fn suspendUntilPoked(w: *Wait) void {
                w.how = .{ .suspended = abi.Thread.current() };
                while (w.reason == .none) abi.suspendThread();
                w.how = .running;
            }

            /// Blocks until a set member other than the doorbell reports an event.
            /// Returns null once the wait is poked.
            fn nextEvent(w: *Wait, p: *Parking) ?Notification {
                while (true) {
                    if (w.reason != .none) return null;
                    p.arm();
                    w.how = .{ .in_set = p };
                    const ev = p.set.wait();
                    w.how = .running;
                    if (ev.code == .stream_read and ev.p1 == @backingInt(p.bell_read)) {
                        p.armed = false;
                        continue;
                    }
                    return ev;
                }
            }

            /// Lets a cancel request reach this wait, including one made before it started.
            fn watchCancel(w: *Wait, me: ?*Fiber) void {
                const f = me orelse return;
                f.wait = w;
                if (cancelPending(f)) w.reason = .canceled;
            }

            fn unwatchCancel(me: ?*Fiber) void {
                if (me) |f| f.wait = null;
            }

            /// Blocks until the wait is poked or `timeout` runs out.
            fn park(w: *Wait, rt: *Wasi3Io, me: ?*Fiber, timeout: StdIo.Timeout) void {
                const deadline = deadlineMark(timeout) orelse return w.suspendUntilPoked();
                var spare: Parking = undefined;
                const lease = rt.leaseParking(me, &spare);
                defer lease.release(rt);
                var timer: Timer = .start(deadline, lease.parking);
                defer timer.stop();
                while (timer.subtask != null) {
                    const ev = w.nextEvent(lease.parking) orelse return;
                    _ = timer.fired(ev);
                }
            }
        };

        /// Lets one task at a time use a stream end.
        /// The canonical ABI traps on a second read or write while one is in flight, and holding the gate for a whole call also keeps one task's write from interleaving with another's.
        /// Waiters go in arrival order.
        const Gate = struct {
            busy: bool = false,
            waiters: std.DoublyLinkedList = .{},

            fn enter(g: *Gate) Cancelable!void {
                if (!g.busy) {
                    g.busy = true;
                    return;
                }
                const me = currentFiber();
                try checkCancelOf(me);
                var w: Wait = .{};
                g.waiters.append(&w.node);
                w.watchCancel(me);
                defer Wait.unwatchCancel(me);
                w.suspendUntilPoked();
                // Woken means `leave` handed us the gate, so it stays busy.
                if (w.reason == .woken) return;
                g.waiters.remove(&w.node);
                return checkCancelOf(me);
            }

            fn leave(g: *Gate) void {
                var it = g.waiters.first;
                while (it) |node| : (it = node.next) {
                    const w = Wait.of(node);
                    // Canceled waiters unlink themselves.
                    if (w.reason != .none) continue;
                    g.waiters.remove(node);
                    w.poke(.woken);
                    return;
                }
                g.busy = false;
            }
        };

        const Protection = struct {
            user: StdIo.CancelProtection = .unblocked,
            /// Set once a cancelation point has returned `error.Canceled`.
            /// `recancel` clears it to re-arm the request.
            acknowledged: bool = false,

            fn blocked(p: Protection) bool {
                return p.user == .blocked or p.acknowledged;
            }
        };

        /// A task started with `async`, `concurrent` or a group, along with its thread's stack.
        /// One allocation holds the struct, the copied arguments, the result and the stack.
        const Fiber = struct {
            start: abi.Thread.Start,
            runtime: *Wasi3Io,
            memory: []align(16) u8,
            context: [*]u8,
            task: union(enum) {
                future: struct {
                    func: *const fn (context: *const anyopaque, result: *anyopaque) void,
                    result: [*]u8,
                    done: bool = false,
                    awaiter: ?*Wait = null,
                },
                group: struct {
                    func: *const fn (context: *const anyopaque) void,
                    state: *GroupState,
                    prev: ?*Fiber = null,
                    next: ?*Fiber = null,
                },
            },
            cancel_requested: bool = false,
            protection: Protection = .{},
            /// The cancelable wait the fiber is blocked in, if any.
            wait: ?*Wait = null,
            /// The group the fiber is awaiting, so a cancel request can be forwarded to its members.
            awaiting_group: ?*GroupState = null,
            parking: ?*Parking = null,
            next_free: ?*Fiber = null,

            /// Room for the struct, small arguments and small results in a standard allocation.
            const reserve = 4096;

            fn requestCancel(f: *Fiber) void {
                f.cancel_requested = true;
                if (f.protection.blocked()) return;
                if (f.awaiting_group) |g| g.cancelAll();
                if (f.wait) |w| w.poke(.canceled);
            }

            fn main(start: *abi.Thread.Start) callconv(.c) void {
                const f: *Fiber = @alignCast(@fieldParentPtr("start", start));
                switch (f.task) {
                    .future => |*fut| fut.func(f.context, fut.result),
                    .group => |*g| g.func(f.context),
                }
                f.finish();
            }

            /// Nothing here may switch threads, or another thread could recycle the fiber's memory while it is still running on it.
            fn finish(f: *Fiber) void {
                const rt = f.runtime;
                if (f.parking) |p| {
                    rt.releaseParking(p);
                    f.parking = null;
                }
                switch (f.task) {
                    .future => |*fut| {
                        fut.done = true;
                        if (fut.awaiter) |w| w.poke(.woken);
                    },
                    .group => |*g| {
                        g.state.remove(f);
                        f.next_free = rt.finished_fibers;
                        rt.finished_fibers = f;
                    },
                }
            }
        };

        fn currentFiber() ?*Fiber {
            const start = abi.Thread.currentStart() orelse return null;
            if (start.func != &Fiber.main) return null;
            return @alignCast(@fieldParentPtr("start", start));
        }

        fn cancelPending(f: ?*Fiber) bool {
            const fiber = f orelse return false;
            return fiber.cancel_requested and !fiber.protection.blocked();
        }

        /// A cancelation point: reports a pending request, but only once.
        fn checkCancelOf(f: ?*Fiber) Cancelable!void {
            if (!cancelPending(f)) return;
            f.?.protection.acknowledged = true;
            return error.Canceled;
        }

        const FiberSpec = struct {
            context: []const u8,
            context_alignment: Alignment,
            result_len: usize = 0,
            result_alignment: Alignment = .@"1",
        };

        fn standardFiberSize(rt: *const Wasi3Io) usize {
            return Alignment.@"16".forward(rt.options.stack_size + Fiber.reserve);
        }

        fn allocFiber(rt: *Wasi3Io, spec: FiberSpec) Allocator.Error!*Fiber {
            rt.reclaimFinished();
            // The block is only 16-byte aligned, so leave room to align the context and the result inside it.
            const slack = spec.context_alignment.toByteUnits() - 1 + spec.result_alignment.toByteUnits() - 1;
            const used = @sizeOf(Fiber) + spec.context.len + spec.result_len + slack;
            const standard = rt.standardFiberSize();
            const memory: []align(16) u8 = if (used <= Fiber.reserve) blk: {
                if (rt.free_fibers) |f| {
                    rt.free_fibers = f.next_free;
                    break :blk f.memory;
                }
                break :blk try rt.gpa.alignedAlloc(u8, .@"16", standard);
            } else try rt.gpa.alignedAlloc(u8, .@"16", Alignment.@"16".forward(used + rt.options.stack_size));
            const f: *Fiber = @ptrCast(memory.ptr);
            const context_at = spec.context_alignment.forward(@intFromPtr(memory.ptr) + @sizeOf(Fiber));
            f.* = .{
                .start = .{
                    .stack_top = Alignment.@"16".backward(@intFromPtr(memory.ptr) + memory.len),
                    .func = &Fiber.main,
                },
                .runtime = rt,
                .memory = memory,
                .context = @ptrFromInt(context_at),
                .task = undefined,
            };
            @memcpy(f.context[0..spec.context.len], spec.context);
            // Taken up front so every wait in the task can be canceled, with no fallback to an uninterruptible wait.
            f.parking = rt.takeParking() catch |err| {
                rt.freeFiber(f);
                return err;
            };
            return f;
        }

        fn freeFiber(rt: *Wasi3Io, f: *Fiber) void {
            if (f.parking) |p| rt.releaseParking(p);
            if (f.memory.len == rt.standardFiberSize()) {
                f.next_free = rt.free_fibers;
                rt.free_fibers = f;
            } else rt.gpa.free(f.memory);
        }

        fn reclaimFinished(rt: *Wasi3Io) void {
            while (rt.finished_fibers) |f| {
                rt.finished_fibers = f.next_free;
                rt.freeFiber(f);
            }
        }

        fn launch(rt: *Wasi3Io, f: *Fiber) error{ConcurrencyUnavailable}!void {
            const thread = abi.Thread.spawn(&f.start) orelse {
                rt.freeFiber(f);
                return error.ConcurrencyUnavailable;
            };
            thread.resumeLater();
        }

        fn async(
            userdata: ?*anyopaque,
            result: []u8,
            result_alignment: Alignment,
            context: []const u8,
            context_alignment: Alignment,
            start: *const fn (context: *const anyopaque, result: *anyopaque) void,
        ) ?*StdIo.AnyFuture {
            return concurrent(userdata, result.len, result_alignment, context, context_alignment, start) catch {
                start(context.ptr, result.ptr);
                return null;
            };
        }

        fn concurrent(
            userdata: ?*anyopaque,
            result_len: usize,
            result_alignment: Alignment,
            context: []const u8,
            context_alignment: Alignment,
            start: *const fn (context: *const anyopaque, result: *anyopaque) void,
        ) StdIo.ConcurrentError!*StdIo.AnyFuture {
            const rt = fromUserdata(userdata);
            const f = rt.allocFiber(.{
                .context = context,
                .context_alignment = context_alignment,
                .result_len = result_len,
                .result_alignment = result_alignment,
            }) catch return error.ConcurrencyUnavailable;
            const result_at = result_alignment.forward(@intFromPtr(f.context) + context.len);
            f.task = .{ .future = .{ .func = start, .result = @ptrFromInt(result_at) } };
            try rt.launch(f);
            return @ptrCast(f);
        }

        fn await(userdata: ?*anyopaque, any_future: *StdIo.AnyFuture, result: []u8, result_alignment: Alignment) void {
            _ = result_alignment;
            const rt = fromUserdata(userdata);
            const f: *Fiber = @ptrCast(@alignCast(any_future));
            const fut = &f.task.future;
            if (!fut.done) {
                var w: Wait = .{};
                fut.awaiter = &w;
                w.suspendUntilPoked();
                assert(fut.done);
            }
            @memcpy(result, fut.result[0..result.len]);
            rt.freeFiber(f);
        }

        fn cancel(userdata: ?*anyopaque, any_future: *StdIo.AnyFuture, result: []u8, result_alignment: Alignment) void {
            const f: *Fiber = @ptrCast(@alignCast(any_future));
            if (!f.task.future.done) f.requestCancel();
            await(userdata, any_future, result, result_alignment);
        }

        /// What `Io.Group.token` points to while a group has members.
        const GroupState = struct {
            members: ?*Fiber = null,
            cancel_requested: bool = false,
            awaiter: ?*Wait = null,

            fn add(g: *GroupState, f: *Fiber) void {
                const link = &f.task.group;
                link.next = g.members;
                link.prev = null;
                if (g.members) |head| head.task.group.prev = f;
                g.members = f;
                if (g.cancel_requested) f.cancel_requested = true;
            }

            fn remove(g: *GroupState, f: *Fiber) void {
                const link = &f.task.group;
                if (link.prev) |p| p.task.group.next = link.next else g.members = link.next;
                if (link.next) |n| n.task.group.prev = link.prev;
                if (g.members == null) if (g.awaiter) |w| w.poke(.woken);
            }

            fn cancelAll(g: *GroupState) void {
                if (g.cancel_requested) return;
                g.cancel_requested = true;
                var it = g.members;
                while (it) |f| : (it = f.task.group.next) f.requestCancel();
            }
        };

        fn groupState(group: *StdIo.Group) ?*GroupState {
            return @ptrCast(@alignCast(group.token.raw));
        }

        fn groupAsync(
            userdata: ?*anyopaque,
            group: *StdIo.Group,
            context: []const u8,
            context_alignment: Alignment,
            start: *const fn (context: *const anyopaque) void,
        ) void {
            groupConcurrent(userdata, group, context, context_alignment, start) catch start(context.ptr);
        }

        fn groupConcurrent(
            userdata: ?*anyopaque,
            group: *StdIo.Group,
            context: []const u8,
            context_alignment: Alignment,
            start: *const fn (context: *const anyopaque) void,
        ) StdIo.ConcurrentError!void {
            const rt = fromUserdata(userdata);
            const fresh = groupState(group) == null;
            const g = groupState(group) orelse blk: {
                const g = rt.gpa.create(GroupState) catch return error.ConcurrencyUnavailable;
                g.* = .{};
                group.token.raw = g;
                break :blk g;
            };
            errdefer if (fresh) {
                group.token.raw = null;
                rt.gpa.destroy(g);
            };
            const f = rt.allocFiber(.{ .context = context, .context_alignment = context_alignment }) catch
                return error.ConcurrencyUnavailable;
            f.task = .{ .group = .{ .func = start, .state = g } };
            try rt.launch(f);
            g.add(f);
        }

        fn groupAwait(userdata: ?*anyopaque, group: *StdIo.Group, token: *anyopaque) Cancelable!void {
            const rt = fromUserdata(userdata);
            const g: *GroupState = @ptrCast(@alignCast(token));
            const me = currentFiber();
            var canceled = false;
            if (me) |f| f.awaiting_group = g;
            while (g.members != null) {
                var w: Wait = .{};
                g.awaiter = &w;
                w.watchCancel(me);
                w.suspendUntilPoked();
                Wait.unwatchCancel(me);
                g.awaiter = null;
                // Once the request has reached the members, it decides the result, even if the last of them finished before this task ran again.
                if (!canceled and cancelPending(me)) {
                    me.?.protection.acknowledged = true;
                    canceled = true;
                    g.cancelAll();
                }
            }
            if (me) |f| f.awaiting_group = null;
            group.token.raw = null;
            rt.gpa.destroy(g);
            if (canceled) return error.Canceled;
        }

        fn groupCancel(userdata: ?*anyopaque, group: *StdIo.Group, token: *anyopaque) void {
            const rt = fromUserdata(userdata);
            const g: *GroupState = @ptrCast(@alignCast(token));
            g.cancelAll();
            while (g.members != null) {
                var w: Wait = .{};
                g.awaiter = &w;
                w.suspendUntilPoked();
                g.awaiter = null;
            }
            group.token.raw = null;
            rt.gpa.destroy(g);
        }

        fn recancel(userdata: ?*anyopaque) void {
            _ = userdata;
            const f = currentFiber() orelse return;
            assert(f.protection.acknowledged);
            f.protection.acknowledged = false;
        }

        fn swapCancelProtection(userdata: ?*anyopaque, new: StdIo.CancelProtection) StdIo.CancelProtection {
            _ = userdata;
            if (currentFiber()) |f| {
                defer f.protection.user = new;
                return f.protection.user;
            }
            // Nothing can cancel a thread this runtime didn't spawn, but it still gets back what it set last.
            // The implicit thread of an export call keeps that in its own context slot, so it ends with the thread.
            // A thread someone else spawned has nowhere to keep it.
            if (abi.Thread.currentStart() != null) return .unblocked;
            defer abi.Thread.setImplicitMark(new == .blocked);
            return if (abi.Thread.implicitMark()) .blocked else .unblocked;
        }

        fn checkCancel(userdata: ?*anyopaque) Cancelable!void {
            _ = userdata;
            return checkCancelOf(currentFiber());
        }

        fn crashHandler(userdata: ?*anyopaque) void {
            _ = userdata;
            const f = currentFiber() orelse return;
            f.cancel_requested = true;
            f.protection = .{ .user = .blocked, .acknowledged = true };
        }

        /// A monotonic-clock timer running as an async subtask.
        /// `subtask` is null once it has fired or was stopped.
        const Timer = struct {
            subtask: ?u32,

            fn start(deadline: u64, p: *Parking) Timer {
                // `wait-until` has no results, so the call needs no memory that outlives this function.
                var call: monotonic.intrinsics_wait_until.Call = .{};
                const started = call.start(deadline);
                if (started.status == .returned) return .{ .subtask = null };
                p.set.join(started.subtask);
                return .{ .subtask = started.subtask };
            }

            /// Whether `ev` is this timer reaching its deadline.
            fn fired(t: *Timer, ev: Notification) bool {
                const subtask = t.subtask orelse return false;
                if (abi.subtaskEnded(ev, subtask) == null) return false;
                abi.dropSubtask(subtask);
                t.subtask = null;
                return true;
            }

            fn stop(t: *Timer) void {
                const subtask = t.subtask orelse return;
                t.subtask = null;
                _ = abi.cancelSubtask(subtask);
                abi.dropSubtask(subtask);
            }
        };

        const CallEnd = enum { returned, canceled, timed_out };

        /// Waits for an async-lowered import call to resolve.
        /// A cancel request or the deadline cancels the subtask, but `.returned` still means the callee finished and its results are valid.
        /// A cancel request stays pending for the caller to report.
        fn awaitCall(rt: *Wasi3Io, started: abi.SubtaskResult, deadline: ?u64) CallEnd {
            if (started.status == .returned) return .returned;
            const subtask = started.subtask;
            const me = currentFiber();
            var spare: Parking = undefined;
            const lease = rt.leaseParking(me, &spare);
            defer lease.release(rt);
            const p = lease.parking;
            p.set.join(subtask);

            var w: Wait = .{};
            w.watchCancel(me);
            defer Wait.unwatchCancel(me);
            var timer: ?Timer = if (deadline) |d| .start(d, p) else null;
            defer if (timer) |*t| t.stop();

            var end: CallEnd = .canceled;
            const status = wait: while (true) {
                // Also covers a deadline that had passed before the call.
                if (timer) |t| if (t.subtask == null) {
                    end = .timed_out;
                    break :wait abi.cancelSubtask(subtask);
                };
                const ev = w.nextEvent(p) orelse break :wait abi.cancelSubtask(subtask);
                if (timer) |*t| if (t.fired(ev)) continue;
                if (abi.subtaskEnded(ev, subtask)) |st| break :wait st;
            };
            abi.dropSubtask(subtask);
            return if (status == .returned) .returned else end;
        }

        fn monotonicNow() u64 {
            return monotonic.now();
        }

        fn realNowNs() i96 {
            return timestampOf(b.wasi_clocks_system_clock.now()).?.toNanoseconds();
        }

        /// The monotonic-clock mark at which `timeout` expires, or null for `.none`.
        fn deadlineMark(timeout: StdIo.Timeout) ?u64 {
            if (timeout == .none) return null;
            const current = monotonicNow();
            const ns: i96 = switch (timeout) {
                .none => unreachable,
                .duration => |d| d.raw.toNanoseconds(),
                .deadline => |d| switch (d.clock) {
                    .real => d.raw.toNanoseconds() - realNowNs(),
                    else => d.raw.toNanoseconds() - @as(i96, current),
                },
            };
            if (ns <= 0) return current;
            return current +| std.math.lossyCast(u64, ns);
        }

        fn now(userdata: ?*anyopaque, clock: StdIo.Clock) StdIo.Timestamp {
            _ = userdata;
            return .fromNanoseconds(switch (clock) {
                .real => realNowNs(),
                .awake, .boot => monotonicNow(),
                .cpu_process, .cpu_thread => 0,
            });
        }

        fn clockResolution(userdata: ?*anyopaque, clock: StdIo.Clock) StdIo.Clock.ResolutionError!StdIo.Duration {
            _ = userdata;
            return .fromNanoseconds(switch (clock) {
                .real => b.wasi_clocks_system_clock.get_resolution(),
                .awake, .boot => monotonic.get_resolution(),
                .cpu_process, .cpu_thread => return error.ClockUnavailable,
            });
        }

        fn sleep(userdata: ?*anyopaque, timeout: StdIo.Timeout) Cancelable!void {
            const rt = fromUserdata(userdata);
            const me = currentFiber();
            try checkCancelOf(me);
            var w: Wait = .{};
            w.watchCancel(me);
            defer Wait.unwatchCancel(me);
            w.park(rt, me, timeout);
            // Only a cancel request pokes this wait.
            if (w.reason != .none) return checkCancelOf(me);
        }

        fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: StdIo.Timeout) Cancelable!void {
            const rt = fromUserdata(userdata);
            const me = currentFiber();
            try checkCancelOf(me);
            if (@atomicLoad(u32, ptr, .acquire) != expected) return;
            var w: Wait = .{ .futex = @intFromPtr(ptr) };
            rt.futex_waiters.append(&w.node);
            // Only `futexWake` unlinks, and only the waiters it wakes.
            defer if (w.reason != .woken) rt.futex_waiters.remove(&w.node);
            w.watchCancel(me);
            defer Wait.unwatchCancel(me);
            w.park(rt, me, timeout);
            // If `futexWake` got here first, it wins over a cancel request so its wakeup isn't lost.
            if (w.reason == .canceled) return checkCancelOf(me);
        }

        fn futexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
            const rt = fromUserdata(userdata);
            if (@atomicLoad(u32, ptr, .acquire) != expected) return;
            var w: Wait = .{ .futex = @intFromPtr(ptr) };
            rt.futex_waiters.append(&w.node);
            w.suspendUntilPoked();
        }

        fn futexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
            const rt = fromUserdata(userdata);
            var left = max_waiters;
            var it = rt.futex_waiters.first;
            while (it) |node| {
                if (left == 0) break;
                it = node.next;
                const w = Wait.of(node);
                // A waiter already poked by a cancel request unlinks itself when it runs again, and must not use up a wakeup.
                if (w.futex != @intFromPtr(ptr) or w.reason != .none) continue;
                rt.futex_waiters.remove(node);
                w.poke(.woken);
                left -= 1;
            }
        }

        fn random(userdata: ?*anyopaque, buffer: []u8) void {
            const rt = fromUserdata(userdata);
            const rng = if (rt.csprng) |*r| r else blk: {
                var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
                randomSecure(userdata, &seed) catch fillInsecure(&seed);
                rt.csprng = .init(seed);
                break :blk &rt.csprng.?;
            };
            rng.fill(buffer);
        }

        fn fillInsecure(buffer: []u8) void {
            if (@hasDecl(b, "wasi_random_insecure_seed")) {
                const seed = b.wasi_random_insecure_seed.get_insecure_seed();
                var prng: std.Random.DefaultPrng = .init(seed[0] ^ std.math.rotl(u64, seed[1], 32));
                prng.fill(buffer);
            } else {
                var prng: std.Random.DefaultPrng = .init(monotonicNow());
                prng.fill(buffer);
            }
        }

        fn randomSecure(userdata: ?*anyopaque, buffer: []u8) StdIo.RandomSecureError!void {
            _ = userdata;
            if (!@hasDecl(b, "wasi_random_random")) return error.EntropyUnavailable;
            if (common.fillFromHost(b.wasi_random_random.get_random_bytes, buffer) < buffer.len) return error.EntropyUnavailable;
        }

        /// Outcome of a stream copy that may have been interrupted.
        const Copied = struct {
            n: usize,
            /// The other end was dropped: EOF for reads, a broken pipe for writes.
            closed: bool,
        };

        const Direction = enum { read, write };

        /// Marks a stream as finished and wakes a copy blocked on it, which is how `shutdown` ends a read waiting on a quiet peer.
        const EndSignal = struct {
            ended: bool = false,
            wait: ?*Wait = null,

            fn end(e: *EndSignal) void {
                e.ended = true;
                if (e.wait) |w| w.poke(.woken);
            }
        };

        /// Copies up to `len` elements, blocking only the calling thread.
        /// A cancel request stops the copy early: what was copied so far is still returned, and the cancel shows up at the next cancelation point.
        /// When `end` fires, the copy stops and returns what it got so far, possibly nothing.
        fn copyStream(rt: *Wasi3Io, comptime ns: type, comptime dir: Direction, handle: abi.Stream, ptr: usize, len: u32, end: ?*EndSignal) Cancelable!Copied {
            const me = currentFiber();
            var spare: Parking = undefined;
            const lease = rt.leaseParking(me, &spare);
            defer lease.release(rt);
            while (true) {
                try checkCancelOf(me);
                if (end) |e| if (e.ended) return .{ .n = 0, .closed = false };
                const first = switch (dir) {
                    .read => ns.readRawAsync(handle, ptr, len),
                    .write => ns.writeRawAsync(handle, ptr, len),
                };
                const done = switch (first) {
                    .done => |d| d,
                    .blocked => awaitCopy(ns, dir, handle, lease.parking, me, end),
                };
                // Hosts may finish a copy empty, which isn't end of stream, and a canceled copy looks the same, so go around and let the check at the top sort it out.
                if (done.progress == 0 and len != 0 and done.result != .dropped) continue;
                return copied(done);
            }
        }

        const CopyDone = @FieldType(abi.CopyOutcome, "done");

        /// Waits for a copy on a stream or future end; a cancel request or `end` stops it.
        fn awaitCopy(comptime ns: type, comptime dir: Direction, handle: anytype, p: *Parking, me: ?*Fiber, end: ?*EndSignal) CopyDone {
            const future = @TypeOf(handle) == abi.Future;
            const event: abi.Event = switch (dir) {
                .read => if (future) .future_read else .stream_read,
                .write => if (future) .future_write else .stream_write,
            };
            p.set.join(@backingInt(handle));
            defer abi.WaitableSet.leave(@backingInt(handle));
            var w: Wait = .{};
            w.watchCancel(me);
            defer Wait.unwatchCancel(me);
            if (end) |e| e.wait = &w;
            defer if (end) |e| {
                e.wait = null;
            };
            while (w.nextEvent(p)) |ev| {
                if (ev.code == event and ev.p1 == @backingInt(handle)) return abi.CopyOutcome.unpack(ev.p2).done;
            }
            // Poked by a cancel request or `end`.
            // The blocking cancel needs the end out of the set, and waits on this thread alone.
            abi.WaitableSet.leave(@backingInt(handle));
            const stopped = switch (dir) {
                .read => ns.cancelRead(handle),
                .write => ns.cancelWrite(handle),
            };
            return stopped.done;
        }

        fn copyBytes(rt: *Wasi3Io, comptime ns: type, comptime dir: Direction, handle: abi.Stream, buf: []const u8) Cancelable!Copied {
            return rt.copyStream(ns, dir, handle, @intFromPtr(buf.ptr), @intCast(buf.len), null);
        }

        fn copied(done: CopyDone) Copied {
            return .{ .n = done.progress, .closed = done.result == .dropped };
        }

        /// Reads a future's value, blocking only the calling thread.
        /// Given a fiber, a cancel request to it stops the wait like it stops a stream copy, and so does `end`.
        /// The future can then be read again, and a cancel request is left for the caller to report.
        fn awaitFuture(rt: *Wasi3Io, comptime ns: type, fut: abi.Future, me: ?*Fiber, end: ?*EndSignal) ?ns.T {
            // `end` only wakes a wait that is already registered, so one that has fired must be seen here.
            if (end) |e| if (e.ended) return null;
            var buf: [ns.elem_size]u8 align(ns.elem_align) = undefined;
            const ptr = @intFromPtr(&buf);
            const done = switch (ns.readRawAsync(fut, ptr)) {
                .done => |d| d,
                .blocked => done: {
                    var spare: Parking = undefined;
                    const lease = rt.leaseParking(me, &spare);
                    defer lease.release(rt);
                    break :done awaitCopy(ns, .read, fut, lease.parking, me, end);
                },
            };
            if (done.result != .completed) return null;
            return ns.lift(ptr);
        }

        /// Reads the verdict a stream ended with, once there is nothing else to report.
        /// Waiting only then means no data is held back for it, and a cancel request can stop the wait without losing anything: the future stays for the next try.
        /// Otherwise the future is dropped, and null means the stream ended cleanly or `end` stopped the wait.
        fn endVerdict(rt: *Wasi3Io, comptime ns: type, fut: abi.Future, end: ?*EndSignal) Cancelable!?@FieldType(ns.T, "err") {
            const me = currentFiber();
            const value = rt.awaitFuture(ns, fut, me, end);
            if (value == null) try checkCancelOf(me);
            ns.dropReadable(fut);
            return verdictOf(ns, value orelse return null);
        }

        fn verdictOf(comptime ns: type, value: ns.T) ?@FieldType(ns.T, "err") {
            return switch (value) {
                .ok => null,
                .err => |code| code,
            };
        }

        /// Picks the first of `names` that `E` contains, or `error.Unexpected`.
        /// That lets one WASI error code serve every std error set with a matching meaning.
        fn pickError(comptime E: type, comptime names: []const []const u8) E {
            inline for (names) |name| {
                if (comptime hasError(E, name)) return @field(E, name);
            }
            return error.Unexpected;
        }

        fn hasError(comptime E: type, comptime name: []const u8) bool {
            for (@typeInfo(E).error_set.error_names.?) |n| {
                if (std.mem.eql(u8, n, name)) return true;
            }
            return false;
        }

        const StderrLock = struct {
            writer: File.Writer = .{
                .io = undefined,
                .interface = File.Writer.initInterface(&.{}),
                .file = .stderr(),
                .mode = .streaming,
            },
            mode: ?StdIo.Terminal.Mode = null,
            mutex: StdIo.Mutex = .init,
            owner: ?abi.Thread = null,
            depth: u32 = 0,
        };

        fn lockStderr(userdata: ?*anyopaque, terminal_mode: ?StdIo.Terminal.Mode) Cancelable!StdIo.LockedStderr {
            const rt = fromUserdata(userdata);
            const me = abi.Thread.current();
            if (rt.stderr.owner != me) {
                try rt.stderr.mutex.lock(rt.io());
                rt.stderr.owner = me;
            }
            rt.stderr.depth += 1;
            errdefer unlockStderr(userdata);
            return rt.lockedStderr(terminal_mode);
        }

        fn tryLockStderr(userdata: ?*anyopaque, terminal_mode: ?StdIo.Terminal.Mode) Cancelable!?StdIo.LockedStderr {
            const rt = fromUserdata(userdata);
            const me = abi.Thread.current();
            if (rt.stderr.owner != me) {
                if (!rt.stderr.mutex.tryLock()) return null;
                rt.stderr.owner = me;
            }
            rt.stderr.depth += 1;
            errdefer unlockStderr(userdata);
            return try rt.lockedStderr(terminal_mode);
        }

        fn lockedStderr(rt: *Wasi3Io, terminal_mode: ?StdIo.Terminal.Mode) Cancelable!StdIo.LockedStderr {
            rt.stderr.writer.io = rt.io();
            const mode = terminal_mode orelse rt.stderr.mode orelse detect: {
                const no_color, const force_color = colorOverrides();
                const detected = try StdIo.Terminal.Mode.detect(rt.io(), .stderr(), no_color, force_color);
                rt.stderr.mode = detected;
                break :detect detected;
            };
            return .{ .file_writer = &rt.stderr.writer, .terminal_mode = mode };
        }

        fn unlockStderr(userdata: ?*anyopaque) void {
            const rt = fromUserdata(userdata);
            const w = &rt.stderr.writer;
            if (w.err == null) w.interface.flush() catch {};
            if (w.err) |err| {
                if (err == error.Canceled) recancel(userdata);
                w.err = null;
            }
            w.interface.end = 0;
            w.interface.buffer = &.{};
            rt.stderr.depth -= 1;
            if (rt.stderr.depth == 0) {
                rt.stderr.owner = null;
                rt.stderr.mutex.unlock(rt.io());
            }
        }

        /// Whether NO_COLOR and CLICOLOR_FORCE are set to a non-empty value, read in one pass over the environment.
        fn colorOverrides() struct { bool, bool } {
            if (!@hasDecl(b, "wasi_cli_environment")) return .{ false, false };
            const vars = b.wasi_cli_environment.get_environment();
            defer abi.realloc_state.releaseValue(vars);
            var no_color: ?bool = null;
            var force_color: ?bool = null;
            for (vars) |kv| {
                if (no_color == null and std.mem.eql(u8, kv[0], "NO_COLOR")) no_color = kv[1].len != 0;
                if (force_color == null and std.mem.eql(u8, kv[0], "CLICOLOR_FORCE")) force_color = kv[1].len != 0;
            }
            return .{ no_color orelse false, force_color orelse false };
        }

        fn operate(userdata: ?*anyopaque, operation: StdIo.Operation) Cancelable!StdIo.Operation.Result {
            const rt = fromUserdata(userdata);
            return switch (operation) {
                .file_read_streaming => |o| keepCanceled(.file_read_streaming, rt.fileReadStreaming(o.file, o.data)),
                .file_write_streaming => |o| keepCanceled(.file_write_streaming, rt.fileWriteStreaming(o.file, o.header, o.data, o.splat)),
                .device_io_control => unreachable, // noreturn on wasi
                .net_accept => |o| if (!has_sockets) .{ .net_accept = error.NetworkDown } else keepCanceled(.net_accept, rt.netAccept(o.socket_handle)),
                .net_read => |o| if (!has_sockets) .{ .net_read = error.NetworkDown } else keepCanceled(.net_read, rt.netRead(o.socket_handle, o.data)),
                .net_write => |o| if (!has_sockets) .{ .net_write = error.NetworkDown } else keepCanceled(.net_write, rt.netWrite(o.socket_handle, o.header, o.data, o.splat)),
                .net_receive => |o| .{ .net_receive = if (!has_sockets) .{ error.NetworkDown, 0 } else try rt.netReceive(o.socket_handle, o.message_buffer, o.data_buffer) },
                .net_send => |o| .{ .net_send = if (!has_sockets) .{ error.NetworkDown, 0 } else try rt.netSend(o.socket_handle, o.messages) },
            };
        }

        /// A cancel request ends the whole operation, while any other error is the operation's result.
        fn keepCanceled(comptime tag: StdIo.Operation.Tag, outcome: anytype) Cancelable!StdIo.Operation.Result {
            const value: @FieldType(StdIo.Operation.Result, @tagName(tag)) = outcome catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => |e| e,
            };
            return @unionInit(StdIo.Operation.Result, @tagName(tag), value);
        }

        const Batch = StdIo.Batch;
        const OpIndex = StdIo.Operation.OptionalIndex;

        /// Runs the submitted operations one after the other, like std's portable fallback.
        fn batchAwaitAsync(userdata: ?*anyopaque, batch: *Batch) Cancelable!void {
            var tail = batch.completed.tail;
            defer batch.completed.tail = tail;
            var index = batch.submitted.head;
            errdefer batch.submitted.head = index;
            while (index != .none) {
                const storage = &batch.storage[index.toIndex()];
                const next_index = storage.submission.node.next;
                const result = try operate(userdata, storage.submission.operation);
                switch (tail) {
                    .none => batch.completed.head = index,
                    else => batch.storage[tail.toIndex()].completion.node.next = index,
                }
                storage.* = .{ .completion = .{ .node = .{ .next = .none }, .result = result } };
                tail = index;
                index = next_index;
            }
            batch.submitted = .empty;
        }

        /// Context for the fiber that runs one operation of `batchAwaitConcurrent`.
        const BatchOp = struct {
            operation: StdIo.Operation,
            userdata: ?*anyopaque,

            const Result = Cancelable!StdIo.Operation.Result;

            fn run(context: *const anyopaque, result: *anyopaque) void {
                const op: *const BatchOp = @ptrCast(@alignCast(context));
                const out: *Result = @ptrCast(@alignCast(result));
                out.* = operate(op.userdata, op.operation);
            }

            fn fiberOf(storage: *const StdIo.Operation.Storage) *Fiber {
                return @ptrFromInt(storage.pending.userdata[0]);
            }

            fn of(f: *Fiber) *const BatchOp {
                return @ptrCast(@alignCast(f.context));
            }

            fn resultOf(f: *Fiber) Result {
                const r: *align(1) const Result = @ptrCast(f.task.future.result);
                return r.*;
            }
        };

        /// Runs every submitted operation on its own fiber and returns once at least one has completed.
        ///
        /// On timeout or cancellation, the operations still running are stopped and put back in the submission queue, so no fiber keeps writing into caller buffers after this returns.
        /// That matters because std's own `operateTimeout` does not cancel the batch on `error.Timeout`.
        fn batchAwaitConcurrent(userdata: ?*anyopaque, batch: *Batch, timeout: StdIo.Timeout) Batch.AwaitConcurrentError!void {
            const rt = fromUserdata(userdata);
            const me = currentFiber();
            try checkCancelOf(me);

            while (batch.submitted.head != .none) {
                const index = batch.submitted.head;
                const storage = &batch.storage[index.toIndex()];
                const op: BatchOp = .{ .operation = storage.submission.operation, .userdata = userdata };
                const fut = concurrent(userdata, @sizeOf(BatchOp.Result), .of(BatchOp.Result), std.mem.asBytes(&op), .of(BatchOp), BatchOp.run) catch |err| {
                    // The operations already launched write into the caller's buffers, so none may outlive this call.
                    rt.stopBatch(batch, .requeue);
                    if (batch.completed.head != .none) return;
                    return err;
                };
                batch.submitted.head = storage.submission.node.next;
                if (batch.submitted.head == .none) batch.submitted.tail = .none;
                storage.* = .{ .pending = .{
                    .node = .{ .prev = batch.pending.tail, .next = .none },
                    .tag = op.operation,
                    .userdata = @splat(0),
                } };
                storage.pending.userdata[0] = @intFromPtr(fut);
                switch (batch.pending.tail) {
                    .none => batch.pending.head = index,
                    else => |t| batch.storage[t.toIndex()].pending.node.next = index,
                }
                batch.pending.tail = index;
            }

            if (rt.collectBatch(batch, .report) or batch.pending.head == .none) return;

            var w: Wait = .{};
            {
                w.watchCancel(me);
                defer Wait.unwatchCancel(me);
                setBatchAwaiter(batch, &w);
                defer setBatchAwaiter(batch, null);
                w.park(rt, me, timeout);
            }
            if (rt.collectBatch(batch, .report)) return;

            // Timed out or canceled with nothing done.
            rt.stopBatch(batch, .requeue);
            if (batch.completed.head != .none) return;
            if (w.reason == .canceled) try checkCancelOf(me);
            return error.Timeout;
        }

        fn setBatchAwaiter(batch: *Batch, w: ?*Wait) void {
            var it = batch.pending.head;
            while (it != .none) : (it = batch.storage[it.toIndex()].pending.node.next) {
                BatchOp.fiberOf(&batch.storage[it.toIndex()]).task.future.awaiter = w;
            }
        }

        /// What to do with an operation that ended in `error.Canceled`.
        const CanceledOp = enum {
            /// Nothing was canceled, so this can't happen.
            report,
            /// `Batch.cancel`: forget it.
            drop,
            /// A timeout or a cancel request stopped it: submit it again for the next await.
            requeue,
        };

        /// Moves finished operations out of `pending` and returns whether any went to `completed`.
        fn collectBatch(rt: *Wasi3Io, batch: *Batch, canceled: CanceledOp) bool {
            var any = false;
            var it = batch.pending.head;
            while (it != .none) {
                const index = it;
                const storage = &batch.storage[index.toIndex()];
                it = storage.pending.node.next;
                const f = BatchOp.fiberOf(storage);
                if (!f.task.future.done) continue;

                const prev = storage.pending.node.prev;
                const next = storage.pending.node.next;
                switch (prev) {
                    .none => batch.pending.head = next,
                    else => batch.storage[prev.toIndex()].pending.node.next = next,
                }
                switch (next) {
                    .none => batch.pending.tail = prev,
                    else => batch.storage[next.toIndex()].pending.node.prev = prev,
                }
                const operation = BatchOp.of(f).operation;
                const result = BatchOp.resultOf(f);
                rt.freeFiber(f);
                if (result) |r| {
                    switch (batch.completed.tail) {
                        .none => batch.completed.head = index,
                        else => |t| batch.storage[t.toIndex()].completion.node.next = index,
                    }
                    storage.* = .{ .completion = .{ .node = .{ .next = .none }, .result = r } };
                    batch.completed.tail = index;
                    any = true;
                } else |_| switch (canceled) {
                    .report => unreachable,
                    .drop => {
                        const tail = batch.unused.tail;
                        switch (tail) {
                            .none => batch.unused.head = index,
                            else => batch.storage[tail.toIndex()].unused.next = index,
                        }
                        storage.* = .{ .unused = .{ .prev = tail, .next = .none } };
                        batch.unused.tail = index;
                    },
                    .requeue => {
                        switch (batch.submitted.tail) {
                            .none => batch.submitted.head = index,
                            else => |t| batch.storage[t.toIndex()].submission.node.next = index,
                        }
                        storage.* = .{ .submission = .{ .node = .{ .next = .none }, .operation = operation } };
                        batch.submitted.tail = index;
                    },
                }
            }
            return any;
        }

        /// Cancels every pending operation and waits for all of them.
        fn stopBatch(rt: *Wasi3Io, batch: *Batch, canceled: CanceledOp) void {
            var it = batch.pending.head;
            while (it != .none) : (it = batch.storage[it.toIndex()].pending.node.next) {
                const f = BatchOp.fiberOf(&batch.storage[it.toIndex()]);
                if (!f.task.future.done) f.requestCancel();
            }
            while (batch.pending.head != .none) {
                const f = BatchOp.fiberOf(&batch.storage[batch.pending.head.toIndex()]);
                if (!f.task.future.done) {
                    var w: Wait = .{};
                    f.task.future.awaiter = &w;
                    w.suspendUntilPoked();
                }
                _ = rt.collectBatch(batch, canceled);
            }
        }

        fn batchCancel(userdata: ?*anyopaque, batch: *Batch) void {
            fromUserdata(userdata).stopBatch(batch, .drop);
            batch.userdata = null;
        }

        const vtable: StdIo.VTable = blk: {
            var v = StdIo.failing.vtable.*;
            v.crashHandler = crashHandler;
            v.async = async;
            v.concurrent = concurrent;
            v.await = await;
            v.cancel = cancel;
            v.groupAsync = groupAsync;
            v.groupConcurrent = groupConcurrent;
            v.groupAwait = groupAwait;
            v.groupCancel = groupCancel;
            v.recancel = recancel;
            v.swapCancelProtection = swapCancelProtection;
            v.checkCancel = checkCancel;
            v.futexWait = futexWait;
            v.futexWaitUncancelable = futexWaitUncancelable;
            v.futexWake = futexWake;
            v.operate = operate;
            v.batchAwaitAsync = batchAwaitAsync;
            v.batchAwaitConcurrent = batchAwaitConcurrent;
            v.batchCancel = batchCancel;
            v.now = now;
            v.clockResolution = clockResolution;
            v.sleep = sleep;
            v.random = random;
            v.randomSecure = randomSecure;
            v.lockStderr = lockStderr;
            v.tryLockStderr = tryLockStderr;
            v.unlockStderr = unlockStderr;
            installHandles(&v);
            break :blk v;
        };

        const has_fs = @hasDecl(b, "wasi_filesystem_types") and @hasDecl(b, "wasi_filesystem_preopens");
        const has_sockets = @hasDecl(b, "wasi_sockets_types");
        const has_lookup = @hasDecl(b, "wasi_sockets_ip_name_lookup");

        const fst = b.wasi_filesystem_types;
        const fsd = fst.resources.descriptor;
        const skt = b.wasi_sockets_types;
        const tcp = skt.resources.tcp_socket;
        const udp = skt.resources.udp_socket;

        const DescriptorHandle = if (has_fs) fst.types.descriptor else enum(u32) { _ };
        const SocketHandle = if (has_sockets) skt.types.tcp_socket else enum(u32) { _ };
        const DatagramHandle = if (has_sockets) skt.types.udp_socket else enum(u32) { _ };
        const NetCode = if (has_sockets) skt.types.error_code else noreturn;
        const Preopen = struct { DescriptorHandle, []const u8 };

        /// What a `File`, `Dir` or `net.Socket` handle from 3 up refers to.
        /// Like in WASI preview 1, 0 to 2 are stdio and the preopened directories come next, so `Dir.cwd()` is the first preopen.
        const Object = union(enum) {
            descriptor: Descriptor,
            tcp: Tcp,
            listener: Listener,
            udp: DatagramHandle,
        };

        /// A stream and the future that tells how it ended, the way WASI 0.3 hands out data.
        /// Each is null once dropped.
        const Pipe = struct {
            data: ?abi.Stream = null,
            result: ?abi.Future = null,

            /// Drops the data end and keeps the result for whoever reads how the stream ended.
            fn closeData(p: *Pipe, comptime ns: type, comptime dir: Direction) void {
                const data = p.data orelse return;
                p.data = null;
                switch (dir) {
                    .read => ns.stream0.dropReadable(data),
                    .write => ns.stream0.dropWritable(data),
                }
            }

            fn drop(p: *Pipe, comptime ns: type, comptime dir: Direction) void {
                p.closeData(ns, dir);
                if (p.result) |result| ns.future1.dropReadable(result);
                p.result = null;
            }

            /// Reads how the stream ended, as `endVerdict` describes.
            /// A canceled wait keeps the result for the next try.
            fn verdict(p: *Pipe, rt: *Wasi3Io, comptime ns: type, end: ?*EndSignal) Cancelable!?@FieldType(ns.future1.T, "err") {
                const failure = try rt.endVerdict(ns.future1, p.result.?, end);
                p.result = null;
                return failure;
            }
        };

        const Descriptor = struct {
            handle: DescriptorHandle,
            /// Where streaming reads and writes go, like a POSIX file offset.
            offset: u64 = 0,
            /// Preopens live as long as the runtime, so closing one does nothing.
            preopen: bool = false,
            listing: ?Listing = null,
            /// Streaming reads, writes and seeks share `offset`, so they take turns.
            /// Positional I/O doesn't need to.
            streaming: Gate = .{},
            /// Guards `listing`, since only one copy at a time may read from it.
            listing_gate: Gate = .{},
        };

        /// An open `read-directory` stream, with the entries read ahead of what `Dir.Reader` has consumed.
        const Listing = struct {
            /// Its result is read once the entries run out, to tell a complete listing from a failed one.
            entries: Pipe,
            names: std.ArrayList(u8) = .empty,
            items: std.ArrayList(Item) = .empty,
            next: usize = 0,

            const Item = struct { kind: File.Kind, start: usize, len: usize };
        };

        /// A connected TCP socket.
        const Tcp = struct {
            socket: SocketHandle,
            /// Open from the start, so a shutdown before any read still reaches the host.
            /// Once the host closes the data, the next read with nothing to return reads why.
            rx: Pipe = .{},
            /// Started by the first write or shutdown.
            tx: Pipe = .{},
            /// Reads are over: the peer finished, the connection failed, or the receive side was shut down.
            rx_end: EndSignal = .{},
            send: Send = .open,
            reading: Gate = .{},
            writing: Gate = .{},

            const Send = enum {
                open,
                /// The host stopped taking data on its own, so a write with nothing else to report reads why.
                broken,
                /// A shutdown came while a write held the gate, so the writer finishes it as it lets go.
                shutdown_pending,
                /// Writes fail at once.
                /// The verdict is left for the next shutdown to read, and closing drops it.
                shut_down,
            };
        };

        const Listener = struct {
            socket: SocketHandle,
            /// Null once the host closes it, since reading it again would trap.
            incoming: ?abi.Stream,
            accepting: Gate = .{},
        };

        const Table = struct {
            /// `slots[i]` backs handle `i + 3`.
            slots: std.ArrayList(?*Object) = .empty,
            /// The preopened directories in handle order, to resolve absolute paths against.
            preopens: []Preopen = &.{},
            loaded: bool = false,
        };

        const Stdio = struct {
            /// Started by the first read.
            stdin: ?Pipe = null,
            stdin_gate: Gate = .{},
            stdout: Output = .{},
            stderr: Output = .{},
            /// Whether each of the three handles is a terminal, once asked.
            tty: [3]?bool = @splat(null),

            const Output = struct {
                /// The result is read once the host stops taking output, to find out why.
                pipe: Pipe = .{},
                /// Why the host stopped taking output; every later write reports it.
                failure: ?Failure = null,
                gate: Gate = .{},

                const Failure = enum { io, pipe };
            };
        };

        fn deinitHandles(rt: *Wasi3Io) void {
            if (@hasDecl(b, "wasi_cli_stdin")) if (rt.stdio.stdin) |*in| in.drop(b.wasi_cli_stdin.intrinsics_read_via_stream, .read);
            inline for (.{ "stdout", "stderr" }) |name| if (@hasDecl(b, "wasi_cli_" ++ name)) {
                const out = &@field(rt.stdio, name).pipe;
                const ns = @field(b, "wasi_cli_" ++ name).intrinsics_write_via_stream;
                const was_open = out.data != null;
                out.closeData(ns, .write);
                // Waiting for the verdict of a stream that was still open gives the host time to flush it.
                if (was_open) _ = rt.awaitFuture(ns.future1, out.result.?, null, null);
                out.drop(ns, .write);
            };
            for (rt.table.slots.items, 3..) |slot, handle| {
                if (slot == null) continue;
                if (slot.?.* == .descriptor) slot.?.descriptor.preopen = false;
                rt.closeHandle(@intCast(handle));
            }
            rt.table.slots.deinit(rt.gpa);
            for (rt.table.preopens) |p| rt.gpa.free(p[1]);
            rt.gpa.free(rt.table.preopens);
        }

        fn loadTable(rt: *Wasi3Io) Allocator.Error!void {
            if (rt.table.loaded) return;
            if (has_fs) {
                const dirs = b.wasi_filesystem_preopens.get_directories();
                defer abi.realloc_state.releaseValue(dirs);
                // All or nothing: a failed load leaves the table as it was, so the next attempt starts over with fresh handles.
                errdefer for (dirs) |d| fsd.drop(d[0]);
                const list = try rt.gpa.alloc(Preopen, dirs.len);
                errdefer rt.gpa.free(list);
                assert(rt.table.slots.items.len == 0);
                try rt.table.slots.ensureUnusedCapacity(rt.gpa, dirs.len);
                errdefer {
                    for (rt.table.slots.items, list[0..rt.table.slots.items.len]) |obj, p| {
                        rt.gpa.destroy(obj.?);
                        rt.gpa.free(p[1]);
                    }
                    rt.table.slots.clearRetainingCapacity();
                }
                for (dirs, list) |d, *p| {
                    const name = try rt.gpa.dupe(u8, d[1]);
                    const obj = rt.gpa.create(Object) catch |err| {
                        rt.gpa.free(name);
                        return err;
                    };
                    obj.* = .{ .descriptor = .{ .handle = d[0], .preopen = true } };
                    p.* = .{ d[0], name };
                    rt.table.slots.appendAssumeCapacity(obj);
                }
                rt.table.preopens = list;
            }
            rt.table.loaded = true;
        }

        fn objectAt(rt: *Wasi3Io, handle: File.Handle) ?*Object {
            if (handle < 3) return null;
            rt.loadTable() catch return null;
            const i: usize = @intCast(handle - 3);
            if (i >= rt.table.slots.items.len) return null;
            return rt.table.slots.items[i];
        }

        fn payloadAt(rt: *Wasi3Io, handle: File.Handle, comptime tag: std.meta.Tag(Object)) ?*@FieldType(Object, @tagName(tag)) {
            const obj = rt.objectAt(handle) orelse return null;
            return if (obj.* == tag) &@field(obj, @tagName(tag)) else null;
        }

        /// Gives `value` the lowest free handle, as POSIX does.
        fn addObject(rt: *Wasi3Io, value: Object) Allocator.Error!File.Handle {
            try rt.loadTable();
            const obj = try rt.gpa.create(Object);
            obj.* = value;
            for (rt.table.slots.items, 3..) |*slot, handle| {
                if (slot.* != null) continue;
                slot.* = obj;
                return @intCast(handle);
            }
            rt.table.slots.append(rt.gpa, obj) catch |err| {
                rt.gpa.destroy(obj);
                return err;
            };
            return @intCast(rt.table.slots.items.len + 2);
        }

        fn closeHandle(rt: *Wasi3Io, handle: File.Handle) void {
            const obj = rt.objectAt(handle) orelse return;
            switch (obj.*) {
                .descriptor => |*d| {
                    if (!has_fs) unreachable;
                    if (d.preopen) return;
                    rt.closeListing(d);
                    fsd.drop(d.handle);
                },
                .tcp => |*t| {
                    if (!has_sockets) unreachable;
                    closeTcp(t);
                },
                .listener => |l| {
                    if (!has_sockets) unreachable;
                    if (l.incoming) |incoming| tcp.intrinsics_listen.stream0.dropReadable(incoming);
                    tcp.drop(l.socket);
                },
                .udp => |u| {
                    if (!has_sockets) unreachable;
                    udp.drop(u);
                },
            }
            rt.table.slots.items[@intCast(handle - 3)] = null;
            rt.gpa.destroy(obj);
        }

        const Target = struct { dir: DescriptorHandle, path: []const u8 };

        /// Absolute paths are resolved against the longest matching preopen, like wasi-libc does, and relative ones against `dir`.
        fn resolve(rt: *Wasi3Io, comptime E: type, dir: Dir, sub_path: []const u8) E!Target {
            rt.loadTable() catch return pickError(E, &.{"SystemResources"});
            if (Dir.path.isAbsolutePosix(sub_path)) {
                const index, const rel = common.resolvePreopen(rt.table.preopens, sub_path) catch
                    return noCapability(E);
                return .{ .dir = rt.table.preopens[index][0], .path = rel };
            }
            const d = rt.payloadAt(dir.handle, .descriptor) orelse return noCapability(E);
            return .{ .dir = d.handle, .path = if (sub_path.len == 0) "." else sub_path };
        }

        /// For a handle that isn't an open directory, or an absolute path outside every preopen.
        /// Either way, the component wasn't given access.
        fn noCapability(comptime E: type) E {
            return pickError(E, &.{ "AccessDenied", "PermissionDenied", "FileNotFound" });
        }

        fn systemResources(comptime E: type) E {
            return pickError(E, &.{ "SystemResources", "ProcessFdQuotaExceeded" });
        }

        /// Starts an async-lowered import with `call.start(args...)` and waits for the subtask, which a cancel request can interrupt.
        /// A pending cancel request is reported before the call starts, so a canceled task never begins a new side effect.
        /// Only read `call.result()` after this succeeds.
        fn invoke(rt: *Wasi3Io, call: anytype, args: anytype) Cancelable!void {
            try checkCancelOf(currentFiber());
            const started = @call(.auto, @TypeOf(call.*).start, .{call} ++ args);
            switch (rt.awaitCall(started, null)) {
                .returned => {},
                // Without a deadline, only a cancel request stops a call.
                .canceled, .timed_out => {
                    try checkCancelOf(currentFiber());
                    unreachable;
                },
            }
        }

        /// Runs a descriptor method as a cancelable subtask and turns its error code into `E`.
        fn fsCall(rt: *Wasi3Io, comptime E: type, comptime method: type, args: anytype) E!@FieldType(method.Call.Result, "ok") {
            var call: method.Call = .{};
            try rt.invoke(&call, args);
            return switch (call.result()) {
                .ok => |value| value,
                .err => |code| fsError(E, code),
            };
        }

        fn pathFlags(follow: bool) fst.types.path_flags {
            return .{ .symlink_follow = follow };
        }

        const FsCode = fst.types.error_code;

        fn fsError(comptime E: type, code: FsCode) E {
            abi.realloc_state.releaseValue(code);
            return switch (code) {
                inline else => |_, tag| pickError(E, comptime fsErrorNames(tag)),
            };
        }

        fn fsErrorNames(comptime tag: std.meta.Tag(FsCode)) []const []const u8 {
            return switch (tag) {
                .access => &.{ "AccessDenied", "PermissionDenied" },
                .not_permitted => &.{ "PermissionDenied", "AccessDenied" },
                .bad_descriptor => &.{ "NotOpenForReading", "NotOpenForWriting", "AccessDenied" },
                .busy => &.{ "DeviceBusy", "FileBusy" },
                .text_file_busy => &.{ "FileBusy", "DeviceBusy" },
                .quota => &.{ "DiskQuota", "NoSpaceLeft" },
                .exist => &.{"PathAlreadyExists"},
                .file_too_large, .overflow => &.{"FileTooBig"},
                .illegal_byte_sequence => &.{ "BadPathName", "InvalidUtf8" },
                .invalid => &.{ "BadPathName", "InvalidArgument" },
                .in_progress, .already => &.{"WouldBlock"},
                .io => &.{ "InputOutput", "FileSystem" },
                .is_directory => &.{"IsDir"},
                .loop => &.{"SymLinkLoop"},
                .too_many_links => &.{"LinkQuotaExceeded"},
                .name_too_long => &.{"NameTooLong"},
                .no_device, .no_such_device => &.{"NoDevice"},
                .no_entry => &.{"FileNotFound"},
                .insufficient_memory, .no_lock => &.{"SystemResources"},
                .insufficient_space => &.{"NoSpaceLeft"},
                .not_directory => &.{"NotDir"},
                .not_empty => &.{"DirNotEmpty"},
                .unsupported => &.{ "OperationUnsupported", "FileLocksUnsupported" },
                .no_tty => &.{"NotTerminalDevice"},
                .pipe => &.{"BrokenPipe"},
                .read_only => &.{ "ReadOnlyFileSystem", "AccessDenied" },
                .invalid_seek => &.{"Unseekable"},
                .cross_device => &.{ "RenameAcrossMountPoints", "NotSameFileSystem" },
                .deadlock, .interrupted, .message_size, .not_recoverable, .other => &.{},
            };
        }

        fn kindOf(t: fst.types.descriptor_type) File.Kind {
            return switch (t) {
                .block_device => .block_device,
                .character_device => .character_device,
                .directory => .directory,
                .fifo => .named_pipe,
                .symbolic_link => .sym_link,
                .regular_file => .file,
                .socket => .unix_domain_socket,
                .other => .unknown,
            };
        }

        fn timestampOf(t: ?b.wasi_clocks_system_clock.types.instant) ?StdIo.Timestamp {
            const i = t orelse return null;
            return .fromNanoseconds(@as(i96, i.seconds) * std.time.ns_per_s + i.nanoseconds);
        }

        fn instantOf(t: StdIo.Timestamp) b.wasi_clocks_system_clock.types.instant {
            const ns = t.toNanoseconds();
            return .{
                .seconds = @intCast(@divFloor(ns, std.time.ns_per_s)),
                .nanoseconds = @intCast(@mod(ns, std.time.ns_per_s)),
            };
        }

        fn newTimestamp(t: File.SetTimestamp) fst.types.new_timestamp {
            return switch (t) {
                .unchanged => .no_change,
                .now => .now,
                .new => |ts| .{ .timestamp = instantOf(ts) },
            };
        }

        /// WASI has no inode numbers, so the metadata hash stands in for one.
        /// The same file always gets the same hash, and different files almost certainly don't.
        fn statOf(s: fst.types.descriptor_stat, hash: ?fst.types.metadata_hash_value) File.Stat {
            const zero: StdIo.Timestamp = .fromNanoseconds(0);
            return .{
                .inode = if (hash) |h| h.lower else 0,
                .nlink = s.link_count,
                .size = s.size,
                .permissions = .default_file,
                .kind = kindOf(s.type),
                .atime = timestampOf(s.data_access_timestamp),
                .mtime = timestampOf(s.data_modification_timestamp) orelse zero,
                .ctime = timestampOf(s.status_change_timestamp) orelse zero,
                .block_size = 1,
            };
        }

        fn firstBuffer(data: []const []u8) ?[]u8 {
            for (data) |d| {
                if (d.len != 0) return d;
            }
            return null;
        }

        fn stdinRead(rt: *Wasi3Io, comptime E: type, buf: []u8) (E || Cancelable)!usize {
            if (!@hasDecl(b, "wasi_cli_stdin")) return 0;
            try rt.stdio.stdin_gate.enter();
            defer rt.stdio.stdin_gate.leave();
            const ns = b.wasi_cli_stdin.intrinsics_read_via_stream;
            const in = if (rt.stdio.stdin) |*s| s else in: {
                const pair = b.wasi_cli_stdin.read_via_stream();
                rt.stdio.stdin = .{ .data = pair[0], .result = pair[1] };
                break :in &rt.stdio.stdin.?;
            };
            if (in.data) |data| {
                const r = try rt.copyBytes(ns.stream0, .read, data, buf);
                if (!r.closed) return r.n;
                in.closeData(ns, .read);
                if (r.n != 0) return r.n;
            }
            if (in.result == null) return 0;
            const failure = try in.verdict(rt, ns, null);
            // std's read errors have nothing closer than InputOutput for any of the CLI error codes.
            if (failure != null) return pickError(E, &.{"InputOutput"});
            return 0;
        }

        /// Writes to stdout or stderr through one `write-via-stream` call kept open for the runtime's lifetime.
        fn stdioWrite(rt: *Wasi3Io, comptime E: type, comptime name: []const u8, header: []const u8, data: []const []const u8, splat: usize) (E || Cancelable)!usize {
            if (!@hasDecl(b, "wasi_cli_" ++ name)) return pickError(E, &.{"NotOpenForWriting"});
            const iface = @field(b, "wasi_cli_" ++ name);
            const ns = iface.intrinsics_write_via_stream;
            const out = &@field(rt.stdio, name);
            try out.gate.enter();
            defer out.gate.leave();
            if (out.failure) |failure| return outputError(E, failure);
            if (out.pipe.data == null and out.pipe.result != null) return outputError(E, try rt.outputFailure(ns, out));
            const stream = out.pipe.data orelse stream: {
                const ends = ns.stream0.new();
                out.pipe = .{ .data = ends.writable, .result = iface.write_via_stream(ends.readable) };
                break :stream ends.writable;
            };
            const sent = rt.sendAll(ns.stream0, stream, header, data, splat);
            if (sent.closed) {
                // The host stopped reading, and its verdict says why: now if there is nothing else to report, or at the next write.
                out.pipe.closeData(ns, .write);
                if (sent.n == 0 and !sent.canceled) return outputError(E, try rt.outputFailure(ns, out));
            }
            return sent.finish(E);
        }

        fn outputFailure(rt: *Wasi3Io, comptime ns: type, out: *Stdio.Output) Cancelable!Stdio.Output.Failure {
            const code = try out.pipe.verdict(rt, ns, null);
            out.failure = if ((code orelse .pipe) == .pipe) .pipe else .io;
            return out.failure.?;
        }

        fn outputError(comptime E: type, failure: Stdio.Output.Failure) E {
            return switch (failure) {
                .io => pickError(E, &.{"InputOutput"}),
                .pipe => pickError(E, &.{"BrokenPipe"}),
            };
        }

        const Sent = struct {
            n: usize = 0,
            /// The reader went away.
            closed: bool = false,
            canceled: bool = false,

            /// Returns the count if anything went through, and the reason it stopped otherwise.
            fn finish(sent: Sent, comptime E: type) (E || Cancelable)!usize {
                if (sent.n == 0) {
                    if (sent.canceled) return error.Canceled;
                    if (sent.closed) return pickError(E, &.{ "BrokenPipe", "ConnectionResetByPeer" });
                    return 0;
                }
                // The failed copy already acknowledged the cancel request, so re-arm it for the next call to report.
                if (sent.canceled) recancel(null);
                return sent.n;
            }
        };

        /// The size of a splatted write, saturating so a huge splat count can't overflow.
        /// Also returns the write's only non-empty piece if it has just one, which can then go out without a copy.
        fn measure(header: []const u8, data: []const []const u8, splat: usize) struct { usize, ?[]const u8 } {
            var len = header.len;
            var last = header;
            if (data.len != 0) {
                for (data[0 .. data.len - 1]) |piece| {
                    len +|= piece.len;
                    if (piece.len != 0) last = piece;
                }
                const pattern = data[data.len - 1];
                len +|= pattern.len *| splat;
                if (pattern.len != 0 and splat != 0) last = pattern;
            }
            return .{ len, if (len == last.len) last else null };
        }

        /// Sends `header`, then `data` with the last slice repeated `splat` times, as `Writer.writeSplat` describes.
        /// Stops at the first short write so the count stays exact.
        fn sendAll(rt: *Wasi3Io, comptime ns: type, stream: abi.Stream, header: []const u8, data: []const []const u8, splat: usize) Sent {
            var sent: Sent = .{};
            const len, const only = measure(header, data, splat);
            if (only) |piece| {
                _ = rt.sendPiece(ns, stream, piece, &sent);
                return sent;
            }
            // Small writes are gathered into one stream copy, and so are repeats of a short pattern.
            var buf: [2048]u8 = undefined;
            if (len <= buf.len) {
                var w: StdIo.Writer = .fixed(&buf);
                _ = w.writeSplatHeader(header, data, splat) catch unreachable;
                _ = rt.sendPiece(ns, stream, w.buffered(), &sent);
                return sent;
            }
            if (!rt.sendPiece(ns, stream, header, &sent)) return sent;
            for (data[0 .. data.len - 1]) |piece| {
                if (!rt.sendPiece(ns, stream, piece, &sent)) return sent;
            }
            const pattern = data[data.len - 1];
            if (pattern.len == 0 or splat == 0) return sent;
            const per_chunk = @min(splat, buf.len / pattern.len);
            if (per_chunk <= 1) {
                for (0..splat) |_| if (!rt.sendPiece(ns, stream, pattern, &sent)) return sent;
                return sent;
            }
            for (0..per_chunk) |i| @memcpy(buf[i * pattern.len ..][0..pattern.len], pattern);
            var left = splat;
            while (left != 0) {
                const count = @min(left, per_chunk);
                if (!rt.sendPiece(ns, stream, buf[0 .. count * pattern.len], &sent)) return sent;
                left -= count;
            }
            return sent;
        }

        fn sendPiece(rt: *Wasi3Io, comptime ns: type, stream: abi.Stream, piece: []const u8, sent: *Sent) bool {
            var rest = piece;
            while (rest.len != 0) {
                const r = rt.copyBytes(ns, .write, stream, rest) catch {
                    sent.canceled = true;
                    return false;
                };
                sent.n += r.n;
                rest = rest[r.n..];
                if (r.closed) {
                    sent.closed = true;
                    return false;
                }
            }
            return true;
        }

        /// Reads at `offset` through a fresh `read-via-stream`.
        /// Returns 0 at end of file.
        fn readAt(rt: *Wasi3Io, comptime E: type, d: *Descriptor, buf: []u8, offset: u64) (E || Cancelable)!usize {
            const ns = fsd.intrinsics_read_via_stream;
            const pair = fsd.read_via_stream(d.handle, offset);
            const r = rt.copyBytes(ns.stream0, .read, pair[0], buf) catch |err| {
                ns.stream0.dropReadable(pair[0]);
                ns.future1.dropReadable(pair[1]);
                return err;
            };
            ns.stream0.dropReadable(pair[0]);
            if (r.n != 0) {
                ns.future1.dropReadable(pair[1]);
                return r.n;
            }
            const failure = rt.endVerdict(ns.future1, pair[1], null) catch |err| {
                ns.future1.dropReadable(pair[1]);
                return err;
            };
            if (failure) |code| return fsError(E, code);
            return 0;
        }

        /// Writes at `offset` and waits until the host reports the outcome.
        /// A host may take bytes before it stores them, and its verdict doesn't say how many it stored.
        /// So the count is only reported once the host confirms the write, and an error or a cancel request otherwise, even if some bytes landed.
        /// Writing them again at the same offset is harmless.
        fn writeAt(rt: *Wasi3Io, comptime E: type, d: *Descriptor, offset: u64, header: []const u8, data: []const []const u8, splat: usize) (E || Cancelable)!usize {
            const ns = fsd.intrinsics_write_via_stream;
            const ends = ns.stream0.new();
            const result = fsd.write_via_stream(d.handle, ends.readable, offset);
            const sent = rt.sendAll(ns.stream0, ends.writable, header, data, splat);
            ns.stream0.dropWritable(ends.writable);
            if (sent.canceled) {
                // The canceled copy already acknowledged the request.
                ns.future1.dropReadable(result);
                return error.Canceled;
            }
            const me = currentFiber();
            const verdict = rt.awaitFuture(ns.future1, result, me, null);
            ns.future1.dropReadable(result);
            const value = verdict orelse {
                try checkCancelOf(me);
                return pickError(E, &.{"InputOutput"});
            };
            if (verdictOf(ns.future1, value)) |code| return fsError(E, code);
            return sent.finish(E);
        }

        fn fileReadStreaming(rt: *Wasi3Io, file: File, data: []const []u8) (StdIo.Operation.FileReadStreaming.Error || Cancelable)!usize {
            const E = StdIo.Operation.FileReadStreaming.Error;
            const buf = firstBuffer(data) orelse return 0;
            const n = switch (file.handle) {
                0 => try rt.stdinRead(E, buf),
                1, 2 => return error.NotOpenForReading,
                else => n: {
                    const obj = rt.objectAt(file.handle) orelse return error.NotOpenForReading;
                    switch (obj.*) {
                        .descriptor => |*d| {
                            if (!has_fs) unreachable;
                            try d.streaming.enter();
                            defer d.streaming.leave();
                            const n = try rt.readAt(E, d, buf, d.offset);
                            d.offset += n;
                            break :n n;
                        },
                        .tcp => |*t| {
                            if (!has_sockets) unreachable;
                            break :n try rt.tcpRead(E, t, buf);
                        },
                        .listener, .udp => return error.NotOpenForReading,
                    }
                },
            };
            if (n == 0) return error.EndOfStream;
            return n;
        }

        fn fileWriteStreaming(rt: *Wasi3Io, file: File, header: []const u8, data: []const []const u8, splat: usize) (StdIo.Operation.FileWriteStreaming.Error || Cancelable)!usize {
            const E = StdIo.Operation.FileWriteStreaming.Error;
            switch (file.handle) {
                0 => return error.NotOpenForWriting,
                1 => return rt.stdioWrite(E, "stdout", header, data, splat),
                2 => return rt.stdioWrite(E, "stderr", header, data, splat),
                else => {
                    const obj = rt.objectAt(file.handle) orelse return error.NotOpenForWriting;
                    switch (obj.*) {
                        .descriptor => |*d| {
                            if (!has_fs) unreachable;
                            try d.streaming.enter();
                            defer d.streaming.leave();
                            const n = try rt.writeAt(E, d, d.offset, header, data, splat);
                            d.offset += n;
                            return n;
                        },
                        .tcp => |*t| {
                            if (!has_sockets) unreachable;
                            return rt.tcpWrite(E, t, header, data, splat);
                        },
                        .listener, .udp => return error.NotOpenForWriting,
                    }
                },
            }
        }

        fn fileReadPositional(userdata: ?*anyopaque, file: File, data: []const []u8, offset: u64) File.ReadPositionalError!usize {
            const rt = fromUserdata(userdata);
            if (file.handle <= 2) return error.Unseekable;
            const obj = rt.objectAt(file.handle) orelse return error.NotOpenForReading;
            const d = switch (obj.*) {
                .descriptor => |*d| d,
                .tcp, .listener, .udp => return error.Unseekable,
            };
            if (!has_fs) unreachable;
            const buf = firstBuffer(data) orelse return 0;
            return rt.readAt(File.ReadPositionalError, d, buf, offset);
        }

        fn fileWritePositional(userdata: ?*anyopaque, file: File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) File.WritePositionalError!usize {
            const rt = fromUserdata(userdata);
            if (file.handle <= 2) return error.Unseekable;
            const obj = rt.objectAt(file.handle) orelse return error.NotOpenForWriting;
            const d = switch (obj.*) {
                .descriptor => |*d| d,
                .tcp, .listener, .udp => return error.Unseekable,
            };
            if (!has_fs) unreachable;
            return rt.writeAt(File.WritePositionalError, d, offset, header, data, splat);
        }

        fn fileSeekBy(userdata: ?*anyopaque, file: File, relative_offset: i64) File.SeekError!void {
            const d = fromUserdata(userdata).payloadAt(file.handle, .descriptor) orelse return error.Unseekable;
            try d.streaming.enter();
            defer d.streaming.leave();
            const target = @as(i128, d.offset) + relative_offset;
            if (target < 0 or target > std.math.maxInt(u64)) return error.Unseekable;
            d.offset = @intCast(target);
        }

        fn fileSeekTo(userdata: ?*anyopaque, file: File, absolute_offset: u64) File.SeekError!void {
            const d = fromUserdata(userdata).payloadAt(file.handle, .descriptor) orelse return error.Unseekable;
            try d.streaming.enter();
            defer d.streaming.leave();
            d.offset = absolute_offset;
        }

        fn descriptorStat(rt: *Wasi3Io, comptime E: type, handle: DescriptorHandle) E!File.Stat {
            return rt.statWithHash(E, fsd.intrinsics_stat, fsd.intrinsics_metadata_hash, .{handle});
        }

        fn statWithHash(rt: *Wasi3Io, comptime E: type, comptime stat: type, comptime hash: type, args: anytype) E!File.Stat {
            const s = try rt.fsCall(E, stat, args);
            defer abi.realloc_state.releaseValue(s);
            var hash_call: hash.Call = .{};
            try rt.invoke(&hash_call, args);
            return statOf(s, switch (hash_call.result()) {
                .ok => |h| h,
                .err => |code| no_hash: {
                    abi.realloc_state.releaseValue(code);
                    break :no_hash null;
                },
            });
        }

        fn fileStat(userdata: ?*anyopaque, file: File) File.StatError!File.Stat {
            const rt = fromUserdata(userdata);
            if (file.handle <= 2) return .{
                .inode = 0,
                .nlink = 1,
                .size = 0,
                .permissions = .default_file,
                .kind = .character_device,
                .atime = null,
                .mtime = .fromNanoseconds(0),
                .ctime = .fromNanoseconds(0),
                .block_size = 1,
            };
            const d = rt.payloadAt(file.handle, .descriptor) orelse return error.AccessDenied;
            return rt.descriptorStat(File.StatError, d.handle);
        }

        fn fileLength(userdata: ?*anyopaque, file: File) File.LengthError!u64 {
            const rt = fromUserdata(userdata);
            const d = rt.payloadAt(file.handle, .descriptor) orelse return error.Streaming;
            const s = try rt.fsCall(File.LengthError, fsd.intrinsics_stat, .{d.handle});
            abi.realloc_state.releaseValue(s);
            return s.size;
        }

        fn fileSync(userdata: ?*anyopaque, file: File) File.SyncError!void {
            const rt = fromUserdata(userdata);
            const d = rt.payloadAt(file.handle, .descriptor) orelse return;
            return rt.fsCall(File.SyncError, fsd.intrinsics_sync, .{d.handle});
        }

        fn fileSetLength(userdata: ?*anyopaque, file: File, length: u64) File.SetLengthError!void {
            const rt = fromUserdata(userdata);
            const d = rt.payloadAt(file.handle, .descriptor) orelse return error.NonResizable;
            return rt.fsCall(File.SetLengthError, fsd.intrinsics_set_size, .{ d.handle, length });
        }

        fn fileSetTimestamps(userdata: ?*anyopaque, file: File, options: File.SetTimestampsOptions) File.SetTimestampsError!void {
            const rt = fromUserdata(userdata);
            const d = rt.payloadAt(file.handle, .descriptor) orelse return error.AccessDenied;
            return rt.fsCall(File.SetTimestampsError, fsd.intrinsics_set_times, .{ d.handle, newTimestamp(options.access_timestamp), newTimestamp(options.modify_timestamp) });
        }

        /// WASI has no owners or permission bits to change.
        fn fileSetPermissions(userdata: ?*anyopaque, file: File, permissions: File.Permissions) File.SetPermissionsError!void {
            _ = userdata;
            _ = file;
            _ = permissions;
            return error.PermissionDenied;
        }

        fn fileSetOwner(userdata: ?*anyopaque, file: File, owner: ?File.Uid, group: ?File.Gid) File.SetOwnerError!void {
            _ = userdata;
            _ = file;
            _ = owner;
            _ = group;
            return error.PermissionDenied;
        }

        fn dirSetPermissions(userdata: ?*anyopaque, dir: Dir, permissions: Dir.Permissions) Dir.SetPermissionsError!void {
            _ = userdata;
            _ = dir;
            _ = permissions;
            return error.PermissionDenied;
        }

        fn dirSetFilePermissions(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, permissions: File.Permissions, options: Dir.SetFilePermissionsOptions) Dir.SetFilePermissionsError!void {
            _ = userdata;
            _ = dir;
            _ = sub_path;
            _ = permissions;
            _ = options;
            return error.PermissionDenied;
        }

        fn dirSetOwner(userdata: ?*anyopaque, dir: Dir, owner: ?File.Uid, group: ?File.Gid) Dir.SetOwnerError!void {
            _ = userdata;
            _ = dir;
            _ = owner;
            _ = group;
            return error.PermissionDenied;
        }

        fn dirSetFileOwner(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, owner: ?File.Uid, group: ?File.Gid, options: Dir.SetFileOwnerOptions) Dir.SetFileOwnerError!void {
            _ = userdata;
            _ = dir;
            _ = sub_path;
            _ = owner;
            _ = group;
            _ = options;
            return error.PermissionDenied;
        }

        fn fileUnlock(userdata: ?*anyopaque, file: File) void {
            _ = userdata;
            _ = file;
        }

        fn fileRealPath(userdata: ?*anyopaque, file: File, out_buffer: []u8) File.RealPathError!usize {
            _ = userdata;
            _ = file;
            _ = out_buffer;
            return error.OperationUnsupported;
        }

        fn dirRealPath(userdata: ?*anyopaque, dir: Dir, out_buffer: []u8) Dir.RealPathError!usize {
            _ = userdata;
            _ = dir;
            _ = out_buffer;
            return error.OperationUnsupported;
        }

        fn dirRealPathFile(userdata: ?*anyopaque, dir: Dir, path_name: []const u8, out_buffer: []u8) Dir.RealPathFileError!usize {
            _ = userdata;
            _ = dir;
            _ = path_name;
            _ = out_buffer;
            return error.OperationUnsupported;
        }

        fn fileClose(userdata: ?*anyopaque, files: []const File) void {
            const rt = fromUserdata(userdata);
            for (files) |f| rt.closeHandle(f.handle);
        }

        fn dirClose(userdata: ?*anyopaque, dirs: []const Dir) void {
            const rt = fromUserdata(userdata);
            for (dirs) |d| rt.closeHandle(d.handle);
        }

        fn openAt(rt: *Wasi3Io, comptime E: type, t: Target, follow: bool, open: fst.types.open_flags, flags: fst.types.descriptor_flags) E!DescriptorHandle {
            return switch (try rt.openAtRaw(t, follow, open, flags)) {
                .ok => |handle| handle,
                .err => |code| fsError(E, code),
            };
        }

        fn openAtRaw(rt: *Wasi3Io, t: Target, follow: bool, open: fst.types.open_flags, flags: fst.types.descriptor_flags) Cancelable!fsd.intrinsics_open_at.Call.Result {
            var call: fsd.intrinsics_open_at.Call = .{};
            try rt.invoke(&call, .{ t.dir, pathFlags(follow), t.path, open, flags });
            return call.result();
        }

        fn adoptDescriptor(rt: *Wasi3Io, comptime E: type, handle: DescriptorHandle) E!File.Handle {
            return rt.addObject(.{ .descriptor = .{ .handle = handle } }) catch {
                fsd.drop(handle);
                return systemResources(E);
            };
        }

        fn openDirectory(rt: *Wasi3Io, comptime E: type, dir: Dir, sub_path: []const u8, options: Dir.OpenOptions) E!Dir {
            const t = try rt.resolve(E, dir, sub_path);
            const open: fst.types.open_flags = .{ .create = false, .directory = true, .exclusive = false, .truncate = false };
            const writable: fst.types.descriptor_flags = .{
                .read = true,
                .write = false,
                .file_integrity_sync = false,
                .data_integrity_sync = false,
                .requested_write_sync = false,
                .mutate_directory = true,
            };
            // Ask for permission to change the directory, which creating files in it needs, and settle for read-only if the host refuses.
            const handle = switch (try rt.openAtRaw(t, options.follow_symlinks, open, writable)) {
                .ok => |handle| handle,
                .err => |code| switch (code) {
                    .access, .not_permitted, .read_only => retry: {
                        var read_only = writable;
                        read_only.mutate_directory = false;
                        break :retry try rt.openAt(E, t, options.follow_symlinks, open, read_only);
                    },
                    else => return fsError(E, code),
                },
            };
            return .{ .handle = try rt.adoptDescriptor(E, handle) };
        }

        fn dirOpenDir(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, options: Dir.OpenOptions) Dir.OpenError!Dir {
            return fromUserdata(userdata).openDirectory(Dir.OpenError, dir, sub_path, options);
        }

        fn dirOpenFile(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, options: Dir.OpenFileOptions) File.OpenError!File {
            const rt = fromUserdata(userdata);
            if (options.lock != .none) return error.FileLocksUnsupported;
            const t = try rt.resolve(File.OpenError, dir, sub_path);
            const flags: fst.types.descriptor_flags = .{
                .read = !options.path_only and options.isRead(),
                .write = !options.path_only and options.isWrite(),
                .file_integrity_sync = false,
                .data_integrity_sync = false,
                .requested_write_sync = false,
                .mutate_directory = false,
            };
            const open: fst.types.open_flags = .{ .create = false, .directory = false, .exclusive = false, .truncate = false };
            const handle = try rt.openAt(File.OpenError, t, options.follow_symlinks, open, flags);
            if (!options.allow_directory) {
                const kind = rt.fsCall(File.OpenError, fsd.intrinsics_get_type, .{handle}) catch |err| {
                    fsd.drop(handle);
                    return err;
                };
                defer abi.realloc_state.releaseValue(kind);
                if (kindOf(kind) == .directory) {
                    fsd.drop(handle);
                    return error.IsDir;
                }
            }
            return .{ .handle = try rt.adoptDescriptor(File.OpenError, handle), .flags = .{ .nonblocking = false } };
        }

        fn createFile(rt: *Wasi3Io, dir: Dir, sub_path: []const u8, options: Dir.CreateFileOptions) File.OpenError!File {
            if (options.lock != .none) return error.FileLocksUnsupported;
            const t = try rt.resolve(File.OpenError, dir, sub_path);
            const flags: fst.types.descriptor_flags = .{
                .read = options.read,
                .write = true,
                .file_integrity_sync = false,
                .data_integrity_sync = false,
                .requested_write_sync = false,
                .mutate_directory = false,
            };
            const open: fst.types.open_flags = .{
                .create = true,
                .directory = false,
                .exclusive = options.exclusive,
                .truncate = options.truncate,
            };
            // Like O_EXCL, an exclusive create fails on a symlink rather than creating its target.
            const handle = try rt.openAt(File.OpenError, t, !options.exclusive, open, flags);
            return .{ .handle = try rt.adoptDescriptor(File.OpenError, handle), .flags = .{ .nonblocking = false } };
        }

        fn dirCreateFile(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, options: Dir.CreateFileOptions) File.OpenError!File {
            return fromUserdata(userdata).createFile(dir, sub_path, options);
        }

        /// Creates a uniquely named temporary file next to the destination, the same portable way std does without `O_TMPFILE`.
        fn dirCreateFileAtomic(userdata: ?*anyopaque, dir: Dir, dest_path: []const u8, options: Dir.CreateFileAtomicOptions) Dir.CreateFileAtomicError!File.Atomic {
            const rt = fromUserdata(userdata);
            const rt_io = rt.io();
            const dest_dir, const basename, const close_dir = if (Dir.path.dirname(dest_path)) |dirname| .{
                if (options.make_path)
                    dir.createDirPathOpen(rt_io, dirname, .{}) catch |err| switch (err) {
                        error.IsDir,
                        error.Streaming,
                        error.DiskQuota,
                        error.PathAlreadyExists,
                        error.LinkQuotaExceeded,
                        error.PipeBusy,
                        error.FileTooBig,
                        error.FileLocksUnsupported,
                        error.DeviceBusy,
                        => return error.Unexpected,
                        else => |e| return e,
                    }
                else
                    try dir.openDir(rt_io, dirname, .{}),
                Dir.path.basename(dest_path),
                true,
            } else .{ dir, dest_path, false };
            errdefer if (close_dir) dest_dir.close(rt_io);

            while (true) {
                var random_integer: u64 = undefined;
                rt_io.random(@ptrCast(&random_integer));
                const tmp_sub_path = std.fmt.hex(random_integer);
                const file = rt.createFile(dest_dir, &tmp_sub_path, .{
                    .permissions = options.permissions,
                    .exclusive = true,
                }) catch |err| switch (err) {
                    error.PathAlreadyExists, error.DeviceBusy, error.FileBusy => continue,
                    error.IsDir, error.FileTooBig, error.FileLocksUnsupported, error.PipeBusy => return error.Unexpected,
                    else => |e| return e,
                };
                return .{
                    .file = file,
                    .file_basename_hex = random_integer,
                    .dest_sub_path = basename,
                    .file_open = true,
                    .file_exists = true,
                    .close_dir_on_deinit = close_dir,
                    .dir = dest_dir,
                };
            }
        }

        fn createDir(rt: *Wasi3Io, comptime E: type, dir: Dir, sub_path: []const u8) E!void {
            const t = try rt.resolve(E, dir, sub_path);
            return rt.fsCall(E, fsd.intrinsics_create_directory_at, .{ t.dir, t.path });
        }

        fn dirCreateDir(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, permissions: Dir.Permissions) Dir.CreateDirError!void {
            _ = permissions;
            return fromUserdata(userdata).createDir(Dir.CreateDirError, dir, sub_path);
        }

        /// For callers that only need to know what a path is, which saves the metadata hash call of a full stat.
        fn kindAt(rt: *Wasi3Io, comptime E: type, dir: Dir, sub_path: []const u8, follow: bool) E!File.Kind {
            const t = try rt.resolve(E, dir, sub_path);
            const s = try rt.fsCall(E, fsd.intrinsics_stat_at, .{ t.dir, pathFlags(follow), t.path });
            defer abi.realloc_state.releaseValue(s);
            return kindOf(s.type);
        }

        /// Same approach as std: walk back to the deepest parent that exists, then create the rest from there.
        fn dirCreateDirPath(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, permissions: Dir.Permissions) Dir.CreateDirPathError!Dir.CreatePathStatus {
            _ = permissions;
            const rt = fromUserdata(userdata);
            var it = Dir.path.componentIterator(sub_path);
            var status: Dir.CreatePathStatus = .existed;
            var component = it.last() orelse return error.BadPathName;
            while (true) {
                if (rt.createDir(Dir.CreateDirPathError, dir, component.path)) |_| {
                    status = .created;
                } else |err| switch (err) {
                    error.PathAlreadyExists => {
                        // A file or a dangling symlink in the way must be an error, or this would loop forever.
                        const kind = rt.kindAt(Dir.CreateDirPathError, dir, component.path, true) catch |e| switch (e) {
                            error.FileNotFound => return error.NotDir,
                            else => |other| return other,
                        };
                        if (kind != .directory) return error.NotDir;
                    },
                    error.FileNotFound => |e| {
                        component = it.previous() orelse return e;
                        continue;
                    },
                    else => |e| return e,
                }
                component = it.next() orelse return status;
            }
        }

        fn dirCreateDirPathOpen(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, permissions: Dir.Permissions, options: Dir.OpenOptions) Dir.CreateDirPathOpenError!Dir {
            const rt = fromUserdata(userdata);
            return rt.openDirectory(Dir.CreateDirPathOpenError, dir, sub_path, options) catch |err| switch (err) {
                error.FileNotFound => {
                    _ = try dirCreateDirPath(userdata, dir, sub_path, permissions);
                    return rt.openDirectory(Dir.CreateDirPathOpenError, dir, sub_path, options);
                },
                else => |e| return e,
            };
        }

        fn dirStat(userdata: ?*anyopaque, dir: Dir) Dir.StatError!Dir.Stat {
            return fileStat(userdata, .{ .handle = dir.handle, .flags = .{ .nonblocking = false } });
        }

        fn dirStatFile(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, options: Dir.StatFileOptions) Dir.StatFileError!File.Stat {
            const rt = fromUserdata(userdata);
            const t = try rt.resolve(Dir.StatFileError, dir, sub_path);
            return rt.statWithHash(Dir.StatFileError, fsd.intrinsics_stat_at, fsd.intrinsics_metadata_hash_at, .{ t.dir, pathFlags(options.follow_symlinks), t.path });
        }

        /// WASI has no access check, so existence is checked with a stat and write access by opening the file for writing.
        fn dirAccess(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, options: Dir.AccessOptions) Dir.AccessError!void {
            const rt = fromUserdata(userdata);
            const kind = try rt.kindAt(Dir.AccessError, dir, sub_path, options.follow_symlinks);
            if (!options.write or kind == .directory) return;
            const t = try rt.resolve(Dir.AccessError, dir, sub_path);
            const flags: fst.types.descriptor_flags = .{
                .read = false,
                .write = true,
                .file_integrity_sync = false,
                .data_integrity_sync = false,
                .requested_write_sync = false,
                .mutate_directory = false,
            };
            const handle = try rt.openAt(Dir.AccessError, t, options.follow_symlinks, .{ .create = false, .directory = false, .exclusive = false, .truncate = false }, flags);
            fsd.drop(handle);
        }

        fn dirDeleteFile(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8) Dir.DeleteFileError!void {
            const rt = fromUserdata(userdata);
            const t = try rt.resolve(Dir.DeleteFileError, dir, sub_path);
            var call: fsd.intrinsics_unlink_file_at.Call = .{};
            try rt.invoke(&call, .{ t.dir, t.path });
            switch (call.result()) {
                .ok => {},
                // POSIX says EPERM for a directory and WASI also allows `access`, but std callers like `deleteTree` expect IsDir.
                .err => |code| switch (code) {
                    .not_permitted, .access => {
                        const kind = rt.kindAt(Dir.DeleteFileError, dir, sub_path, false) catch |err| switch (err) {
                            error.Canceled => |e| return e,
                            else => return fsError(Dir.DeleteFileError, code),
                        };
                        return if (kind == .directory) error.IsDir else fsError(Dir.DeleteFileError, code);
                    },
                    else => return fsError(Dir.DeleteFileError, code),
                },
            }
        }

        fn dirDeleteDir(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8) Dir.DeleteDirError!void {
            const rt = fromUserdata(userdata);
            const t = try rt.resolve(Dir.DeleteDirError, dir, sub_path);
            return rt.fsCall(Dir.DeleteDirError, fsd.intrinsics_remove_directory_at, .{ t.dir, t.path });
        }

        fn dirRename(userdata: ?*anyopaque, old_dir: Dir, old_sub_path: []const u8, new_dir: Dir, new_sub_path: []const u8) Dir.RenameError!void {
            const rt = fromUserdata(userdata);
            const old = try rt.resolve(Dir.RenameError, old_dir, old_sub_path);
            const new = try rt.resolve(Dir.RenameError, new_dir, new_sub_path);
            return rt.fsCall(Dir.RenameError, fsd.intrinsics_rename_at, .{ old.dir, old.path, new.dir, new.path });
        }

        fn hardLink(rt: *Wasi3Io, comptime E: type, old_dir: Dir, old_sub_path: []const u8, new_dir: Dir, new_sub_path: []const u8, follow: bool) E!void {
            const old = try rt.resolve(E, old_dir, old_sub_path);
            const new = try rt.resolve(E, new_dir, new_sub_path);
            return rt.fsCall(E, fsd.intrinsics_link_at, .{ old.dir, pathFlags(follow), old.path, new.dir, new.path });
        }

        /// WASI's rename always replaces the destination.
        /// So this links the new name, which fails if it exists, then removes the old one, like std does when the OS has no `RENAME_NOREPLACE`.
        fn dirRenamePreserve(userdata: ?*anyopaque, old_dir: Dir, old_sub_path: []const u8, new_dir: Dir, new_sub_path: []const u8) Dir.RenamePreserveError!void {
            const rt = fromUserdata(userdata);
            const old = try rt.resolve(Dir.RenamePreserveError, old_dir, old_sub_path);
            try rt.hardLink(Dir.RenamePreserveError, old_dir, old_sub_path, new_dir, new_sub_path, false);
            // Like std's own fallback: once the new name exists, the file has been renamed, so the old name goes even if a cancel request comes in.
            const protection = swapCancelProtection(rt, .blocked);
            defer _ = swapCancelProtection(rt, protection);
            rt.fsCall(Dir.DeleteFileError, fsd.intrinsics_unlink_file_at, .{ old.dir, old.path }) catch {};
        }

        fn dirHardLink(userdata: ?*anyopaque, old_dir: Dir, old_sub_path: []const u8, new_dir: Dir, new_sub_path: []const u8, options: Dir.HardLinkOptions) Dir.HardLinkError!void {
            return fromUserdata(userdata).hardLink(Dir.HardLinkError, old_dir, old_sub_path, new_dir, new_sub_path, options.follow_symlinks);
        }

        fn dirSymLink(userdata: ?*anyopaque, dir: Dir, target_path: []const u8, sym_link_path: []const u8, flags: Dir.SymLinkFlags) Dir.SymLinkError!void {
            _ = flags;
            const rt = fromUserdata(userdata);
            const t = try rt.resolve(Dir.SymLinkError, dir, sym_link_path);
            return rt.fsCall(Dir.SymLinkError, fsd.intrinsics_symlink_at, .{ t.dir, target_path, t.path });
        }

        fn dirReadLink(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, buffer: []u8) Dir.ReadLinkError!usize {
            const rt = fromUserdata(userdata);
            const t = try rt.resolve(Dir.ReadLinkError, dir, sub_path);
            const target = try rt.fsCall(Dir.ReadLinkError, fsd.intrinsics_readlink_at, .{ t.dir, t.path });
            defer abi.realloc_state.release(target);
            if (target.len > buffer.len) return error.NameTooLong;
            @memcpy(buffer[0..target.len], target);
            return target.len;
        }

        fn dirSetTimestamps(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, options: Dir.SetTimestampsOptions) Dir.SetTimestampsError!void {
            const rt = fromUserdata(userdata);
            const t = try rt.resolve(Dir.SetTimestampsError, dir, sub_path);
            return rt.fsCall(Dir.SetTimestampsError, fsd.intrinsics_set_times_at, .{ t.dir, pathFlags(options.follow_symlinks), t.path, newTimestamp(options.access_timestamp), newTimestamp(options.modify_timestamp) });
        }

        /// The listing lives in the descriptor table rather than in the reader, since `Dir.Iterator` may be moved between calls.
        /// As with POSIX directory streams, two readers of one handle share it.
        fn dirRead(userdata: ?*anyopaque, r: *Dir.Reader, out: []Dir.Entry) Dir.Reader.Error!usize {
            const rt = fromUserdata(userdata);
            const d = rt.payloadAt(r.dir.handle, .descriptor) orelse return error.AccessDenied;
            try d.listing_gate.enter();
            defer d.listing_gate.leave();
            if (r.state == .reset) {
                rt.closeListing(d);
                r.state = .reading;
                r.index = 0;
                r.end = 0;
            }
            if (r.state == .finished) return 0;
            if (d.listing == null) {
                const pair = fsd.read_directory(d.handle);
                d.listing = .{ .entries = .{ .data = pair[0], .result = pair[1] } };
            }
            const l = &d.listing.?;
            if (l.next == l.items.items.len) {
                if (l.entries.data != null) try rt.fillListing(l);
                if (l.next == l.items.items.len and l.entries.data == null) {
                    const failure = try l.entries.verdict(rt, fsd.intrinsics_read_directory, null);
                    rt.closeListing(d);
                    r.state = .finished;
                    if (failure) |code| return fsError(Dir.Reader.Error, code);
                    return 0;
                }
            }
            var used: usize = 0;
            var n: usize = 0;
            while (n < out.len and l.next < l.items.items.len) : (n += 1) {
                const item = l.items.items[l.next];
                if (used + item.len > r.buffer.len) break;
                const name = r.buffer[used..][0..item.len];
                @memcpy(name, l.names.items[item.start..][0..item.len]);
                out[n] = .{ .name = name, .kind = item.kind, .inode = 0 };
                used += item.len;
                l.next += 1;
            }
            // std sizes the buffer for the longest name any host OS allows, so only a made-up name can miss it, and returning 0 for it would make `next` spin.
            if (n == 0 and out.len != 0 and l.next < l.items.items.len) return error.Unexpected;
            return n;
        }

        fn fillListing(rt: *Wasi3Io, l: *Listing) Dir.Reader.Error!void {
            const ns = fsd.intrinsics_read_directory;
            const batch = 16;
            var raw: [batch * ns.stream0.elem_size]u8 align(ns.stream0.elem_align) = undefined;
            l.items.clearRetainingCapacity();
            l.names.clearRetainingCapacity();
            l.next = 0;
            const r = try rt.copyStream(ns.stream0, .read, l.entries.data.?, @intFromPtr(&raw), batch, null);
            var entries: [batch]ns.stream0.T = undefined;
            for (entries[0..r.n], 0..) |*e, i| e.* = ns.stream0.lift(@intFromPtr(&raw) + i * ns.stream0.elem_size);
            // Newest first, which is what the bindings' allocator handles best.
            defer {
                var it = std.mem.reverseIterator(entries[0..r.n]);
                while (it.next()) |e| abi.realloc_state.releaseValue(e);
            }
            // Reading a stream again after it closed traps, so that has to be recorded before anything here can fail.
            if (r.closed) l.entries.closeData(ns, .read);
            for (entries[0..r.n]) |e| {
                const start = l.names.items.len;
                l.names.appendSlice(rt.gpa, e.name) catch return error.SystemResources;
                l.items.append(rt.gpa, .{ .kind = kindOf(e.type), .start = start, .len = e.name.len }) catch return error.SystemResources;
            }
        }

        fn closeListing(rt: *Wasi3Io, d: *Descriptor) void {
            const l = if (d.listing) |*l| l else return;
            l.entries.drop(fsd.intrinsics_read_directory, .read);
            l.names.deinit(rt.gpa);
            l.items.deinit(rt.gpa);
            d.listing = null;
        }

        fn netError(comptime E: type, code: NetCode) E {
            abi.realloc_state.releaseValue(code);
            return switch (code) {
                inline else => |_, tag| pickError(E, comptime netErrorNames(tag)),
            };
        }

        fn netErrorNames(comptime tag: std.meta.Tag(NetCode)) []const []const u8 {
            return switch (tag) {
                .access_denied => &.{ "AccessDenied", "PermissionDenied", "BlockedByFirewall" },
                .not_supported => &.{ "OptionUnsupported", "OperationUnsupported", "AddressFamilyUnsupported" },
                .invalid_argument => &.{ "AddressUnavailable", "AddressFamilyUnsupported" },
                .out_of_memory => &.{"SystemResources"},
                .timeout => &.{ "Timeout", "ConnectionTimedOut" },
                .invalid_state => &.{ "SocketUnconnected", "SocketNotListening", "AlreadyBound" },
                .address_not_bindable => &.{"AddressUnavailable"},
                .address_in_use => &.{ "AddressInUse", "AddressUnavailable" },
                .remote_unreachable => &.{ "HostUnreachable", "NetworkUnreachable" },
                .connection_refused => &.{"ConnectionRefused"},
                .connection_broken => &.{ "BrokenPipe", "ConnectionResetByPeer", "ConnectionAborted" },
                .connection_reset => &.{ "ConnectionResetByPeer", "ConnectionAborted" },
                .connection_aborted => &.{ "ConnectionAborted", "ConnectionResetByPeer" },
                .datagram_too_large => &.{"MessageOversize"},
                .other => &.{},
            };
        }

        fn ipSocketAddress(address: StdIo.net.IpAddress) skt.types.ip_socket_address {
            return switch (address) {
                .ip4 => |a| .{ .ipv4 = .{
                    .port = a.port,
                    .address = .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] },
                } },
                .ip6 => |a| .{ .ipv6 = .{
                    .port = a.port,
                    .flow_info = a.flow,
                    .address = groups: {
                        var g: skt.types.ipv6_address = undefined;
                        inline for (0..8) |i| g[i] = std.mem.readInt(u16, a.bytes[i * 2 ..][0..2], .big);
                        break :groups g;
                    },
                    .scope_id = a.interface.index,
                } },
            };
        }

        fn ipAddressOf(address: skt.types.ip_socket_address) StdIo.net.IpAddress {
            return switch (address) {
                .ipv4 => |a| .{ .ip4 = .{
                    .bytes = .{ a.address[0], a.address[1], a.address[2], a.address[3] },
                    .port = a.port,
                } },
                .ipv6 => |a| .{ .ip6 = .{
                    .port = a.port,
                    .bytes = bytes: {
                        var bytes: [16]u8 = undefined;
                        inline for (0..8) |i| std.mem.writeInt(u16, bytes[i * 2 ..][0..2], a.address[i], .big);
                        break :bytes bytes;
                    },
                    .flow = a.flow_info,
                    .interface = .{ .index = a.scope_id },
                } },
            };
        }

        fn familyOf(address: StdIo.net.IpAddress) skt.types.ip_address_family {
            return switch (address) {
                .ip4 => .ipv4,
                .ip6 => .ipv6,
            };
        }

        /// The value of a socket call's result, or its error code as `E`.
        fn netOk(comptime E: type, result: anytype) E!@FieldType(@TypeOf(result), "ok") {
            return switch (result) {
                .ok => |value| value,
                .err => |code| netError(E, code),
            };
        }

        /// The address the host bound, or the one that was asked for if it won't say.
        fn localAddressOr(result: anytype, requested: StdIo.net.IpAddress) StdIo.net.IpAddress {
            switch (result) {
                .ok => |a| return ipAddressOf(a),
                .err => |code| {
                    abi.realloc_state.releaseValue(code);
                    return requested;
                },
            }
        }

        /// On failure, the caller still owns the socket.
        fn adoptSocket(rt: *Wasi3Io, comptime E: type, value: Object) E!File.Handle {
            return rt.addObject(value) catch systemResources(E);
        }

        /// Like `adoptSocket`, for a connected socket: its receive stream opens right away.
        fn adoptConnected(rt: *Wasi3Io, comptime E: type, socket: SocketHandle) E!File.Handle {
            const handle = try rt.adoptSocket(E, .{ .tcp = .{ .socket = socket } });
            const pair = tcp.receive(socket);
            rt.payloadAt(handle, .tcp).?.rx = .{ .data = pair[0], .result = pair[1] };
            return handle;
        }

        fn netConnectIp(userdata: ?*anyopaque, address: *const StdIo.net.IpAddress, options: StdIo.net.IpAddress.ConnectOptions) StdIo.net.IpAddress.ConnectError!StdIo.net.Socket {
            const E = StdIo.net.IpAddress.ConnectError;
            const rt = fromUserdata(userdata);
            switch (options.mode) {
                .stream => if (options.protocol) |p| if (p != .tcp) return error.ProtocolUnsupportedByAddressFamily,
                .dgram => return rt.connectDatagram(address.*, options),
                else => return error.SocketModeUnsupported,
            }
            const me = currentFiber();
            try checkCancelOf(me);
            const socket = try netOk(E, tcp.create(familyOf(address.*)));
            errdefer tcp.drop(socket);
            var call: tcp.intrinsics_connect.Call = .{};
            switch (rt.awaitCall(call.start(socket, ipSocketAddress(address.*)), deadlineMark(options.timeout))) {
                .returned => try netOk(E, call.result()),
                .timed_out => return error.Timeout,
                .canceled => {
                    try checkCancelOf(me);
                    unreachable;
                },
            }
            return .{ .handle = try rt.adoptConnected(E, socket), .address = address.* };
        }

        fn netListenIp(userdata: ?*anyopaque, address: *const StdIo.net.IpAddress, options: StdIo.net.IpAddress.ListenOptions) StdIo.net.IpAddress.ListenError!StdIo.net.Socket {
            const E = StdIo.net.IpAddress.ListenError;
            const rt = fromUserdata(userdata);
            // WASI listening sockets always reuse addresses.
            const socket = try netOk(E, tcp.create(familyOf(address.*)));
            errdefer tcp.drop(socket);
            try netOk(E, tcp.bind(socket, ipSocketAddress(address.*)));
            // The backlog size is only a hint, so a host that won't take it is fine.
            netOk(E, tcp.set_listen_backlog_size(socket, options.kernel_backlog)) catch {};
            const incoming = try netOk(E, tcp.listen(socket));
            errdefer tcp.intrinsics_listen.stream0.dropReadable(incoming);
            const local = localAddressOr(tcp.get_local_address(socket), address.*);
            const handle = try rt.adoptSocket(E, .{ .listener = .{ .socket = socket, .incoming = incoming } });
            return .{ .handle = handle, .address = local };
        }

        fn netAccept(rt: *Wasi3Io, handle: StdIo.net.Socket.Handle) (StdIo.Operation.NetAccept.Error || Cancelable)!StdIo.net.Socket {
            const E = StdIo.Operation.NetAccept.Error;
            const l = rt.payloadAt(handle, .listener) orelse return error.SocketNotListening;
            try l.accepting.enter();
            defer l.accepting.leave();
            const incoming = l.incoming orelse return error.SocketNotListening;
            const ns = tcp.intrinsics_listen.stream0;
            var raw: [ns.elem_size]u8 align(ns.elem_align) = undefined;
            const r = try rt.copyStream(ns, .read, incoming, @intFromPtr(&raw), 1, null);
            if (r.closed) {
                ns.dropReadable(incoming);
                l.incoming = null;
            }
            if (r.n == 0) return error.SocketNotListening;
            const socket = ns.lift(@intFromPtr(&raw));
            errdefer tcp.drop(socket);
            const remote = ipAddressOf(try netOk(E, tcp.get_remote_address(socket)));
            return .{ .handle = try rt.adoptConnected(E, socket), .address = remote };
        }

        /// Reads from the connection's receive stream.
        /// Returns 0 once the peer has finished sending.
        fn tcpRead(rt: *Wasi3Io, comptime E: type, t: *Tcp, buf: []u8) (E || Cancelable)!usize {
            if (t.rx_end.ended) return 0;
            try t.reading.enter();
            defer t.reading.leave();
            const ns = tcp.intrinsics_receive;
            // A shutdown that came in the meantime left the stream for this read to drop.
            defer if (t.rx_end.ended) t.rx.drop(ns, .read);
            if (t.rx_end.ended) return 0;
            if (t.rx.data) |data| {
                const r = try rt.copyStream(ns.stream0, .read, data, @intFromPtr(buf.ptr), @intCast(buf.len), &t.rx_end);
                if (!r.closed) return r.n;
                t.rx.closeData(ns, .read);
                if (r.n != 0) return r.n;
            }
            // Other readers wait on the gate until the verdict is in, so none of them takes a failed connection for a clean end.
            const failure = try t.rx.verdict(rt, ns, &t.rx_end);
            t.rx_end.ended = true;
            if (failure) |code| return netError(E, code);
            return 0;
        }

        fn startSend(t: *Tcp) abi.Stream {
            if (t.tx.data) |data| return data;
            const ends = tcp.intrinsics_send.stream0.new();
            t.tx = .{ .data = ends.writable, .result = tcp.send(t.socket, ends.readable) };
            return ends.writable;
        }

        fn tcpWrite(rt: *Wasi3Io, comptime E: type, t: *Tcp, header: []const u8, data: []const []const u8, splat: usize) (E || Cancelable)!usize {
            switch (t.send) {
                .open, .broken => {},
                .shutdown_pending, .shut_down => return brokenPipe(E),
            }
            try t.writing.enter();
            defer t.writing.leave();
            defer finishSendShutdown(t);
            switch (t.send) {
                .open => {},
                .broken => return rt.sendFailure(E, t),
                .shutdown_pending, .shut_down => return brokenPipe(E),
            }
            const ns = tcp.intrinsics_send;
            const sent = rt.sendAll(ns.stream0, startSend(t), header, data, splat);
            if (sent.closed) {
                // The host stopped reading, and its verdict says why: now if there is nothing else to report, or at the next write or shutdown.
                // A shutdown that came during this write still wins, so later writes don't wait for the verdict.
                t.send = switch (t.send) {
                    .open => .broken,
                    .shutdown_pending => .shut_down,
                    .broken, .shut_down => unreachable,
                };
                t.tx.closeData(ns, .write);
                if (sent.n == 0 and !sent.canceled) return rt.sendFailure(E, t);
            }
            return sent.finish(E);
        }

        /// Reports why the host stopped taking data, once.
        /// A canceled wait leaves the verdict for the next write or shutdown, and once it has been read, writes report a broken pipe.
        fn sendFailure(rt: *Wasi3Io, comptime E: type, t: *Tcp) (E || Cancelable)!usize {
            if (t.tx.result == null) return brokenPipe(E);
            if (try t.tx.verdict(rt, tcp.intrinsics_send, null)) |code| return netError(E, code);
            return brokenPipe(E);
        }

        fn brokenPipe(comptime E: type) E {
            return pickError(E, &.{ "BrokenPipe", "SocketUnconnected" });
        }

        /// Closing the send stream is WASI's `shutdown(SHUT_WR)`: the host flushes what was sent, then sends a FIN.
        /// Waiting for the result tells the caller whether that worked.
        fn shutdownSend(rt: *Wasi3Io, t: *Tcp) Cancelable!?NetCode {
            switch (t.send) {
                .open => closeSend(t),
                .broken, .shut_down => {},
                // Only set while a write holds the gate, and that write finishes the shutdown before letting go.
                .shutdown_pending => unreachable,
            }
            t.send = .shut_down;
            // A shutdown canceled earlier may have left the verdict behind for this one.
            if (t.tx.result == null) return null;
            // Holding the writing gate keeps a second shutdown from reading the same verdict.
            try t.writing.enter();
            defer t.writing.leave();
            if (t.tx.result == null) return null;
            // A canceled wait leaves the verdict for the next shutdown, and closing the socket drops it.
            return t.tx.verdict(rt, tcp.intrinsics_send, null);
        }

        /// Run by whoever holds the writing gate as it lets go, so a shutdown that came while the gate was taken still sends the FIN.
        /// The task that asked for it isn't waiting, so the verdict is left for a later shutdown, and closing drops it.
        fn finishSendShutdown(t: *Tcp) void {
            if (t.send != .shutdown_pending) return;
            t.send = .shut_down;
            closeSend(t);
        }

        /// Starts a send first if there was none, so the peer still sees the end of the stream.
        fn closeSend(t: *Tcp) void {
            _ = startSend(t);
            t.tx.closeData(tcp.intrinsics_send, .write);
        }

        fn closeTcp(t: *Tcp) void {
            // Like close on POSIX, this doesn't wait for the peer: the host keeps sending what it already took.
            t.tx.drop(tcp.intrinsics_send, .write);
            t.rx.drop(tcp.intrinsics_receive, .read);
            tcp.drop(t.socket);
        }

        fn netBindIp(userdata: ?*anyopaque, address: *const StdIo.net.IpAddress, options: StdIo.net.IpAddress.BindOptions) StdIo.net.IpAddress.BindError!StdIo.net.Socket {
            const E = StdIo.net.IpAddress.BindError;
            const rt = fromUserdata(userdata);
            if (options.mode != .dgram) return error.SocketModeUnsupported;
            if (options.protocol) |p| if (p != .udp) return error.ProtocolUnsupportedByAddressFamily;
            const socket = try netOk(E, udp.create(familyOf(address.*)));
            errdefer udp.drop(socket);
            try netOk(E, udp.bind(socket, ipSocketAddress(address.*)));
            const local = localAddressOr(udp.get_local_address(socket), address.*);
            return .{ .handle = try rt.adoptSocket(E, .{ .udp = socket }), .address = local };
        }

        /// A datagram socket with a default peer, like `connect` on a UDP socket in POSIX.
        fn connectDatagram(rt: *Wasi3Io, address: StdIo.net.IpAddress, options: StdIo.net.IpAddress.ConnectOptions) StdIo.net.IpAddress.ConnectError!StdIo.net.Socket {
            const E = StdIo.net.IpAddress.ConnectError;
            if (options.protocol) |p| if (p != .udp) return error.ProtocolUnsupportedByAddressFamily;
            const socket = try netOk(E, udp.create(familyOf(address)));
            errdefer udp.drop(socket);
            try netOk(E, udp.connect(socket, ipSocketAddress(address)));
            return .{ .handle = try rt.adoptSocket(E, .{ .udp = socket }), .address = address };
        }

        /// Sends each message as one datagram and reports how many went out before the first failure.
        fn netSend(rt: *Wasi3Io, handle: StdIo.net.Socket.Handle, messages: []StdIo.net.OutgoingMessage) Cancelable!@FieldType(StdIo.Operation.Result, "net_send") {
            const E = StdIo.Operation.NetSend.Error;
            const socket = (rt.payloadAt(handle, .udp) orelse return .{ error.SocketUnconnected, 0 }).*;
            for (messages, 0..) |m, sent| {
                // WASI lets the host trap on anything larger.
                if (m.data_len > 64 * 1024) return .{ pickError(E, &.{"MessageOversize"}), sent };
                var call: udp.intrinsics_send.Call = .{};
                rt.invoke(&call, .{ socket, m.data_ptr[0..m.data_len], ipSocketAddress(m.address.*) }) catch |err| {
                    if (sent == 0) return err;
                    recancel(null);
                    return .{ null, sent };
                };
                netOk(E, call.result()) catch |err| return .{ err, sent };
            }
            return .{ null, messages.len };
        }

        /// Receives one datagram per call.
        /// A datagram larger than `data_buffer` is cut short and flagged `trunc`, as with `recvmsg`.
        fn netReceive(rt: *Wasi3Io, handle: StdIo.net.Socket.Handle, message_buffer: []StdIo.net.IncomingMessage, data_buffer: []u8) Cancelable!@FieldType(StdIo.Operation.Result, "net_receive") {
            const E = StdIo.Operation.NetReceive.Error;
            const socket = (rt.payloadAt(handle, .udp) orelse return .{ error.SocketUnconnected, 0 }).*;
            if (message_buffer.len == 0) return .{ null, 0 };
            const got = rt.receiveDatagram(E, socket, &.{data_buffer}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => |e| return .{ e, 0 },
            };
            const m = &message_buffer[0];
            m.from = got.from;
            m.data = data_buffer[0..got.len];
            m.control = m.control[0..0];
            m.flags = .{ .eor = false, .trunc = got.truncated, .ctrunc = false, .oob = false, .errqueue = false };
            return .{ null, 1 };
        }

        const Datagram = struct { len: usize, from: StdIo.net.IpAddress, truncated: bool };

        /// Receives one datagram, spread over `bufs` like `readv` would, and cut short if it doesn't fit.
        fn receiveDatagram(rt: *Wasi3Io, comptime E: type, socket: DatagramHandle, bufs: []const []u8) (E || Cancelable)!Datagram {
            var call: udp.intrinsics_receive.Call = .{};
            try rt.invoke(&call, .{socket});
            const data, const from = try netOk(E, call.result());
            defer abi.realloc_state.release(data);
            var n: usize = 0;
            for (bufs) |buf| {
                const len = @min(buf.len, data.len - n);
                @memcpy(buf[0..len], data[n..][0..len]);
                n += len;
            }
            return .{ .len = n, .from = ipAddressOf(from), .truncated = n < data.len };
        }

        /// Sends everything as one datagram to the connected peer, like `writev` on a connected UDP socket.
        fn udpWrite(rt: *Wasi3Io, comptime E: type, socket: DatagramHandle, header: []const u8, data: []const []const u8, splat: usize) (E || Cancelable)!usize {
            const len, const only = measure(header, data, splat);
            // WASI lets the host trap on anything larger.
            if (len > 64 * 1024) return pickError(E, &.{"MessageOversize"});
            if (only) |piece| return rt.sendDatagram(E, socket, piece);
            const datagram = rt.gpa.alloc(u8, len) catch return systemResources(E);
            defer rt.gpa.free(datagram);
            var w: StdIo.Writer = .fixed(datagram);
            _ = w.writeSplatHeader(header, data, splat) catch unreachable;
            return rt.sendDatagram(E, socket, w.buffered());
        }

        fn sendDatagram(rt: *Wasi3Io, comptime E: type, socket: DatagramHandle, datagram: []const u8) (E || Cancelable)!usize {
            var call: udp.intrinsics_send.Call = .{};
            try rt.invoke(&call, .{ socket, datagram, null });
            try netOk(E, call.result());
            return datagram.len;
        }

        fn netShutdown(userdata: ?*anyopaque, handle: StdIo.net.Socket.Handle, how: StdIo.net.ShutdownHow) StdIo.net.ShutdownError!void {
            const rt = fromUserdata(userdata);
            const t = rt.payloadAt(handle, .tcp) orelse return if (rt.payloadAt(handle, .udp) != null) {} else error.SocketUnconnected;
            // A stream end can't be dropped in the middle of a copy, so a busy end is left for the task holding its gate.
            // A blocked read is woken up and returns end of stream; a write in flight finishes first.
            if (how != .send and !t.rx_end.ended) {
                t.rx_end.end();
                if (!t.reading.busy) t.rx.drop(tcp.intrinsics_receive, .read);
            }
            if (how != .recv) {
                // From now on writes fail at once, even if the host stopped reading first and its verdict is still out.
                if (!t.writing.busy) {
                    if (try rt.shutdownSend(t)) |code| return netError(StdIo.net.ShutdownError, code);
                } else t.send = switch (t.send) {
                    .open => .shutdown_pending,
                    .broken => .shut_down,
                    .shutdown_pending, .shut_down => t.send,
                };
            }
        }

        fn netClose(userdata: ?*anyopaque, sockets: []const StdIo.net.Socket) void {
            const rt = fromUserdata(userdata);
            for (sockets) |s| rt.closeHandle(s.handle);
        }

        /// On a UDP socket, as from `connect` with `.dgram`, each call reads one datagram.
        fn netRead(rt: *Wasi3Io, handle: StdIo.net.Socket.Handle, data: [][]u8) (StdIo.Operation.NetRead.Error || Cancelable)!StdIo.net.Stream.ReadResult {
            const E = StdIo.Operation.NetRead.Error;
            if (rt.payloadAt(handle, .udp)) |socket| {
                if (firstBuffer(data) == null) return .{ .data_len = 0 };
                return .{ .data_len = (try rt.receiveDatagram(E, socket.*, data)).len };
            }
            const t = rt.payloadAt(handle, .tcp) orelse return error.SocketUnconnected;
            const buf = firstBuffer(data) orelse return .{ .data_len = 0 };
            return .{ .data_len = try rt.tcpRead(E, t, buf) };
        }

        fn netWrite(rt: *Wasi3Io, handle: StdIo.net.Socket.Handle, header: []const u8, data: []const []const u8, splat: usize) (StdIo.Operation.NetWrite.Error || Cancelable)!usize {
            const E = StdIo.Operation.NetWrite.Error;
            if (rt.payloadAt(handle, .udp)) |socket| return rt.udpWrite(E, socket.*, header, data, splat);
            const t = rt.payloadAt(handle, .tcp) orelse return error.SocketUnconnected;
            return rt.tcpWrite(E, t, header, data, splat);
        }

        /// WASI's resolver only returns addresses, so the canonical name, when asked for, is the name that was looked up.
        fn netLookup(userdata: ?*anyopaque, host_name: StdIo.net.HostName, resolved: *StdIo.Queue(StdIo.net.HostName.LookupResult), options: StdIo.net.HostName.LookupOptions) StdIo.net.HostName.LookupError!void {
            const E = StdIo.net.HostName.LookupError;
            const rt = fromUserdata(userdata);
            const rt_io = rt.io();
            defer resolved.close(rt_io);
            const lookup = b.wasi_sockets_ip_name_lookup;
            var call: lookup.intrinsics_resolve_addresses.Call = .{};
            try rt.invoke(&call, .{host_name.bytes});
            const addresses = switch (call.result()) {
                .ok => |list| list,
                .err => |code| {
                    abi.realloc_state.releaseValue(code);
                    return switch (code) {
                        .access_denied => pickError(E, &.{"AccessDenied"}),
                        .name_unresolvable, .invalid_argument => error.UnknownHostName,
                        .temporary_resolver_failure, .permanent_resolver_failure => error.NameServerFailure,
                        .other => error.Unexpected,
                    };
                },
            };
            defer abi.realloc_state.release(addresses);
            var any = false;
            for (addresses) |a| {
                const address: StdIo.net.IpAddress = switch (a) {
                    .ipv4 => |v4| .{ .ip4 = .{ .bytes = .{ v4[0], v4[1], v4[2], v4[3] }, .port = options.port } },
                    .ipv6 => |v6| ipAddressOf(.{ .ipv6 = .{ .port = options.port, .flow_info = 0, .address = v6, .scope_id = 0 } }),
                };
                if (options.family) |family| if (family != address) continue;
                resolved.putOne(rt_io, .{ .address = address }) catch |err| switch (err) {
                    error.Canceled => |e| return e,
                    error.Closed => unreachable, // `resolved` must stay open until we return
                };
                any = true;
            }
            if (!any) return error.UnknownHostName;
            if (options.canonical_name_buffer) |buf| {
                @memcpy(buf[0..host_name.bytes.len], host_name.bytes);
                resolved.putOne(rt_io, .{ .canonical_name = .{ .bytes = buf[0..host_name.bytes.len] } }) catch |err| switch (err) {
                    error.Canceled => |e| return e,
                    error.Closed => unreachable,
                };
            }
        }

        fn fileIsTty(userdata: ?*anyopaque, file: File) Cancelable!bool {
            const rt = fromUserdata(userdata);
            if (file.handle < 0 or file.handle > 2) return false;
            const known = &rt.stdio.tty[@intCast(file.handle)];
            if (known.* == null) known.* = probeTerminal(file.handle);
            return known.*.?;
        }

        /// Worlds without the `wasi:cli/terminal-*` interfaces have no terminals.
        fn probeTerminal(handle: File.Handle) bool {
            const terminal = common.Terminal(b);
            const has_input = @hasDecl(b, "wasi_cli_terminal_input");
            const has_output = @hasDecl(b, "wasi_cli_terminal_output");
            return switch (handle) {
                0 => has_input and @hasDecl(b, "wasi_cli_terminal_stdin") and terminal.isStdinTty(),
                1 => has_output and @hasDecl(b, "wasi_cli_terminal_stdout") and terminal.isStdoutTty(),
                2 => has_output and @hasDecl(b, "wasi_cli_terminal_stderr") and terminal.isStderrTty(),
                else => unreachable,
            };
        }

        fn fileSupportsAnsiEscapeCodes(userdata: ?*anyopaque, file: File) Cancelable!bool {
            return fileIsTty(userdata, file);
        }

        fn fileEnableAnsiEscapeCodes(userdata: ?*anyopaque, file: File) File.EnableAnsiEscapeCodesError!void {
            if (!try fileIsTty(userdata, file)) return error.NotTerminalDevice;
        }

        fn processCurrentPath(userdata: ?*anyopaque, buffer: []u8) std.process.CurrentPathError!usize {
            _ = userdata;
            const initial: ?[]const u8 = if (@hasDecl(b, "wasi_cli_environment")) b.wasi_cli_environment.get_initial_cwd() else null;
            defer if (initial) |path| abi.realloc_state.release(path);
            const cwd = initial orelse "/";
            if (cwd.len > buffer.len) return error.NameTooLong;
            @memcpy(buffer[0..cwd.len], cwd);
            return cwd.len;
        }

        /// The handle table as `std.process.Preopens`, built the way std's own WASI start code does: `"stdin"`, `"stdout"`, `"stderr"`, then every preopened directory under its guest path.
        /// Pass an arena, since the map is never freed piece by piece.
        pub fn preopens(rt: *Wasi3Io, arena: Allocator) std.process.Preopens.InitError!std.process.Preopens {
            try rt.loadTable();
            var map: std.process.Preopens.Map = .empty;
            try map.ensureUnusedCapacity(arena, 3 + rt.table.preopens.len);
            map.putAssumeCapacityNoClobber("stdin", {});
            map.putAssumeCapacityNoClobber("stdout", {});
            map.putAssumeCapacityNoClobber("stderr", {});
            for (rt.table.preopens) |p| map.putAssumeCapacity(try arena.dupe(u8, p[1]), {});
            return .{ .map = map };
        }

        /// WASI has no way to link an open descriptor by itself.
        fn fileHardLink(userdata: ?*anyopaque, file: File, new_dir: Dir, new_sub_path: []const u8, options: File.HardLinkOptions) File.HardLinkError!void {
            _ = .{ userdata, file, new_dir, new_sub_path, options };
            return error.OperationUnsupported;
        }

        /// The working directory is the first preopen and cannot move.
        fn processSetCurrentDir(userdata: ?*anyopaque, dir: Dir) std.process.SetCurrentDirError!void {
            _ = .{ userdata, dir };
            return error.OperationUnsupported;
        }

        fn processSetCurrentPath(userdata: ?*anyopaque, path: []const u8) std.process.SetCurrentPathError!void {
            _ = .{ userdata, path };
            return error.OperationUnsupported;
        }

        fn netListenUnix(userdata: ?*anyopaque, address: *const StdIo.net.UnixAddress, options: StdIo.net.UnixAddress.ListenOptions) StdIo.net.UnixAddress.ListenError!StdIo.net.Socket.Handle {
            _ = .{ userdata, address, options };
            return error.AddressFamilyUnsupported;
        }

        fn netConnectUnix(userdata: ?*anyopaque, address: *const StdIo.net.UnixAddress) StdIo.net.UnixAddress.ConnectError!StdIo.net.Socket.Handle {
            _ = .{ userdata, address };
            return error.AddressFamilyUnsupported;
        }

        fn installHandles(v: *StdIo.VTable) void {
            v.fileReadPositional = fileReadPositional;
            v.fileWritePositional = fileWritePositional;
            v.fileIsTty = fileIsTty;
            v.fileSupportsAnsiEscapeCodes = fileSupportsAnsiEscapeCodes;
            v.fileEnableAnsiEscapeCodes = fileEnableAnsiEscapeCodes;
            v.fileClose = fileClose;
            v.fileSeekBy = fileSeekBy;
            v.fileSeekTo = fileSeekTo;
            v.processCurrentPath = processCurrentPath;
            v.processSetCurrentDir = processSetCurrentDir;
            v.processSetCurrentPath = processSetCurrentPath;
            v.fileHardLink = fileHardLink;
            v.netListenUnix = netListenUnix;
            v.netConnectUnix = netConnectUnix;
            if (has_fs) {
                v.fileStat = fileStat;
                v.fileLength = fileLength;
                v.fileSync = fileSync;
                v.fileSetLength = fileSetLength;
                v.fileSetTimestamps = fileSetTimestamps;
                v.fileSetPermissions = fileSetPermissions;
                v.fileSetOwner = fileSetOwner;
                v.fileUnlock = fileUnlock;
                v.fileRealPath = fileRealPath;
                v.dirCreateDir = dirCreateDir;
                v.dirCreateDirPath = dirCreateDirPath;
                v.dirCreateDirPathOpen = dirCreateDirPathOpen;
                v.dirOpenDir = dirOpenDir;
                v.dirStat = dirStat;
                v.dirStatFile = dirStatFile;
                v.dirAccess = dirAccess;
                v.dirCreateFile = dirCreateFile;
                v.dirCreateFileAtomic = dirCreateFileAtomic;
                v.dirOpenFile = dirOpenFile;
                v.dirClose = dirClose;
                v.dirRead = dirRead;
                v.dirRealPath = dirRealPath;
                v.dirRealPathFile = dirRealPathFile;
                v.dirDeleteFile = dirDeleteFile;
                v.dirDeleteDir = dirDeleteDir;
                v.dirRename = dirRename;
                v.dirRenamePreserve = dirRenamePreserve;
                v.dirSymLink = dirSymLink;
                v.dirReadLink = dirReadLink;
                v.dirSetOwner = dirSetOwner;
                v.dirSetFileOwner = dirSetFileOwner;
                v.dirSetPermissions = dirSetPermissions;
                v.dirSetFilePermissions = dirSetFilePermissions;
                v.dirSetTimestamps = dirSetTimestamps;
                v.dirHardLink = dirHardLink;
            }
            if (has_sockets) {
                v.netConnectIp = netConnectIp;
                v.netListenIp = netListenIp;
                v.netBindIp = netBindIp;
                v.netClose = netClose;
                v.netShutdown = netShutdown;
            }
            if (has_lookup) v.netLookup = netLookup;
        }
    };
}
