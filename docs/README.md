# Documentation

These guides show how to build WebAssembly components in Zig with `zig-wasi-components`.
If you're new, start with [Getting started](getting-started.md), then build [your first component](workflow.md).

## Start here

- [Getting started](getting-started.md): install the tools and run the bundled examples.
- [Your first component](workflow.md): go from a `.wit` file to a component you can run.
- [The CLI](cli.md): the `dump` and `gen` commands.

## Reference

- [Generated bindings](bindings.md): what `gen` produces, the `wit_exports` convention, and how WIT types map to Zig.
- [Resources](resources.md): implementing a WIT `resource`.
- [WASI worlds](wasi.md): generating bindings for WIT spread over several files, such as `wasi:cli` and `wasi:http`.
- [The `wasi` convenience module](wasi-module.md): plain Zig calls for clocks, randomness, stdio, files, DNS, TCP and HTTP, on WASI 0.2 and 0.3.
- [std.Io on WASI 0.3](std-io.md): writing a component against `std.Io`.
- [Build-system integration](build-integration.md): a `build.zig` template that runs the whole pipeline.

## When things go wrong

- [Troubleshooting](troubleshooting.md): common errors and how to fix them.
- [Limitations](limitations.md): what isn't supported yet, with workarounds.
