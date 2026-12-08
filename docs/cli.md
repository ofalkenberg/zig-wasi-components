# The CLI

`zig_wasi_components` generates Zig bindings from a WIT file.
`zig build` puts it in `zig-out/bin/`, and the examples on this page assume that directory is on your `PATH`.

```
zig_wasi_components dump <wit-file>           describe a WIT file
zig_wasi_components gen  <wit-file> <world>   emit Zig bindings to stdout
```

Running it without arguments prints this usage.
There is no `--help` flag.

## Input files

Both commands read a single `.wit` file and never look in `deps/` directories.
`gen` also needs everything the chosen world refers to, including types and interfaces from other packages, to be in that file.

For a WIT tree spread over several files, flatten it into one file with `wasm-tools component wit` first, as shown in [WASI worlds](wasi.md).

## `dump`

`dump` prints a summary of the file: its package, its worlds with their imports and exports, and any other packages it contains.

Use it to check that a file parses and to find the world name to pass to `gen`.

```sh
$ zig_wasi_components dump examples/greeter/greeter.wit
package demo:greeter@0.1.0
  1 world(s), 0 interface(s), 0 dep(s)
  world greeter:
    import log (func)
    import origin (func)
    import label-point (func)
    export greet (func)
    export sum (func)
    ...
```

When the file doesn't parse, you only get an error name such as `error: UnexpectedToken`, with no line number.
Run `wasm-tools component wit` on the same file to find the line.

## `gen`

`gen` writes the bindings for one world to stdout:

```sh
zig_wasi_components gen examples/greeter/greeter.wit greeter > bindings.zig
```

The world is a bare name, the one after the `world` keyword.
For `world client` in package `demo:httpget`, pass `client`, not `demo:httpget/client`.

If the world isn't in the file, `gen` says so and lists the worlds it found, or the interfaces when the file has no world at all:

```
$ zig_wasi_components gen examples/http-get/wit/deps/sockets/udp.wit udp
error: world 'udp' not found in examples/http-get/wit/deps/sockets/udp.wit
       this file declares no worlds, only interfaces and/or types.
       'gen' needs a `world <name> { ... }` declaration; try `dump` to inspect the file.
       interfaces in this file:
         - udp
```

An error such as `error: UnknownInterface`, `error: UnknownType` or `error: UnknownWorld` means the world refers to something that isn't in the file.
Pass the flattened WIT instead.

[Generated bindings](bindings.md) describes what's in the output.
To run `gen` from `build.zig`, capture its stdout with `captureStdOut(.{ .basename = "bindings.zig" })`, or start from the template in [Build-system integration](build-integration.md).

## Exit status

The CLI exits with 0 on success and when run without arguments.
Any error, such as missing arguments, a missing world, a parse error, an unreadable file or an unknown command, exits with a non-zero status and a message on stderr.
