//! Top-level module for `zig_wasi_components`.
//!
//! This package implements the WebAssembly Component Model in Zig.
//! It is organized into three layers:
//!
//!   * `wit`: the parser for the WIT (Wasm Interface Type) text format.
//!   * `abi`: the canonical ABI runtime (lifting and lowering, `cabi_realloc`, `cabi_post_*`), compiled into the guest's core module.
//!   * `codegen`: turns a parsed WIT world into Zig source that wires guest exports and host imports to `abi`.
//!
//! The build pipeline is the same as `wit-bindgen` and `cargo-component` use for Rust:
//!
//!   1. Generate Zig bindings from a WIT world with `codegen`.
//!   2. Compile the Zig code to a core wasm module, with the `abi` runtime linked in.
//!   3. Wrap that module into a `.wasm` component with `wasm-tools component embed` and `component new`.
//!
//! See `LOG.md` in the repository for a running development log.

const std = @import("std");

pub const wit = @import("wit.zig");
pub const abi = @import("abi.zig");
pub const codegen = @import("codegen.zig");
pub const wasi = @import("wasi.zig");
pub const wasi3 = @import("wasi3.zig");

test {
    std.testing.refAllDecls(@This());
}
