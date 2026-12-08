const b = @import("bindings");
const abi = @import("zig_wasi_components").abi;
comptime {
    _ = b;
}
pub const wit_exports = struct {
    pub const api = struct {
        pub fn nested() abi.Stream {
            const ns = b.intrinsics_test_async_types_api_nested.stream1;
            const ends = ns.new();
            ns.dropWritable(ends.writable);
            return ends.readable;
        }
        pub fn repeated(a: abi.Stream, c: abi.Stream) abi.Stream {
            const ns = b.intrinsics_test_async_types_api_repeated;
            ns.stream0.dropReadable(a);
            ns.stream1.dropReadable(c);
            const ends = ns.stream2.new();
            ns.stream2.dropWritable(ends.writable);
            return ends.readable;
        }
        pub fn signal(x: abi.Future) bool {
            const ns = b.intrinsics_test_async_types_api_signal.future0;
            defer ns.dropReadable(x);
            return abi.futureAwait(ns, x) != null;
        }

        const Pair = b.test_async_types_api.types.pair;

        /// Adds up every name and tag length and every tag value.
        pub fn total(items: []const Pair) u32 {
            var sum: usize = 0;
            for (items) |item| {
                sum += item.name.len;
                for (item.tags) |tag| sum += tag[0].len + tag[1];
            }
            return @intCast(sum);
        }

        pub fn total_later(items: []const Pair) u32 {
            return total(items);
        }

        var tags: [8][1]struct { []const u8, u32 } = undefined;
        var out: [8]Pair = undefined;

        /// `n` pairs whose names grow by one letter each, with one tag holding their index.
        pub fn pairs(n: u32) []const Pair {
            for (out[0..n], tags[0..n], 0..) |*p, *t, i| {
                t.* = .{.{ "t", @intCast(i) }};
                p.* = .{ .name = "nnnnnnnn"[0 .. i + 1], .tags = t };
            }
            return out[0..n];
        }

        pub fn pairs_now(n: u32) []const Pair {
            return pairs(n);
        }

        pub fn sizes(s: []const u8, xs: []const u32) u32 {
            return @intCast(s.len + xs.len);
        }

        pub fn sizes_later(s: []const u8, xs: []const u32) u32 {
            return sizes(s, xs);
        }

        /// The receiver and both lists don't fit the four flat values of an async call, so callers pass them through memory.
        pub const tally = struct {
            pub const State = struct { base: u32 };

            pub fn constructor(base: u32) *State {
                const state = abi.allocator.create(State) catch @panic("out of memory");
                state.* = .{ .base = base };
                return state;
            }

            pub fn add(state: *State, items: []const Pair, more: []const Pair) u32 {
                return state.base + total(items) + total(more);
            }

            pub fn destructor(state: *State) void {
                abi.allocator.destroy(state);
            }
        };

        /// A single-case variant has no size in Zig but one byte per element in the canonical ABI.
        pub fn units(xs: []const b.test_async_types_api.types.unit) u32 {
            return @intCast(xs.len);
        }

        /// Waits for `x` without keeping the instance to itself, then returns how many `cabi_realloc` blocks are live.
        /// Calls that finished meanwhile must not have left their arguments behind.
        /// With `throttle`, calls that come in meanwhile wait in `.starting` until this one is over.
        pub const hold = struct {
            const ns = b.intrinsics_test_async_types_api_hold.future0;

            pub const State = struct {
                x: abi.Future,
                set: abi.WaitableSet,
                taskReturn: *const fn (u32) void,
                throttle: bool,
                value: void = {},
            };

            pub fn start(state: *State, taskReturn: anytype, x: abi.Future, throttle: bool) abi.Step {
                state.* = .{ .x = x, .set = .init(), .taskReturn = taskReturn, .throttle = throttle };
                if (throttle) abi.root_async.@"[backpressure-inc]"();
                if (ns.readAsync(x, &state.value) != .blocked) return finish(state);
                state.set.join(@intFromEnum(x));
                return .{ .wait = state.set.handle };
            }

            pub fn step(state: *State, event: abi.Event, p1: u32, p2: u32) abi.Step {
                _ = .{ event, p1, p2 };
                abi.WaitableSet.leave(@intFromEnum(state.x));
                return finish(state);
            }

            fn finish(state: *State) abi.Step {
                ns.dropReadable(state.x);
                state.set.deinit();
                if (state.throttle) abi.root_async.@"[backpressure-dec]"();
                state.taskReturn(@intCast(abi.realloc_state.blocks.items.len));
                return .exit;
            }
        };
    };
};
