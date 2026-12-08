# Limitations

These are the known gaps, with a workaround when there is one.

## Stream and future intrinsics for synchronous exports

Imports and async exports that use `stream<T>` or `future<T>` get an `intrinsics_*` namespace with the operations for each payload type, as described in [Generated bindings](bindings.md#stream-and-future-intrinsics).

Synchronous exports and methods of resources you export don't get one.
Make the export `async` if you need to create or read streams from it.

## Async methods on resources you export

An `async func` method on a resource you export is lifted as a plain synchronous function, so it can't suspend.
Async methods on resources you import work normally.

## Resource helpers when an interface is both imported and exported

If your world imports and exports the same interface, as in `import counters; export counters;` or `import counters; export main: counters;`, you don't get the `new`, `rep` and `drop` helpers for the exported resources.

Constructors and methods still work, but you can't pass your own resource as a plain `own<T>` parameter or result.
See [Resources](resources.md#handles-to-your-own-resource).

## Flags with more than 32 labels

The canonical ABI caps `flags` at 32 labels, and `wasm-tools` rejects bigger ones too.
`gen` fails with `error: Unsupported` when it finds one in a function signature.

Split the labels across several `flags` types, or use a record of `bool` fields.

## Two versions of the same package in one world

A world can't use two versions of the same package, such as `test:lib/log@1.0.0` and `test:lib/log@2.0.0`, even though `wasm-tools` allows it.

The generated Zig names leave the version out, so both would land in the same namespace, and `gen` fails with `error: VersionConflict` instead.

This also applies to versions reached through `use`, and to different interfaces of the same package.
Pick one version for the whole world.
The WIT file itself can contain several versions, as long as the world only uses one.

## HTTP request bodies in the `wasi3` module

`wasi3.http.fetch` supports methods and headers but not request bodies.
`Request` has no `body` field, so trying to send one is a compile error.

The body has to be written while `client.send` is still pending, which a single blocking call can't do.

To send a body, use the generated bindings for `wasi:http/types@0.3.3` and `wasi:http/client@0.3.3` from a [state-machine async export](bindings.md#typed-state-machine-form), and write the body stream while `send` is in flight.
The WASI 0.2 module's `wasi.http.fetch` does support bodies.

## Operating-system features behind `std.Io`

[`wasi3.Io`](std-io.md) implements the parts of `std.Io` that WASI 0.3 can express.

File permissions and owners, file locks, `realPath`, processes, memory maps and Unix domain sockets have no WASI 0.3 equivalent.
Those calls fail with the errors listed in [std.Io on WASI 0.3](std-io.md#what-is-not-available).

Task stacks have a fixed size and no guard page, so a task that overflows its stack corrupts memory instead of trapping.
[Troubleshooting](troubleshooting.md#a-tasks-locals-turn-into-garbage-or-the-guest-traps-in-unrelated-code) shows how to raise the size.

## CLI

The CLI only has the `dump` and `gen` subcommands, with no `--help` flag, version subcommand or machine-readable output.

For scripts, it exits with a non-zero code on any failure and prints errors to stderr.

Parse errors name the problem, such as `UnexpectedToken`, but not the line.
Run `wasm-tools component wit` on the same file to find it.

There is no watch mode either, so run `gen` again, or your `zig build` step, after editing the WIT.
