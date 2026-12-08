# Your first component

This walkthrough builds a small component by hand: one function adds two numbers, and the other greets someone by name.

Run the commands from the root of a `zig-wasi-components` checkout, after `zig build`.
Once it works, [Build-system integration](build-integration.md) turns the same steps into one command, `zig build component`.

## 1. Write the WIT

```sh
mkdir -p tmp/hello
```

Save this as `tmp/hello/hello.wit`:

```wit
package demo:hello@0.1.0;

world hello {
  export add: func(a: u32, b: u32) -> u32;
  export greet: func(name: string) -> string;
}
```

Keep the `package` line.
`gen` works without it, but `wasm-tools component embed` then fails with ``no `package` header was found in any WIT file for this package``.

Check that the file parses:

```sh
./zig-out/bin/zig_wasi_components dump tmp/hello/hello.wit
```

You should see `world hello` with two `export` lines.

## 2. Generate the bindings

```sh
./zig-out/bin/zig_wasi_components gen tmp/hello/hello.wit hello \
  > tmp/hello/bindings.zig
```

The generated file exports one function per WIT export, and each of them calls the matching function in your `wit_exports`.
[Generated bindings](bindings.md) describes the file in detail.

## 3. Implement the exports

Save this as `tmp/hello/component.zig`:

```zig
const std = @import("std");
const bindings = @import("bindings");

comptime {
    _ = bindings;
}

pub const wit_exports = struct {
    pub fn add(a: u32, b: u32) u32 {
        return a +% b;
    }

    pub fn greet(name: []const u8) []const u8 {
        const prefix = "Hello, ";
        const buf = std.heap.wasm_allocator.alloc(u8, prefix.len + name.len + 1) catch return prefix;
        @memcpy(buf[0..prefix.len], prefix);
        @memcpy(buf[prefix.len..][0..name.len], name);
        buf[buf.len - 1] = '!';
        return buf;
    }
};
```

The `comptime { _ = bindings; }` block is required.
Without it, nothing references `bindings.zig`, so Zig never compiles it and the module ends up exporting none of your functions.

The bindings look for your functions in a public `wit_exports` struct in the root source file.

WIT names become Zig names with hyphens turned into underscores, so `format-greeting` becomes `format_greeting`.

If a name doesn't match, the build fails with an error like `struct 'component.wit_exports' has no member named 'greet'`.

`greet` allocates its result and never frees it.
That's fine for a demo, but a long-running component should reuse a buffer or free the previous result on the next call.

## 4. Compile to a core module

```sh
zig build-exe -fno-entry -OReleaseSmall -target wasm32-freestanding -rdynamic \
  --dep zig_wasi_components --dep bindings -Mroot=tmp/hello/component.zig \
  -Mzig_wasi_components=src/root.zig \
  --dep zig_wasi_components -Mbindings=tmp/hello/bindings.zig \
  --name hello \
  -femit-bin=tmp/hello/hello.core.wasm
```

`-fno-entry` is there because a component has no `main`.
`-rdynamic` keeps every `export fn` in the module's exports, since nothing inside the module calls them.

The `--dep` and `-M` flags declare three modules: your `component.zig` as `root`, the generated `bindings`, and the `zig_wasi_components` runtime from `src/root.zig`.
`root` depends on the other two, and `bindings` depends on `zig_wasi_components`.

## 5. Wrap it as a component

```sh
wasm-tools component embed tmp/hello/hello.wit tmp/hello/hello.core.wasm \
  -o tmp/hello/hello.embedded.wasm
wasm-tools component new tmp/hello/hello.embedded.wasm \
  -o tmp/hello/hello.component.wasm
```

`embed` attaches the WIT world to the core module, and `new` turns the result into a component.

If either step complains about an import or export, `bindings.zig` is probably out of date.
Regenerate it whenever you change the WIT.

## 6. Run it

```sh
wasmtime run --invoke 'add(2, 3)' tmp/hello/hello.component.wasm
# => 5

wasmtime run --invoke 'greet("world")' tmp/hello/hello.component.wasm
# => "Hello, world!"
```

## Next steps

To call the host, add an import such as `import log: func(msg: string);` to the world and regenerate the bindings.
Your exports can then call it as `bindings.imports.log(...)`.

A component with imports only runs in a host that provides them, so `wasmtime run --invoke` won't start it anymore.
The Rust host in `examples/greeter/rust-host/` shows how to supply them.

Records, variants, lists and the other WIT types work the same way, and [Generated bindings](bindings.md) gives the Zig type for each one.

For resources, see [Resources](resources.md) and the runnable `examples/resource/`.
