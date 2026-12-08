//! Stands in for the host's stdin and stderr, but keeps their verdicts until the guest asks for them.
//! Wasmtime always sends a verdict along with the end of the stream, so this is the only way to make a read or write wait on one.

const b = @import("bindings");
const abi = @import("zig_wasi_components").abi;

comptime {
    _ = b;
}

/// Synchronous exports get no intrinsics, so the few these exports need are declared here.
const stdin_canon = struct {
    extern "[export]wasi:cli/stdin@0.3.3" fn @"[stream-new-0]read-via-stream"() callconv(.c) i64;
    extern "[export]wasi:cli/stdin@0.3.3" fn @"[async-lower][stream-write-0]read-via-stream"(handle: u32, ptr: u32, n: u32) callconv(.c) u32;
    extern "[export]wasi:cli/stdin@0.3.3" fn @"[stream-drop-writable-0]read-via-stream"(handle: u32) callconv(.c) void;
    extern "[export]wasi:cli/stdin@0.3.3" fn @"[future-new-1]read-via-stream"() callconv(.c) i64;
    extern "[export]wasi:cli/stdin@0.3.3" fn @"[async-lower][future-write-1]read-via-stream"(handle: u32, ptr: u32) callconv(.c) u32;
    extern "[export]wasi:cli/stdin@0.3.3" fn @"[future-drop-writable-1]read-via-stream"(handle: u32) callconv(.c) void;
};

const stderr_canon = struct {
    extern "[export]wasi:cli/stderr@0.3.3" fn @"[stream-drop-readable-0]write-via-stream"(handle: u32) callconv(.c) void;
    extern "[export]wasi:cli/stderr@0.3.3" fn @"[future-new-1]write-via-stream"() callconv(.c) i64;
    extern "[export]wasi:cli/stderr@0.3.3" fn @"[async-lower][future-write-1]write-via-stream"(handle: u32, ptr: u32) callconv(.c) u32;
    extern "[export]wasi:cli/stderr@0.3.3" fn @"[future-drop-writable-1]write-via-stream"(handle: u32) callconv(.c) void;
};

var stdin_data: u32 = undefined;
var stdin_verdict: u32 = undefined;
var stderr_data: u32 = undefined;
var stderr_verdict: u32 = undefined;

/// A sync export can't wait for the guest, so every write here must land in a read the guest already has pending.
fn expectDone(outcome: abi.CopyOutcome, progress: u32) void {
    if (outcome != .done or outcome.done.result != .completed or outcome.done.progress != progress) abi.trap();
}

const io_failure = [2]u8{ 1, @backingInt(b.wasi_cli_types.types.error_code.io) };

pub const wit_exports = struct {
    pub const stdin = struct {
        pub fn read_via_stream() b.stdin_read_via_stream_result {
            const stream = abi.StreamEndsI64.unpack(@bitCast(stdin_canon.@"[stream-new-0]read-via-stream"()));
            const future = abi.StreamEndsI64.unpack(@bitCast(stdin_canon.@"[future-new-1]read-via-stream"()));
            stdin_data = stream.writable;
            stdin_verdict = future.writable;
            return .{ @fromBackingInt(@intCast(stream.readable)), @fromBackingInt(@intCast(future.readable)) };
        }
    };

    pub const stderr = struct {
        /// Never reads `data`, so the guest's writes wait until `stop_reading_stderr`.
        pub fn write_via_stream(data: abi.Stream) abi.Future {
            const future = abi.StreamEndsI64.unpack(@bitCast(stderr_canon.@"[future-new-1]write-via-stream"()));
            stderr_data = @backingInt(data);
            stderr_verdict = future.writable;
            return @fromBackingInt(@intCast(future.readable));
        }
    };

    pub const held_verdict = struct {
        /// Sends "abc", then ends the stream without a verdict.
        pub fn feed_stdin() void {
            const bytes = "abc";
            expectDone(abi.CopyOutcome.unpack(stdin_canon.@"[async-lower][stream-write-0]read-via-stream"(stdin_data, @intFromPtr(bytes), bytes.len)), bytes.len);
            stdin_canon.@"[stream-drop-writable-0]read-via-stream"(stdin_data);
        }

        /// Finally sends the stdin verdict: `err(io)`.
        pub fn fail_stdin() void {
            expectDone(abi.CopyOutcome.unpack(stdin_canon.@"[async-lower][future-write-1]read-via-stream"(stdin_verdict, @intFromPtr(&io_failure))), 0);
            stdin_canon.@"[future-drop-writable-1]read-via-stream"(stdin_verdict);
        }

        /// Stops reading stderr without a verdict, like a host whose output went away.
        pub fn stop_reading_stderr() void {
            stderr_canon.@"[stream-drop-readable-0]write-via-stream"(stderr_data);
        }

        /// Finally sends the stderr verdict: `err(io)`.
        pub fn fail_stderr() void {
            expectDone(abi.CopyOutcome.unpack(stderr_canon.@"[async-lower][future-write-1]write-via-stream"(stderr_verdict, @intFromPtr(&io_failure))), 0);
            stderr_canon.@"[future-drop-writable-1]write-via-stream"(stderr_verdict);
        }
    };
};
