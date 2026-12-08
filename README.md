# WASI components (component model) support for Zig

Write WebAssembly components in Zig.

You describe your component in WIT, implement its exports in plain Zig, and get a standard `.component.wasm` file.

It runs in Wasmtime, and it can call and be called by components written in Rust or any other language.

The workflow mirrors `cargo-component`: a code generator turns your WIT world into a Zig bindings file, you compile it together with your code, and `wasm-tools` wraps the result into a component.

## What you get

Every WIT type works in both directions, from records, variants, flags and lists to resources, `map<K, V>` and fixed-length lists.

Functions can be sync or async, and streams and futures are supported for imports and exports alike.

Bindings can be generated for WASI 0.2 and WASI 0.3 worlds, such as `wasi:cli`, `wasi:filesystem`, `wasi:sockets` and `wasi:http`.

The examples ship the WIT for WASI 0.2.6 and 0.3.3, which are the versions this project is tested against.

On top of the raw bindings, a convenience module wraps the common WASI calls (clocks, randomness, stdio, files, DNS, TCP and HTTP) in ordinary Zig functions.

For WASI 0.3, there is also a `std.Io` implementation, so a component can use `std.Io.File`, `std.Io.Dir`, `std.Io.net`, `io.async`, `io.concurrent`, mutexes, queues and cancellation exactly like any other Zig program.

## Requirements

- Zig 0.18
- [`wasm-tools`](https://github.com/bytecodealliance/wasm-tools) 1.253.0 or newer
- [Wasmtime](https://wasmtime.dev) 49 or newer to run the components
- A Rust toolchain, only for the examples that use a Rust host

## A quick look

A world with one export:

```wit
package demo:hello@0.1.0;

world hello {
  export add: func(a: u32, b: u32) -> u32;
}
```

Its implementation:

```zig
const bindings = @import("bindings");

comptime {
    _ = bindings;
}

pub const wit_exports = struct {
    pub fn add(a: u32, b: u32) u32 {
        return a +% b;
    }
};
```

Generate the bindings, compile, wrap, and run:

```sh
zig_wasi_components gen hello.wit hello > bindings.zig
# compile to hello.core.wasm, see docs/workflow.md for the exact command
wasm-tools component embed hello.wit hello.core.wasm -o hello.embedded.wasm
wasm-tools component new hello.embedded.wasm -o hello.component.wasm
wasmtime run --invoke 'add(2, 3)' hello.component.wasm
# => 5
```

[Your first component](docs/workflow.md) walks through these steps in detail, and [build-system integration](docs/build-integration.md) turns them into a single `zig build` step.

## Documentation

The guides live in [`docs/`](docs/README.md).

[Getting started](docs/getting-started.md) checks your setup with the bundled examples, and the other pages cover the generated bindings, resources, WASI, `std.Io` and troubleshooting.

## Examples

Each example builds with `zig build <name>` and lands in `zig-out/wasm/`.

| Example        | What it shows                                                |
| -------------- | ------------------------------------------------------------ |
| `demo`         | Most WIT types, called from a Rust host (`examples/greeter`) |
| `dual`         | One WIT world implemented in both Zig and Rust               |
| `resource`     | A resource with a constructor, methods and a destructor      |
| `http-get`     | An outgoing HTTP request through `wasi:http`                 |
| `async-basic`  | Async exports and an async import, driven by a Rust host     |
| `stream-demo`  | Typed streams consumed by a Rust host                        |
| `wasi-demo`    | The WASI 0.2 convenience module                              |
| `wasi-demo-p3` | The WASI 0.3 convenience module, plus an HTTP service        |
| `std-io`       | A WASI 0.3 command written against `std.Io` only             |

[Getting started](docs/getting-started.md) shows how to run each one and what it should print.

## Limitations

A few corners are still missing.

For example, a sync export whose signature uses `stream<T>` or `future<T>` doesn't get stream and future helpers yet, and the blocking HTTP client of the WASI 0.3 convenience module can't send a request body.

[Limitations](docs/limitations.md) lists them all, with workarounds.

## License

The generator and runtime are released under the [MIT License](LICENSE).

Generated `bindings.zig` files can be used under the same terms.
