# Generated bindings

`zig_wasi_components gen <wit-file> <world>` prints a single Zig file to stdout, which you usually save as `bindings.zig`.

This page covers what's in it, what your code has to provide, and how WIT types map to Zig.

Don't edit that file by hand.
Regenerate it whenever the WIT changes.

## File layout

Each imported interface gets a struct named after its full path, so `wasi:cli/stdout` becomes `bindings.wasi_cli_stdout`.

It holds the interface's `types`, a `resources` namespace for its resources, and a Zig wrapper for each function.

An inline interface, or one imported under a name like `import users: store;`, uses that name instead (`bindings.users`).

Functions the world imports directly live in `bindings.imports`.
An exported interface that defines types or resources gets a struct too, holding just those.

The rest of the file is glue for the host, which you never call yourself.

Doc comments from the WIT carry over to the generated types and wrappers, so your editor shows them.
The exception is functions the world imports directly, which lose theirs.

### When two names collide

WIT keeps interfaces, imports, exports and world types apart, but in Zig they all share one file, where `-`, `:` and `/` turn into `_`.

So `import t-dep-api: interface { ... }` and `import t:dep/api;` would both want to be `bindings.t_dep_api`.

The first one keeps the name, and the next ones get `__2`, `__3`, and so on.

Interfaces from packages are named before inline and named ones, so here the inline interface becomes `bindings.t_dep_api__2`.

Imports are named before exports.
If a world imports and exports an inline interface called `api`, you call the import through `bindings.api` and find the export's types in `bindings.api__2`.
You still implement the export as `wit_exports.api`.

When in doubt, search the generated file for the name.

## The `wit_exports` contract

The root source file of your component, the one you compile into the wasm module, must declare this:

```zig
pub const wit_exports = struct {
    // one Zig function per exported WIT function
};
```

The bindings find it through `@import("root").wit_exports`, and they don't see anything else in your file.

Names follow a few rules:

- WIT hyphens become underscores everywhere, so `format-greeting` is `format_greeting`.
- Functions of an exported interface go in a struct named after the interface: `export wasi:cli/run@0.2.6;` expects `wit_exports.run.run`.
  An interface exported under a name, as in `export main: counters;`, uses that name instead (`wit_exports.main`).
- If two exported interfaces share a name, like `t:a/api` and `t:b/api`, both use their full path: `wit_exports.t_a_api` and `wit_exports.t_b_api`.
- A resource gets its own struct inside its interface's struct, such as `wit_exports.counters.counter`, holding a `State` type, the constructor, the methods and an optional destructor.
  See [resources.md](resources.md).

## The required comptime pull-in

Every component needs this in its root file:

```zig
comptime {
    _ = bindings;
}
```

Your code never calls the export thunks, so without this line Zig never compiles `bindings.zig`.
The core module then has nothing for the host to call.

## WIT to Zig type mapping

The mapping works in both directions, in every position WIT allows: parameters, results, record fields, variant payloads and list elements.

| WIT                                | Zig                                              | Notes                                                               |
| ---------------------------------- | ------------------------------------------------ | ------------------------------------------------------------------- |
| `bool`                             | `bool`                                           |                                                                     |
| `s8` `s16` `s32` `s64`             | `i8` `i16` `i32` `i64`                           |                                                                     |
| `u8` `u16` `u32` `u64`             | `u8` `u16` `u32` `u64`                           |                                                                     |
| `f32` `f64`                        | `f32` `f64`                                      |                                                                     |
| `char`                             | `u21`                                            | An incoming surrogate or value past `0x10FFFF` traps.               |
| `string`                           | `[]const u8`                                     | UTF-8. See [memory](#memory).                                       |
| `list<T>`                          | `[]const T`                                      | See [memory](#memory).                                              |
| `list<T, N>`                       | `[N]T`                                           | Passed by value.                                                    |
| `tuple<A, B, ...>`                 | `struct { A, B, ... }`                           |                                                                     |
| `map<K, V>`                        | `[]const struct { K, V }`                        | Duplicate keys are passed through. The spec says the last one wins. |
| `option<T>`                        | `?T`                                             |                                                                     |
| `result<T, E>`                     | `union(enum) { ok: T, err: E }`                  | Export signatures use a [named alias](#synthetic-result-types).     |
| `result<_, E>`                     | `union(enum) { ok: void, err: E }`               |                                                                     |
| `result<T, _>`                     | `union(enum) { ok: T, err: void }`               |                                                                     |
| `record { x: u32, y: u32 }`        | `struct { x: u32, y: u32 }`                      | Same field order.                                                   |
| `variant { a, b(u32), c(string) }` | `union(enum) { a: void, b: u32, c: []const u8 }` |                                                                     |
| `enum { red, green, blue }`        | `enum(u8) { red, green, blue }`                  | `u8`, `u16` or `u32`, whichever fits.                               |
| `flags { read, write, exec }`      | `bitpack struct(u8) { read: bool, ... }`         | Up to 32 labels.                                                    |
| `resource foo`, `own<foo>`         | `foo`, an `enum(u32) { _ }` handle               | See [resources.md](resources.md).                                   |
| `borrow<foo>`                      | `foo`, or `*State` if you export `foo`           | See [resources.md](resources.md).                                   |
| `stream<T>`, `future<T>`           | `abi.Stream`, `abi.Future`                       | Handles. See [the intrinsics](#stream-and-future-intrinsics).       |
| `error-context`                    | `abi.ErrorContext`                               | Opaque handle.                                                      |

### Synthetic result types

When an exported function returns an `option`, a `result`, a `tuple`, or anything that contains a `result`, written inline in the signature, the bindings give that type a name: `<function>_result`.

Parameters of those kinds get `<function>_<param>`, and inside an exported interface the interface name comes first, as in `run_run_result`.

```wit
export safe-divide: func(a: u32, b: u32) -> result<u32, string>;
```

```zig
pub fn safe_divide(a: u32, b: u32) bindings.safe_divide_result {
    if (b == 0) return .{ .err = "division by zero" };
    return .{ .ok = a / b };
}
```

Use the alias rather than spelling out the union.
Zig makes every `union(enum)` declaration a distinct type, so your own copy wouldn't match the one the bindings expect.

Methods of exported resources are the exception: they don't get aliases, so declare the return type yourself, such as `union(enum) { ok: u32, err: []const u8 }`.

## Calling an import from your code

Call imports through their wrappers, which take and return plain Zig types:

```zig
const bindings = @import("bindings");

pub const wit_exports = struct {
    pub fn greet(name: []const u8) u32 {
        bindings.imports.log("about to greet");
        return @intCast(name.len);
    }
};
```

An `async func` import looks the same from your code, because its wrapper blocks until the host is done.

To start an async call without waiting for it, for example so you can cancel it later, use the `intrinsics_<name>.Call` struct next to the wrapper.
Async methods and static functions of imported resources get one too.

`call.start(args)` issues the call and returns an `abi.SubtaskResult`, and `abi.awaitSubtask` waits for it and drops the subtask.
With the `clock.tick` import of `examples/async-basic`:

```zig
var call: bindings.demo_asyncdemo_clock.intrinsics_tick.Call = .{};
const started = call.start(value);
// ... other work ...
if (abi.awaitSubtask(started) == .returned) {
    std.log.info("tick returned {d}", .{call.result()});
}
```

The host writes the results into the struct, so keep it at the same address, and keep borrowed string and list arguments alive, until the subtask is over.

`call.result()` is only valid once the status is `.returned`, and calling it again returns the same value.
Functions that return nothing don't have one.
After that, the struct can start another call.

To cancel a call that hasn't returned yet, call `abi.cancelSubtask(started.subtask)`, then release it with `abi.dropSubtask(started.subtask)`.

`cancelSubtask` returns the final status, which is still `.returned` if the call finished first, and only then does `result()` have a value.

When an argument is a list that Zig and the canonical ABI lay out differently, such as a list of records, `start` passes a converted copy.
`start` frees it right away when the callee has already read it, which is the usual case.

When `start` returns `.starting`, the copy stays until `result()` or the next `start`.
If neither will happen, because the function returns nothing or the call was canceled, call `call.releaseArguments()` once the subtask is over.

A few member names are taken by the generated namespaces: anything starting with `intrinsics_`, `types` and `resources` inside an interface, and `drop` (plus `new`, when there's a constructor) inside a resource.

A WIT function with one of those names gets an `_` appended, so `types: func()` is called as `bindings.<iface>.types_()`.

## Memory

### Arguments and import results

Strings and lists that your exports receive, and the ones that imports return, are allocated by `cabi_realloc`.

Arguments are freed when your export returns, or when an async export's task exits.
Import results stay until no export call is in flight anymore.
Copy anything you want to keep longer.

A long-running export that keeps calling imports can hold on to a lot of memory before it returns.
Once you've copied an import result, `abi.realloc_state.release(slice)` frees it right away.

`abi.realloc_state.releaseValue(value)` does the same for every string and list inside a lifted value.

### Choosing the allocator

`cabi_realloc` and the caches of the WASI convenience modules use `std.heap.wasm_allocator`.

To use another allocator, declare `wit_allocator` in the root source file of your component:

```zig
var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
pub const wit_allocator = debug_allocator.allocator();
```

It has to be known at compile time, because the host calls `cabi_realloc` to pass arguments before any of your code runs.

Results can be released in any order, so pick an allocator that frees any allocation, not only the latest one.
That rules out `FixedBufferAllocator` and `ArenaAllocator`.

### Returning strings and lists

The host reads the memory you return after your function is done, so it must outlive the call.
Return static data or allocated memory, never a slice of a local array.

Nothing frees that memory for you.
If you allocate it, for example with `std.heap.wasm_allocator`, either reuse one buffer across calls or free the previous result at the start of the next call.

## Async exports: eager vs. state-machine

An `async func` export can take one of two forms.
The bindings pick one per export, depending on whether your declaration in `wit_exports` is a function or a struct.

### Eager fn form

This is the default.
Write the export as a plain function that returns its result, and the bindings send the result to the host as soon as it returns:

```zig
pub const wit_exports = struct {
    pub const kit = struct {
        pub fn succ(value: u32) u32 {
            return value +% 1;
        }
    };
};
```

If the function hands out a `stream<T>` or `future<T>`, it may need to keep the writable end alive until the host has read it.
To do that, register a cleanup with `abi.async_cleanup.schedule(set, cleanup, ctx)` before returning.
The cleanup runs when the waitable set `set` fires, and it can call `schedule` again to wait for another step.

Concurrent calls can interleave inside one instance, as when `wasmtime serve` handles several requests at once.

Keep everything the cleanup touches behind `ctx`, usually in a small heap allocation that the cleanup frees, and never in globals.

`examples/wasi-demo-p3/http-check.zig` shows the pattern, including a future delivered with `abi.FutureDelivery`.

### Typed state-machine form

Use this form when an export needs several steps or its own per-call state, or when it must hand its result to the host before it's done.

Write the export as a struct with a `State` type, a `start` function and a `step` function.
Here's an excerpt from `examples/async-basic/component.zig`:

```zig
const abi = @import("zig_wasi_components").abi;
const greet_stream = bindings.intrinsics_demo_asyncdemo_kit_0_3_0_greet.stream0;

pub const wit_exports = struct {
    pub const kit = struct {
        pub const greet = struct {
            pub const State = struct {
                writable: abi.Stream,
                wait_set: abi.WaitableSet,
                buf: [128]u8,
            };

            pub fn start(state: *State, taskReturn: anytype, name: []const u8) abi.Step {
                const ends = greet_stream.new();
                state.writable = ends.writable;
                state.wait_set = abi.WaitableSet.init();

                const greeting = std.fmt.bufPrint(&state.buf, "Hello, {s}!", .{name}) catch "Hello!";
                _ = greet_stream.writeAsync(ends.writable, greeting);
                taskReturn(ends.readable);

                state.wait_set.join(@intFromEnum(ends.writable));
                return .{ .wait = state.wait_set.handle };
            }

            pub fn step(state: *State, event: abi.Event, p1: u32, p2: u32) abi.Step {
                _ = .{ event, p1, p2 };
                abi.WaitableSet.leave(@intFromEnum(state.writable));
                greet_stream.dropWritable(state.writable);
                state.wait_set.deinit();
                return .exit;
            }
        };
    };
};
```

The bindings keep one `State` per call in flight.
`start` runs when the call begins, and `step` runs each time the waitable set you're waiting on fires, or after a `.yield`.

Both return an `abi.Step`: `.{ .wait = set }` to keep waiting, `.yield` to let other tasks run, or `.exit` when you're done.

Call `taskReturn` with the result whenever it's ready.
For a stream, that's usually in `start`, so the host can attach a reader before you wait for the write to finish.

Its type can be `anytype`, or spelled out as `*const fn (R) void` (`*const fn () void` when the function returns nothing).

In this form, the bindings can't tell when you're done with a `borrow<T>` parameter of an imported resource.
Drop each one yourself with `bindings.<iface>.resources.<res>.drop` before calling `taskReturn`.

Up to 16 calls can be in flight at once for each `State` type, and up to 16 cleanups can be pending across all eager exports.
Going over either limit panics.

An export can't mix the two forms, so never call `abi.async_cleanup.schedule` from `start` or `step`.

## Stream and future intrinsics

Every function whose signature mentions a `stream<T>` or `future<T>` gets a namespace with typed operations for it.
That covers imported functions and imported resource methods, sync or async, and async exports.
Synchronous exports and members of resources you export don't get one yet (see [limitations.md](limitations.md)).

The namespace sits next to the function:

- interface imports: `bindings.<iface>.intrinsics_<fn>`, such as `bindings.wasi_cli_stdout.intrinsics_write_via_stream`
- functions the world imports directly: `bindings.imports.intrinsics_<fn>`
- imported resource methods: `bindings.<iface>.resources.<res>.intrinsics_<method>`, named after the WIT method even when the method itself got an `_` suffix (a constructor's is `intrinsics_constructor`)
- async exports: `bindings.intrinsics_<full_export_path>`, such as `intrinsics_demo_asyncdemo_kit_0_3_0_greet`, or `bindings.intrinsics_<fn>` for a function the world exports directly

Inside, each stream or future in the signature gets its own sub-namespace, numbered across parameters and results: `stream0`, `future1`, and so on.
Each one contains:

- `T`, the payload type (`void` for a bare `stream` or `future`).
- `new()`, which creates a fresh pair of `readable` and `writable` ends.
- `read`, `write`, `readAsync` and `writeAsync`.
  Reads take a `[]T` and writes a `[]const T`, or a `*T` and `*const T` for a future.
  They exist when there's no payload, or when it's a bool, integer, float, char, enum, flags or handle, because only those have the same layout in Zig and in the canonical ABI.
- `readRaw`, `writeRaw`, `readRawAsync` and `writeRawAsync`, which always exist.
  They take the address of a buffer in canonical layout, plus an element count for a stream.
  For strings, records and other compound payloads, size that buffer with `elem_size` and `elem_align`, and convert each element with `lift(base)` and `lower(value, base)`.
  `lift` converts lists inside the element in place, so lift each element only once.
- `cancelRead`, `cancelWrite`, their `Async` variants, `dropReadable` and `dropWritable`.

Every copy returns an `abi.CopyOutcome`.
`.done` carries how many elements were copied (`progress`), which can be fewer than you asked for, and a `result` that tells you if the other end was dropped.
`.blocked` means an async copy is still in flight.

Keep the buffer of a blocked copy alive until its completion event arrives.
A single copy moves at most `abi.max_copy_len` elements (2^28 - 1), and the helpers cut longer buffers down to that length.

For the common loops, `abi` has generic helpers that take one of these namespaces as a comptime parameter: `abi.streamWriteAll(ns, writable, data)`, `abi.streamDrainBytes(ns, gpa, readable, max)` and `abi.futureAwait(ns, readable)`.

Be careful with the writable end of a future.
It must deliver its value, or see the reader drop its end, before you drop it, and `cancelWrite` traps when no write is in flight.

Cancelling a pending write and then dropping the end doesn't work either: if the cancel wins, the drop traps.

`abi.FutureDelivery(ns)` gets this right for you.
`start(writable, value)` parks the write, then `finish()` waits for it to complete and drops the end.
If your own waitable set has already seen the write complete, call `reap()` instead.

The pending write points into the struct, so don't move it between `start` and `finish` or `reap`.
