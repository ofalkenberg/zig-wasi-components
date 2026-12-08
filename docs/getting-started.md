# Getting started

This page lists the tools you need and runs the bundled examples.
Once they work, your setup is ready for [your first component](workflow.md).

## What you need

- Zig `0.18.0-dev.1725+92560fcad` or newer.
- [`wasm-tools`](https://github.com/bytecodealliance/wasm-tools) on your `PATH` (`cargo install wasm-tools`).
- [Wasmtime](https://wasmtime.dev) 51 or newer to run components.
- A Rust toolchain, only for the examples with a Rust host: `demo`, `dual`, `resource`, `async-basic` and `stream-demo`.
- `cargo-component`, only for the Rust half of `dual` (`cargo install cargo-component`).

If you're stuck on an older Wasmtime, `wasmtime run --invoke` needs 33 or newer, `wasi-demo-p3` needs 46 or newer, and `std-io` needs 51.

The Rust hosts embed their own Wasmtime, so your CLI version doesn't matter for them.

## Build the code generator

```sh
zig build
```

This builds `zig-out/bin/zig_wasi_components`, the [CLI](cli.md) that turns WIT into Zig bindings.

## Build the examples

Each example has its own build step, and a plain `zig build` doesn't build them.

```sh
zig build demo         # zig-out/wasm/greeter.component.wasm
zig build dual         # zig-out/wasm/math.component.wasm
zig build resource     # zig-out/wasm/counts.component.wasm
zig build http-get     # zig-out/wasm/http-get.component.wasm
zig build async-basic  # zig-out/wasm/async-basic.component.wasm
zig build stream-demo  # zig-out/wasm/stream-demo.component.wasm
zig build wasi-demo    # zig-out/wasm/wasi-demo.component.wasm
zig build wasi-demo-p3 # zig-out/wasm/wasi-demo-p3.component.wasm
                       # and zig-out/wasm/wasi-http-check.component.wasm
zig build std-io       # zig-out/wasm/std-io.component.wasm
```

The sections below show how to run each one.

### The greeter demo

The greeter uses most WIT types: records, lists, variants, options, results, tuples, flags, `char` and `string`.

It imports `log`, `origin` and `label-point` from its host, so `wasmtime run --invoke` refuses to start it.
Run it with the bundled Rust host instead:

```sh
cargo build --release --manifest-path examples/greeter/rust-host/Cargo.toml
./examples/greeter/rust-host/target/release/host \
  zig-out/wasm/greeter.component.wasm
```

The host calls every export and prints one line per result.
The last line should be `OK: Rust <-> Zig component interop (both directions) verified.`

### The dual demo

`dual` implements the same `math` world, with a single `add: func(a: u32, b: u32) -> u32` export, once in Zig and once in Rust.
One Rust host loads both:

```sh
cargo build --release --manifest-path examples/dual/host/Cargo.toml
(cd examples/dual/rust-impl && cargo component build --release)

./examples/dual/host/target/release/dual-host \
  zig-out/wasm/math.component.wasm \
  examples/dual/rust-impl/target/wasm32-wasip1/release/math.wasm
```

The host calls `add(2, 3)` on both components and checks that each returns `5`.

### The resource demo

`resource` implements a `counter` resource with a constructor, methods and a destructor.

```sh
cargo build --release --manifest-path examples/resource/host/Cargo.toml
./examples/resource/host/target/release/counts-host \
  zig-out/wasm/counts.component.wasm
```

Expect:

```
counter1 = 17
counter2 = 150
OK: resource lifecycle (constructor -> methods -> drop) verified.
```

[Resources](resources.md) explains how to write one.

### The http-get demo

`http-get` fetches `https://example.com/` through `wasi:http` and prints `HTTP 200` followed by the page:

```sh
wasmtime run -S http=y zig-out/wasm/http-get.component.wasm
```

Its WIT is a `deps/` tree that the build flattens with `wasm-tools component wit` before generating bindings.
[WASI worlds](wasi.md) shows how to do the same in your own project.

### The async-basic demo

`async-basic` has async exports and calls an async host import.
Run it with its Rust host:

```sh
cargo build --release --manifest-path examples/async-basic/rust-host/Cargo.toml
./examples/async-basic/rust-host/target/release/host \
  zig-out/wasm/async-basic.component.wasm
```

Expect:

```
succ(41) = 42
measure("hello async") = 11
relay(7) = 71 (host tick -> 70, guest +1 -> 71)
greet("wasmtime") -> "Hello, wasmtime!"
promise(21) -> 42
OK
```

### The stream-demo demo

`stream-demo` returns typed streams, a `stream<u32>` and a `stream<u64>`, to a Rust host:

```sh
cargo build --release --manifest-path examples/stream-demo/rust-host/Cargo.toml
./examples/stream-demo/rust-host/target/release/host \
  zig-out/wasm/stream-demo.component.wasm
```

Expect:

```
squares(8)    -> [1, 4, 9, 16, 25, 36, 49, 64]
fibonacci(10) -> [0, 1, 1, 2, 3, 5, 8, 13, 21, 34]
OK
```

### The wasi-demo demo

`wasi-demo` tries the WASI 0.2 [convenience module](wasi-module.md): clocks, randomness, stdio, environment, a file round trip in the preopened directory, a DNS lookup and an HTTPS request.

```sh
wasmtime run \
    -S http=y -S allow-ip-name-lookup \
    --env HOME=/home/user --dir /tmp \
    zig-out/wasm/wasi-demo.component.wasm hello world
```

It prints one section per feature, then `status = 200` for the request to `https://example.com/` and the start of the page.

### The wasi-demo-p3 demo

`wasi-demo-p3` does much the same with the WASI 0.3 module, against `wasi:cli/command@0.3.3`.
It prints what it finds and ends with `done`.

```sh
wasmtime run -S p3,inherit-network=y,allow-ip-name-lookup=y \
    -W component-model-async,component-model-more-async-builtins \
    --dir . zig-out/wasm/wasi-demo-p3.component.wasm
```

The same step builds `wasi-http-check.component.wasm`, an HTTP service that makes an outgoing request for each request it receives:

```sh
wasmtime serve -S p3,cli \
    -W component-model-async,component-model-more-async-builtins \
    zig-out/wasm/wasi-http-check.component.wasm
```

From another terminal, run `curl -i http://127.0.0.1:8080/`.
The response carries an `x-upstream-status` header with the status of the service's own outgoing request, which should be `200`.

### The std-io demo

`std-io` is a WASI 0.3 command written only against `std.Io`.
It hashes every regular file in the directory it's given, one concurrent task per file.

```sh
wasmtime run -S p3 \
  -W component-model-async,component-model-more-async-builtins,component-model-threading \
  --dir .::. zig-out/wasm/std-io.component.wasm
```

Each digest should match what `shasum -a 256` prints for the same file.
[std.Io on WASI 0.3](std-io.md) explains how to write your own.

## Next

Build [your first component](workflow.md).

If you're writing your own Rust host, `examples/greeter/rust-host/` and `examples/resource/host/` are good starting points.
