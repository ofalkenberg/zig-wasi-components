# Troubleshooting

Find the error message you got below.
Each entry says what it means and how to fix it.

## Code generator errors

### `error: world '<name>' not found in <file>`

The world you passed to `gen` isn't declared in that file.
Right after the error, the CLI lists the worlds the file does declare, or its interfaces if it has none.

Pass the bare world name, like `client` rather than `demo:httpget/client`.
If the file only contains interfaces, write a small world that imports the one you want, as shown in [Working with WASI worlds](wasi.md).

### `error: MissingArgument`

`dump` needs a WIT file, and `gen` needs a WIT file and a world name.

### `error: UnexpectedToken` and other parse errors

The parser tells you what went wrong, but not where.
Run `wasm-tools component wit <file>` on the same file to get the exact line.

If `wasm-tools` accepts the file but `gen` doesn't, the file probably uses a WIT feature the parser doesn't support yet.

Older WIT files often trip on named multi-value returns, such as `func() -> (a: u32, b: string)`.

That syntax was removed from WIT, so return a `record` or a `tuple` instead.

### `error: UnknownType`, `UnknownInterface` or `UnknownWorld`

The file refers to a type, interface or world that it doesn't contain.
If the name is misspelled or the declaration is missing, fix that first.

If it's declared in a dependency, flatten your WIT tree with `wasm-tools component wit` first, because `gen` reads a single file and doesn't look in `deps/`.
[Working with WASI worlds](wasi.md) shows how.

Versions also have to match exactly.
For example, `include wasi:cli/imports@0.2.6` won't find a package declared as `wasi:cli@0.2.8`.

### `error: DuplicateName`

The world ends up with two functions, named imports or types with the same name, usually through `include`.
A common case is two included worlds that both include a third one.

Remove or rename one of the duplicates.
For an included item, you can rename it with `include ... with { name as other-name }`.

### `error: VersionConflict`

The world uses two versions of the same package, possibly through a `use` deep inside one of its interfaces.

Pick one version for the whole world, as explained in [Limitations](limitations.md#two-versions-of-the-same-package-in-one-world).

### `error: ReservedExportName`

The world directly exports a function named `memory`, which clashes with the core module's own memory export.
Rename the function, make it `async`, or move it into an interface.

### `error: IncludeCycle`

A world ends up including itself, directly or through other worlds.
Remove the `include` that closes the loop.

## `wasm-tools` errors

### `failed to find export of function ...`

`wasm-tools component new` expected an export that your core module doesn't have.

First check that your component has a `comptime { _ = bindings; }` block.
Without it, Zig never compiles the bindings and the module exports nothing.

If the block is there, `bindings.zig` is probably stale, or was generated for a different world than the one you pass to `embed`.

Regenerate it from the same WIT and world you embed, then rebuild.
A stale import fails the same way, with `failed to resolve import ...`.

A function missing on the Zig side fails earlier, when compiling, with `has no member named ...`.
Remember that WIT hyphens become underscores, so `format-greeting` is `format_greeting` in `wit_exports`.

### `failed to resolve import` for an `[async-lower]`, `[task-return]`, `[stream-...]` or `[thread-...]` function

Your `wasm-tools` is probably too old for the async or threading built-ins that the bindings import.

The message ends with something like ``is missing function `[async-lower]tick` that is required by the module`` or ``no top-level imported function `[thread-resume-later]` specified``.

Upgrade to the version listed in the [requirements](../README.md#requirements), for example with `cargo install wasm-tools`, and build again.

If `wasm-tools --version` already shows 1.253.0 or newer, the bindings are probably stale.
Regenerate them from the same WIT and world you pass to `embed`.

### `type mismatch for function ...: expected ... but found ...`

The core signature of an export doesn't match the WIT you passed to `embed`.

This means `bindings.zig` was generated from a different version of the WIT, so regenerate it.

### `package '...' not found`

`wasm-tools component wit` couldn't find a package your WIT depends on in its `deps/` directory.

Packages depend on each other: `wasi:sockets`, for example, also needs `wasi:io` and `wasi:clocks`.

The easiest fix is to copy a complete set from a bundled example.
`examples/http-get/wit/deps/` has all of WASI 0.2.6.

For WASI 0.3 there's no `deps/` tree to assemble.
`examples/wasi-demo-p3/wit/cli.wit` and `examples/wasi-demo-p3/wit-http/http.wit` are single files with every package their worlds need, and you can pass them straight to `gen` and `embed`.

### ``no `package` header was found in any WIT file for this package``

Your WIT file has no `package <namespace>:<name>;` line.
`gen` doesn't require one, but `wasm-tools` does, so add it at the top of the file.

### `module requires an import interface named ...` or `World ... not found` for an `@unstable` item

The generated bindings include items gated with `@unstable(feature = ...)`, such as `wasi:clocks/timezone` in WASI 0.3.3.

`wasm-tools component embed` hides those items unless the feature is enabled, so `component new` finds an import that isn't in the embedded world.

Gated worlds behave the same way.
For example, `embed` answers ``World `filter` not found`` for the WASI 0.3.3 `wasi:http/filter` world.

Pass the feature to `embed`, for example `--features clocks-timezone` or `--features http-filter`, or use `--all-features`.
The host must also provide the interface.

Gated imports you never call don't matter, because Zig only emits imports for the functions you use.

### `table __indirect_function_table must be an exported funcref table for thread.new-indirect`

Your component uses [`wasi3.Io`](std-io.md) but doesn't export its function table.
Link with `--export-table`, or set `export_table = true` on the executable in `build.zig`.

### `the async canonical option requires an async function type`

The generated bindings never cause this, so look for an `extern` you wrote by hand.

Its link name starts with `[async-lower]`, but the WIT function isn't `async`, so drop the prefix.

## Wasmtime / runtime errors

### `unknown handle index <very large number>`

A raw pointer was passed where a resource handle was expected.
Generated bindings never do this, so look at any glue code you wrote by hand.
See [Resources](resources.md) for how handles and `*State` pointers relate.

### `invalid expected discriminant` and friends

Wasmtime read back a `result` whose tag doesn't match any case.
For an `option`, the message is `invalid option discriminant`, and for a variant or enum it's `unexpected discriminant: N`.

This almost always means `bindings.zig` is stale: cases were added, removed or reordered in the WIT without regenerating the bindings.
Regenerate them, and never edit the generated file by hand.

### Garbage or `memory access out of bounds` in a returned string or list

An export returned a slice that no longer points at live memory, such as a slice of a local array or of a buffer you already freed.

The host reads the bytes after your function returns, so return static data or memory from an allocator such as `std.heap.wasm_allocator`.

### The component runs but produces wrong output

Run `wasm-tools component wit zig-out/wasm/foo.component.wasm` to print what your component actually imports and exports, as WIT.

If it doesn't match what you intended, you're probably using a stale `bindings.zig` or built against the wrong world.
Regenerate the bindings from the WIT and world you meant to use, then rebuild.

### `component imports instance wasi:http/..., but a matching implementation was not found`

Add `-S http=y` to the `wasmtime run` command line to enable `wasi:http`.

### `instance export ... has the wrong type` / `function implementation is missing`

For a WASI 0.3 component, first check that you passed `-S p3`.

If you did, your Wasmtime is probably too old, so upgrade it to the version listed in the [requirements](../README.md#requirements).

### `synchronous stream.write requires the component model more async builtins feature`

The message can also name `stream.read`, `future.read` or `future.write`.

The stream and future helpers and the `wasi3` module use synchronous built-ins that Wasmtime only enables with `component-model-more-async-builtins`.
Run WASI 0.3 components with both async flags:

```sh
wasmtime run -S p3 \
    -W component-model-async,component-model-more-async-builtins \
    --invoke 'run()' my.component.wasm
```

### `thread.index requires the component model threading feature`

Wasmtime can also report this as `` `context.get` immediate must be zero: 1 ``.

Your component uses the cooperative threading built-ins of WASI 0.3.3, which every guest built on [`wasi3.Io`](std-io.md) does.
Add `component-model-threading` to the `-W` list:

```sh
wasmtime run -S p3 \
    -W component-model-async,component-model-more-async-builtins,component-model-threading \
    my.component.wasm
```

### A task's locals turn into garbage, or the guest traps in unrelated code

A task started with `io.async`, `io.concurrent`, a group or a select runs on a fixed stack of 256 KiB by default.

There's no guard page, so a task that goes deeper silently overwrites the memory below its stack.

Move large buffers off the stack, or give tasks a bigger stack when you create the runtime:

```zig
var io_runtime: wasi3.Io = .init(std.heap.wasm_allocator, .{ .stack_size = 1024 * 1024 });
```

## Build-system surprises

### `wasi3.Io needs a wasm32-wasi guest`

The guest was compiled for `wasm32-freestanding`, which `wasi3.Io` doesn't support.

Build it for `wasm32-wasi` instead.
The rest of the pipeline stays the same, as shown in [std.Io on WASI 0.3](std-io.md#building).

### Build cache reuses stale bindings

This usually happens after editing a `.wit` file in a `deps/` directory, because passing a directory with `addDirectoryArg` doesn't track the files inside it.

Use the `addWitTreeAsInputs` helper from [Build-system integration](build-integration.md) to add each `.wit` file as an input.
