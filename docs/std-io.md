# std.Io on WASI 0.3

`zig_wasi_components.wasi3.Wasi3(bindings).Io` implements Zig's `std.Io` interface on top of WASI 0.3.

With it, your component uses the standard library like any other Zig program: `std.Io.Dir` and `std.Io.File` for files, `std.Io.net` for sockets, and `io.async`, `io.concurrent`, `std.Io.Group`, `std.Io.Select`, `std.Io.Queue`, `std.Io.Mutex` and the rest for concurrency.

If you'd rather call WASI functions directly, the [`wasi3` convenience module](wasi-module.md) is the lower-level option.

## What you need

Your world has to import the WASI 0.3 interfaces you use, and `wasi:cli/command@0.3.3` is the usual choice.

The backend itself only requires `wasi:cli/stdout` or `wasi:cli/stderr`, plus the monotonic and system clocks.

Filesystem support turns on by itself when the world imports `wasi:filesystem/types` and `wasi:filesystem/preopens`.

Sockets need `wasi:sockets/types`, and DNS lookups also need `wasi:sockets/ip-name-lookup`.
`randomSecure` needs `wasi:random/random` and fails with `error.EntropyUnavailable` without it.

The guest must target `wasm32-wasi` and export its function table, as shown in [Building](#building).
The backend doesn't compile for `wasm32-freestanding`.

At run time, Wasmtime needs `-W component-model-threading` on top of the usual WASI 0.3 flags.

## Setting it up

Besides the usual `comptime` pull-in of the bindings, two declarations in your root source file are enough:

```zig
const std = @import("std");
const bindings = @import("bindings");
const wasi3 = @import("zig_wasi_components").wasi3.Wasi3(bindings);

comptime {
    _ = bindings;
}

var io_runtime: wasi3.Io = .init(std.heap.wasm_allocator, .{});

// std.debug.print, std.log and panic messages go through the same
// runtime. Without this line, std pulls in its own WASI preview 1
// backend for them.
pub const std_options_debug_io = io_runtime.io();
```

Then call `io_runtime.io()` wherever a function needs an `std.Io`:

```zig
pub const wit_exports = struct {
    pub const run = struct {
        pub fn run() bindings.run_run_result {
            const io = io_runtime.io();
            const text = std.Io.Dir.cwd().readFileAlloc(io, "notes.txt", std.heap.wasm_allocator, .limited(1 << 20)) catch |err| {
                std.log.err("can't read notes.txt: {t}", .{err});
                return .{ .err = {} };
            };
            defer std.heap.wasm_allocator.free(text);
            // ...
            return .{ .ok = {} };
        }
    };
};
```

`try io_runtime.preopens(arena)` returns a `std.process.Preopens` with the entries std's own WASI startup builds: `stdin`, `stdout` and `stderr`, then each preopened directory under its guest path.

`deinit` releases everything once every future has been awaited and every group has finished, but a command component usually just lets the instance go away.

## Building

Start from the [build-integration template](build-integration.md) and change two things: the guest targets `wasm32-wasi`, and the executable exports its function table.

```zig
const wasm_target = b.resolveTargetQuery(.{
    .cpu_arch = .wasm32,
    .os_tag = .wasi,
});

// ...

guest.export_table = true;
```

On the command line, that's `-target wasm32-wasi --export-table`.
The `wasm-tools component embed` and `component new` steps don't change.

To make sure nothing pulled in WASI preview 1, check that this prints nothing for your core module:

```sh
wasm-tools print my-component.wasm | grep wasi_snapshot_preview1
```

## Running

```sh
wasmtime run -S p3 \
  -W component-model-async,component-model-more-async-builtins,component-model-threading \
  --dir .::. app.component.wasm
```

Add `-S inherit-network` for sockets and `-S allow-ip-name-lookup` for DNS.

`zig build std-io` builds `examples/std-io/`, which hashes every regular file in the directory it's given, one task per file.
It runs with the same command, using `zig-out/wasm/std-io.component.wasm`.

## Things to keep in mind

Tasks are cooperative.
A task only gives way to the others when it blocks on I/O, a timer, a lock or another task.

An export that blocks keeps the component instance to itself until it returns, though the tasks it started keep running.
So a `wasi:http` service written this way handles one request at a time.

To overlap requests, write the export in the [state-machine form](bindings.md#typed-state-machine-form) and wait through its waitable set instead of blocking.

Each task started with `async`, `concurrent`, a group or a select gets its own stack, 256 KiB by default.
Change it with `Options.stack_size`, as in `.init(gpa, .{ .stack_size = 1 << 20 })`.

There is no guard page below a task's stack, so size it for the deepest call chain the task can reach, including buffers it keeps on the stack.

If the runtime can't create a thread, `io.concurrent` fails with `error.ConcurrencyUnavailable`, and `io.async` runs the function right away instead, as std allows.

Cancellation reaches a task in any cancelable wait, including a read, a sleep, or a file or socket call.

When `io.operateTimeout` or `Batch.awaitConcurrent` times out, the operations still running are stopped before `error.Timeout` returns, so nothing keeps writing into your buffers.
In a batch, they're queued again for the next `awaitConcurrent`.

### Handles and paths

Handles follow the WASI preview 1 layout that std expects on `wasm32-wasi`.
0, 1 and 2 are stdin, stdout and stderr, and the preopened directories come next, in the order the host lists them.

`std.Io.Dir.cwd()` is handle 3, so it is the first preopen (`--dir .::.` above).
Absolute paths resolve against the preopen with the longest matching name, and a path outside every preopen is refused, with `AccessDenied` when the call can return it.

### Shared streams and shutdown

When two tasks use the same stream, say two tasks writing to stdout, their read or write calls take turns.
One call's bytes never interleave with another's.

Streaming reads, writes and seeks on the same file, and reads of the same directory listing, take turns in the same way.

`Stream.shutdown` takes effect at once.
Shutting down the receive side makes reads return end of stream, including a read another task is blocked in.

Shutting down the send side makes new writes fail with `BrokenPipe`.
A write already in flight finishes first, and the peer sees end of stream once it's done.

### Stdio errors

When the host stops taking stdout or stderr, say because the reader of a pipe went away, writes fail with `BrokenPipe`.
Other host errors show up as `InputOutput`.

If the failing write had already sent part of its data, it reports that part, and the error comes with the next write.

## What is not available

```
+--------------------------------------+-------------------------------------+
| Operation                            | Result                              |
+--------------------------------------+-------------------------------------+
| setPermissions, setOwner             | error.PermissionDenied              |
| File locks (lock, tryLock, open with | error.FileLocksUnsupported          |
| a lock)                              |                                     |
| realPath                             | error.OperationUnsupported          |
| File.hardLink (linking an open file) | error.OperationUnsupported          |
| Changing the current directory       | error.OperationUnsupported          |
| Unix domain sockets                  | error.AddressFamilyUnsupported      |
| Spawning or replacing processes      | error.OperationUnsupported          |
| Memory maps                          | error.AccessDenied                  |
| Writer.sendFile                      | std's plain read and write fallback |
| CPU clocks                           | now() is 0, clockResolution fails   |
|                                      | with error.ClockUnavailable         |
+--------------------------------------+-------------------------------------+
```

`Dir.hardLink` between two paths works.
The `ip6_only` and `allow_broadcast` bind options are ignored, because WASI 0.3 sockets have no such settings.

Permissions in `Stat` are always the std default, because WASI 0.3 doesn't expose them.

`tests/std-io.zig` exercises tasks, cancellation, every synchronization primitive, files, directories, stdin, TCP, UDP and DNS, so it's a good place to look for more usage examples.
