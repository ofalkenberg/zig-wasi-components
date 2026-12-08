# Resources

A WIT resource is state that lives in your component, while the host refers to it through an opaque handle.

This page shows how to implement one in Zig, and the rules for handling resources you export or import.

## A working example

`examples/resource/` defines a `counter` resource:

```wit
package demo:res@0.1.0;

interface counters {
  resource counter {
    constructor(initial: u32);
    increment: func();
    add: func(n: u32);
    get: func() -> u32;
  }
}

world counts {
  export counters;
}
```

Here's the whole implementation, from `examples/resource/component.zig`:

```zig
const std = @import("std");
const bindings = @import("bindings");

comptime {
    _ = bindings;
}

pub const wit_exports = struct {
    pub const counters = struct {
        pub const counter = struct {
            pub const State = struct { value: u32 };

            pub fn constructor(initial: u32) *State {
                const s = std.heap.wasm_allocator.create(State) catch unreachable;
                s.* = .{ .value = initial };
                return s;
            }

            pub fn increment(self: *State) void {
                self.value +%= 1;
            }

            pub fn add(self: *State, n: u32) void {
                self.value +%= n;
            }

            pub fn get(self: *State) u32 {
                return self.value;
            }

            pub fn destructor(self: *State) void {
                std.heap.wasm_allocator.destroy(self);
            }
        };
    };
};
```

`zig build resource` builds it, and [Getting started](getting-started.md) shows how to run it with its Rust host.

## What you write

Each exported resource gets a struct inside its interface's struct in `wit_exports`, and the bindings look up these declarations by name:

- `pub const State`, whatever your resource holds.
- `pub fn constructor(...) *State`, if the WIT declares a constructor, which allocates a new state and returns it.
- One function per method, taking `self: *State` first.
  Static functions don't take `self`.
- `pub fn destructor(self: *State) void`, which frees the state.

The destructor is optional, but without it nothing frees the state behind a dropped handle.

The host calls the constructor and gets a handle back.
Each time it passes that handle to a method, the bindings turn it back into your `*State`.
When the owner drops the handle, your `destructor` runs.

On the host side, Wasmtime's `ResourceAny` isn't dropped automatically, so a Rust host has to call `resource_drop` on each handle.

## Handles to your own resource

You can also pass your resource as a plain parameter or result.
A `borrow<counter>` parameter arrives as `*State`, just like `self`.

An `own<counter>` is a real handle of type `types.counter`, and the interface's `resources` namespace has the helpers to work with it:

```zig
const counters = bindings.demo_res_counters;
const helpers = counters.resources.counter;

pub fn create(value: u32) counters.types.counter {
    return helpers.new(allocState(value));
}

pub fn consume(c: counters.types.counter) u32 {
    const value = helpers.rep(c).value;
    helpers.drop(c);
    return value;
}
```

Here `allocState` stands for your own allocation code.
`new` wraps a state in a new handle, `rep` gives you the state behind a handle, and `drop` drops the handle, which runs `destructor`.

Handles aren't reference counted.
Every handle that `new` returns owns its state, and dropping any one of them runs `destructor`.
So never call `new` twice for the same state, or you'll free it twice.
If several handles must share one state, keep your own reference count in `State`.

When the world exports the interface under a name, as in `export main: counters;`, the helpers live in `resources_<name>` instead, such as `bindings.demo_res_counters.resources_main.counter`.

When the world also imports the same interface without a name (`import counters;`), these helpers aren't generated.
A `borrow<counter>` parameter then arrives as a plain `types.counter` instead of `*State` (see [limitations.md](limitations.md)).

## Resources you import

An imported resource is an `enum(u32) { _ }` handle that the host created.
You can pass it to imports, store it in records and return it, but never make up a handle value.

Its constructor, methods and static functions live in `bindings.<iface>.resources.<res>`.
The constructor is called `new`, each method takes the handle as its first argument, and `drop` releases a handle you own.
For example, with WASI 0.3 `wasi:http`, where `req` is a request handle you own:

```zig
const request = bindings.wasi_http_types.resources.request;

const path = request.get_path_with_query(req);
request.drop(req);
```

A `borrow<T>` of an imported resource that your export receives is only valid during the call.

The bindings drop it once your function returns, so don't keep it around, and don't drop it yourself.

The [state-machine form](bindings.md#typed-state-machine-form) of an async export is the exception, because there you have to drop borrows yourself.

Async methods of imported resources block like any other async import, and they also get a `Call` struct for starting them without waiting.
Methods whose signature mentions a `stream<T>` or `future<T>` get an intrinsics namespace.
Both are described in [bindings.md](bindings.md#calling-an-import-from-your-code), and the namespaces are listed under [stream and future intrinsics](bindings.md#stream-and-future-intrinsics).

On resources you export, async methods are still lifted as plain synchronous functions, and members don't get stream or future intrinsics yet.
See [limitations.md](limitations.md).
