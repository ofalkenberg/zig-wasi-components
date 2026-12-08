# Regression checks

Run the native tests and the component regressions from the repository root:

```sh
zig build test test-components
zig test src/root.zig -O ReleaseFast
```

`test-components` uses the Zig executable that started the build.
It needs Python 3, `wasm-tools` 1.253.0 or newer, and Wasmtime 49 or newer on `PATH`.

It checks the fixture WIT with the reference parser, then compiles the generated bindings and validates the components in Debug and ReleaseSmall.

The WASI 0.3.3 fixtures build the `wasi:cli` `imports` and `command` worlds and the `wasi:http` `service` and `filter` worlds, with the service in both export forms.

They keep every generated import alive, optional interfaces included, so `component new` checks each one against its world.

The `wasi:http` `middleware` world has no fixture yet.

The runtime fixtures check returned values in Wasmtime.
Imported calls use a second component as their implementation.
Temporary build files are removed when the runner exits.
The HTTP failure fixture fails while finishing its request body, before a network request is sent.

The `std.Io` fixtures share `checks.zig`, print one `ok: <check>` line per check, and the runner compares the whole output.
They are built for `wasm32-wasi` with an exported function table, must not import WASI preview 1, and run under Wasmtime with `component-model-threading`.

`std-io.zig` drives the `wasi3.Io` backend through `std.Io` alone: tasks and cancellation, the synchronization primitives, files in a temporary preopen, stdin, TCP, UDP and DNS.

`std-io-minimal.zig` runs the same backend in a world that only imports stdout and the clocks, so it has to work without stdin, files or sockets.

`held-verdict.zig` reads stdin from and writes stderr to `held-verdict-provider.zig`, which ends each stream without sending its verdict.
Wasmtime always sends the verdict with the end of the stream, so that's the only way to make a read or a write wait on one.
The fixture cancels that read and that write, then checks that the next one still gets the verdict.

`short-write.zig` runs under a file size limit, so the host writes part of a file write before it fails.
The host doesn't say how much it stored, so the call must report the host's error, not a count nobody confirmed.

The following failures were reproduced against the original implementation
at `a01bf3d9264abe4f4cc2136481bd9856bc5c7a3b`. The fixes and their regression
coverage are deliberately tied to those failures.

1. **Named types resolved in the wrong interface.** Two exported interfaces
   defining different `item` records generated a thunk using the first
   interface's record for the second interface. Renaming a type through two
   `use` statements also failed with `UnknownType`. Resolving fields of a
   used record in the importing interface could change a `u64` field into
   that interface's same-named `u8` alias. Resolution now follows scoped
   aliases and retains the defining scope during every recursive ABI walk.
   World and inline-interface uses, including types from included worlds,
   are registered explicitly. Interface type references are qualified so
   world aliases cannot make them ambiguous. `scopes.wit` checks duplicate
   names, transitive renames, conflicting nested names, included worlds,
   inline interfaces, and values greater than `2^32`. The native resolver
   test checks the exact size, alignment, flat types, scope restoration,
   and rejection of an unrelated interface's name.

2. **Generated identifiers were invalid or collided.** A valid `%type`
   parameter produced `_a_@"type"`; `%align` and `%volatile` fields were
   unescaped; an exported `p0` parameter collided with its core ABI input;
   two exported resources named `item` both declared `_resource_new_item`;
   a `c-int` record became `c_int`, which shadows a Zig C-ABI primitive.
   Complete identifiers now convert dashes first, then run the result
   through Zig's identifier formatter. A snake name that lands on a
   keyword or a primitive still gets escaped. Identifier fragments are
   escaped only after composition where necessary, lifted parameters have
   the same private prefix as imported parameters, and constructor helpers
   include their interface's ABI name. `identifiers` exercises keyword
   fields, functions, and parameters in both directions. It also carries a
   `c-int` record and a `c-long` function that returns a list, so the
   escape holds for a type, a function, and a generated return type.
   `resources` constructs both resource types, checks their distinct values,
   and verifies one destructor call per resource.

3. **Nested and repeated stream/future indices were wrong.** The old walker
   numbered `stream<future<u64>>` as stream 0, future 1. Component creation
   failed with `stream.new requires a stream type`. A global visited set
   also skipped repeated uses of a named stream type. The walker now visits
   payloads before their enclosing handle and suppresses only cycles on
   the active path, matching the reference
   [wit-parser traversal](https://github.com/bytecodealliance/wasm-tools/blob/4a72fcd2edb281073b466798bc4e111be2823c82/crates/wit-parser/src/lib.rs#L1377-L1438).
   Each payload retains its defining type scope. The native test asserts
   all five indices for two nested occurrences plus a result. `async-types`
   creates and transfers the affected handles through composed components.

4. **Payloadless futures did not compile with `futureAwait`.** Their generated
   namespace has `T = void` but no `elem_size`, `elem_align`, or `lift`.
   `futureAwait` now uses a zero-byte buffer and produces a completed `void`
   value for that namespace. The native test distinguishes completion from
   cancellation; `async-types` delivers and awaits an actual payloadless
   future across components.

5. **Zero-size canonical reallocations trapped in Debug.** Incoming empty
   lists reached Zig's `rawAlloc`, which requires a positive size. Realloc
   now returns a non-null aligned dangling pointer for size zero, with old
   arena storage reclaimed at the existing reset point. The native test
   checks new allocations and shrinking to zero at alignments 1, 2, 4, and
   8. Empty and nonempty lists are both exercised in component calls. This
   preserves the alignment required by the
   [canonical ABI](https://github.com/WebAssembly/component-model/blob/main/design/mvp/CanonicalABI.md).

6. **Nested optional values silently lost a state.** An identity function
   for `option<option<u32>>` returned `none` when passed `some(none)`.
   A nested `null` literal inherited the outer optional type. Flat and
   memory lifting now give an optional payload its exact child type before
   wrapping it in the outer optional. The expected Zig type is propagated
   through aliases, records, variants, results, tuples, arrays, and lists;
   this also avoids manufacturing fresh anonymous union types. `options`
   checks every presence state through four optional layers, result
   payloads, lists, records, variants, fixed lists, indirect parameters,
   imported returns, and a future payload.

7. **Lists of anonymous results did not compile.** Lifting
   `list<result<u32, string>>` emitted several separate anonymous unions for
   its slice and buffer. Zig correctly rejected assigning one slice to the
   other. List lifting now derives the element type from the destination
   slice and reuses it for allocation, alignment, and element loads.
   `options` round-trips empty and mixed success/error lists, as well as
   lists containing nested optional results.

8. **Unterminated trailing block comments were accepted.** The parser
   accepted `package demo:x; world w {} /*`, while the reference parser
   rejected it. Trivia scanning now returns `UnexpectedEof` when comment
   nesting remains open. Native tests cover comments at the beginning,
   after a package, after a complete world, and nested comments, with a
   closed nested comment as a positive control.

9. **HTTP body errors caused a second resource drop.** Finishing a one-byte
   body with `Content-Length: 2` returned an error and consumed the body;
   the deferred error cleanup then dropped the consumed handle. Wasmtime
   trapped with `unknown handle index 2`. The ownership flag is now set
   before calling `finish`, whose argument is owned in the
   [vendored WIT contract](../examples/wasi-demo/wit/deps/http/types.wit).
   `http-finish.zig` verifies that this exact mismatch returns `BodyFailed`
   without trapping in either build mode.

Validation on 2026-12-08 used Zig `0.18.0-dev.1725+92560fcad`, wasm-tools `1.264.0`, and the Wasmtime CLI `51.0.1`.

Native Debug tests passed 90/90, and the library's ReleaseFast tests passed 89/89.

Component regressions passed in both modes, and every example built with:

```sh
zig build demo dual resource http-get async-basic stream-demo wasi-demo wasi-demo-p3 std-io
```

The Rust hosts for greeter, resource, async-basic and stream-demo printed the output that `docs/getting-started.md` expects.
They lock Wasmtime 45.0.0, and 45.0.2 for stream-demo.

The dual host only ran against the Zig component, because `cargo-component` wasn't installed to build the Rust implementation.

The runtime checks used the commands from `docs/getting-started.md`, with temporary preopened directories.

The http-get and wasi-demo commands completed their HTTPS requests with status 200, and wasi-demo also passed its file round trip and DNS lookup.

wasi-demo-p3 passed its file round trip, clock and DNS checks, and the WASI 0.3 HTTP service answered two concurrent requests with `x-upstream-status: 200`.

std-io hashed four files, an empty one included, to the same digests as `shasum -a 256`.

The minimum versions in the user docs come from running the component regressions and every example step against older releases.
wasm-tools 1.253.0 passes everything.

1.252.0 can't wrap the cooperative threading built-ins, such as `[thread-resume-later]`, that `std-io` and the `std.Io` fixtures import.

1.240.0 can't wrap async imports or stream intrinsics, which 1.241.2 can.

Wasmtime 49.0.7 passed the component regressions and ran http-get, wasi-demo, wasi-demo-p3, the HTTP service and std-io.

Wasmtime releases before 49 aren't supported.

These tests establish the listed counterexamples and their corrected behavior.

Full WASI 0.3 conformance, exhaustive cancellation and scheduling behavior, and all malformed ABI inputs remain unproven.
