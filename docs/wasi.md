# Working with WASI worlds

WASI packages such as `wasi:cli`, `wasi:io`, `wasi:filesystem` and `wasi:http` ship as directories of `.wit` files that `use` types from each other.

`gen` reads a single file and doesn't follow a `deps/` tree, so you flatten the world and its dependencies into one file first.

## The recipe

```sh
wasm-tools component wit <wit-dir> > resolved.wit
zig_wasi_components gen resolved.wit <world-name> > bindings.zig
```

`<wit-dir>` is the directory that holds your own package, with the WASI packages in a `deps/` subdirectory:

```
my-component/
  wit/
    world.wit            <- declares your package and world
    deps/
      cli/...            <- verbatim copy of wasi:cli
      io/...
      clocks/...
      ...
```

`wasm-tools` finds the dependencies by itself.
It prints your package and every package under `deps/` as one multi-package WIT document, which `gen` reads directly.

`wasm-tools` leaves out items marked `@unstable` unless you enable their feature with `--features <name>` or `--all-features`.
Pass the same flag when you flatten and when you run `component embed`.

Keep `resolved.wit` outside the WIT directory.
Otherwise the world is declared twice, and the next `wasm-tools` command on that directory fails with `duplicate item named <world-name>`.

[Build-system integration](build-integration.md) shows how to run these steps from `build.zig`.

## Example: a `wasi:cli` command

This component exports `wasi:cli/run`, the function Wasmtime calls when it runs a component as a command.

The commands below run from the root of this repository, after building the CLI as shown in [Getting started](getting-started.md).

Start by copying the WASI 0.2.6 dependencies from a bundled example:

```sh
mkdir -p tmp/hello-wasi
cp -r examples/http-get/wit/deps tmp/hello-wasi/deps
```

Declare the world in `tmp/hello-wasi/world.wit`:

```wit
package demo:hellowasi;

world hello-wasi {
  include wasi:cli/imports@0.2.6;
  export wasi:cli/run@0.2.6;
}
```

`include` brings in every interface that `wasi:cli/imports` imports, such as stdio, `wasi:io/streams`, the filesystem and sockets.

Flatten it and generate the bindings:

```sh
wasm-tools component wit tmp/hello-wasi > tmp/hello-wasi-resolved.wit
./zig-out/bin/zig_wasi_components gen tmp/hello-wasi-resolved.wit hello-wasi \
  > tmp/hello-wasi/bindings.zig
```

Then implement `run` in `tmp/hello-wasi/component.zig`.
The exported interface becomes a struct in `wit_exports` named after its bare name, `run`:

```zig
const std = @import("std");
const bindings = @import("bindings");

comptime {
    _ = bindings;
}

pub const wit_exports = struct {
    pub const run = struct {
        pub fn run() bindings.run_run_result {
            const stdout = bindings.wasi_cli_stdout.get_stdout();
            defer bindings.wasi_io_streams.resources.output_stream.drop(stdout);
            _ = bindings.wasi_io_streams.resources.output_stream
                .blocking_write_and_flush(stdout, "hello from zig\n");
            return .{ .ok = {} };
        }
    };
};
```

[Generated bindings](bindings.md) explains how WIT names map to Zig, and searching `bindings.zig` for a WIT name is the quickest way to find what it became.

`examples/http-get/component.zig` uses more of the `wasi:io` and `wasi:cli` APIs.

Finally, build and run it:

```sh
zig build-exe -fno-entry -OReleaseSmall -target wasm32-freestanding -rdynamic \
  --dep zig_wasi_components --dep bindings -Mroot=tmp/hello-wasi/component.zig \
  -Mzig_wasi_components=src/root.zig \
  --dep zig_wasi_components -Mbindings=tmp/hello-wasi/bindings.zig \
  --name hello-wasi \
  -femit-bin=tmp/hello-wasi/hello.core.wasm

wasm-tools component embed tmp/hello-wasi tmp/hello-wasi/hello.core.wasm \
  --world demo:hellowasi/hello-wasi \
  -o tmp/hello-wasi/hello.embedded.wasm
wasm-tools component new tmp/hello-wasi/hello.embedded.wasm \
  -o tmp/hello-wasi/hello.component.wasm

wasmtime run tmp/hello-wasi/hello.component.wasm
# => hello from zig
```

`component embed` accepts either the WIT directory or the flattened file.
`--world` is optional while your package declares a single world.

## Bindings for a single interface

To get the types and imports of just one interface, declare a small world that imports it.

For example, this generates the UDP socket bindings and what they depend on, without any of `wasi:cli` or `wasi:http`:

```sh
mkdir -p tmp/udp
cp -r examples/http-get/wit/deps tmp/udp/deps

cat > tmp/udp/world.wit <<'EOF'
package local:udp-demo;

world udp-only {
    import wasi:sockets/udp@0.2.6;
    import wasi:sockets/udp-create-socket@0.2.6;
    import wasi:sockets/network@0.2.6;
    import wasi:sockets/instance-network@0.2.6;
}
EOF

wasm-tools component wit tmp/udp > tmp/udp-resolved.wit
./zig-out/bin/zig_wasi_components gen tmp/udp-resolved.wit udp-only \
  > tmp/udp-bindings.zig
```

## Files that are already flattened

A WIT file that already contains every package it uses can go straight to `gen`.

That includes the WIT that `wasm-tools component wit` prints for an existing component, and the two flattened WASI 0.3.3 files bundled with the examples: `examples/wasi-demo-p3/wit/cli.wit` (world `command`) and `examples/wasi-demo-p3/wit-http/http.wit` (world `service`).

`gen` needs a world, though.
Passing it an interface file such as `deps/sockets/udp.wit` fails with `WorldNotFound`, and an unflattened world fails with `UnknownInterface`, `UnknownWorld` or `UnknownType` as soon as it reaches into another package.
[Troubleshooting](troubleshooting.md) covers both errors.
