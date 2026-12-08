# Build-system integration

Running `gen`, the Zig compiler and `wasm-tools` by hand gets old quickly.
This page gives you a `build.zig` that runs the whole pipeline in a single `zig build` step.

## Add the dependency

`zig fetch --save <url>` adds the package to your `build.zig.zon` as `zig_wasi_components`, with its `url` and `hash` filled in.
To use a local checkout instead, point the entry at it:

```zig
.dependencies = .{
    .zig_wasi_components = .{
        .path = "../zig-wasi-components",
    },
},
```

## Template `build.zig`

This builds one component end to end, calling `wasm-tools` from your `PATH`.
Replace `my-world`, `wit/my-package.wit` and `src/component.zig` with your own world name and paths.

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    // The generator runs on the build machine.
    const zwc = b.dependency("zig_wasi_components", .{
        .target = b.graph.host,
        .optimize = optimize,
    });
    const zwc_mod = zwc.module("zig_wasi_components");
    const gen_exe = zwc.artifact("zig_wasi_components");

    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });

    // Generate bindings.zig from the WIT.
    const gen = b.addRunArtifact(gen_exe);
    gen.addArg("gen");
    gen.addFileArg(b.path("wit/my-package.wit"));
    gen.addArg("my-world");
    const bindings = gen.captureStdOut(.{ .basename = "bindings.zig" });

    // Compile your code and the bindings into a core wasm module.
    const guest_mod = b.createModule(.{
        .root_source_file = b.path("src/component.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSmall,
        .imports = &.{
            .{ .name = "zig_wasi_components", .module = zwc_mod },
        },
    });
    guest_mod.addAnonymousImport("bindings", .{
        .root_source_file = bindings,
        .imports = &.{
            .{ .name = "zig_wasi_components", .module = zwc_mod },
        },
    });

    const guest = b.addExecutable(.{
        .name = "my-component",
        .root_module = guest_mod,
    });
    guest.entry = .disabled;
    guest.rdynamic = true;

    // Wrap the core module into a component.
    const embed = b.addSystemCommand(&.{ "wasm-tools", "component", "embed" });
    embed.addFileArg(b.path("wit/my-package.wit"));
    embed.addArtifactArg(guest);
    embed.addArgs(&.{ "--world", "my-world" });
    const embedded = embed.addPrefixedOutputFileArg("-o", "embedded.wasm");

    const new = b.addSystemCommand(&.{ "wasm-tools", "component", "new" });
    new.addFileArg(embedded);
    const component = new.addPrefixedOutputFileArg("-o", "my-component.component.wasm");

    const install = b.addInstallFile(component, "wasm/my-component.component.wasm");
    const step = b.step("component", "Build the component");
    step.dependOn(&install.step);
}
```

`zig build component` then produces `zig-out/wasm/my-component.component.wasm`.

In `src/component.zig`, `@import("bindings")` gives you the generated bindings and `@import("zig_wasi_components")` the runtime.
The file also needs the `wit_exports` declaration and the comptime pull-in described in [bindings.md](bindings.md).

Components have no `main`, hence `entry = .disabled`.
`rdynamic = true` keeps `cabi_realloc` and the exported functions in the module even though nothing inside it calls them.
Without it, `wasm-tools component new` fails with `failed to find export of ...`.

A component written against [std.Io](std-io.md) targets `wasm32-wasi` rather than `wasm32-freestanding`, and needs `export_table = true`.
That page shows the changes.

## Template extension: WASI deps

When your WIT pulls in packages from a `deps/` tree, `gen` needs the tree flattened into one file first (see [wasi.md](wasi.md)).

Add a `wasm-tools component wit` step and feed its output to `gen` in place of the raw WIT:

```zig
const resolve = b.addSystemCommand(&.{ "wasm-tools", "component", "wit" });
resolve.addDirectoryArg(b.path("wit"));
addWitTreeAsInputs(b, resolve, "wit");
const resolved = resolve.captureStdOut(.{ .basename = "resolved.wit" });

const gen = b.addRunArtifact(gen_exe);
gen.addArg("gen");
gen.addFileArg(resolved);
gen.addArg("my-world");
const bindings = gen.captureStdOut(.{ .basename = "bindings.zig" });
```

`embed` takes the same resolved file:

```zig
const embed = b.addSystemCommand(&.{ "wasm-tools", "component", "embed" });
embed.addFileArg(resolved);
embed.addArtifactArg(guest);
embed.addArgs(&.{ "--world", "my-world" });
const embedded = embed.addPrefixedOutputFileArg("-o", "embedded.wasm");
```

## Why `addWitTreeAsInputs` is necessary

`addDirectoryArg` only tracks the directory itself, not the files inside it.
Without this helper, editing a `.wit` file under `deps/` wouldn't trigger a rebuild, and you'd keep getting stale bindings.

The helper registers every `.wit` file in the tree as an input.
It doesn't descend into symlinked directories, so if `deps/` is a symlink, call it on `wit/deps` as well.

Copy it into your `build.zig`:

```zig
fn addWitTreeAsInputs(b: *std.Build, run: *std.Build.Step.Run, rel_root: []const u8) void {
    const io = b.graph.io;
    var dir = b.package.root.openDir(io, rel_root, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return,
        else => std.debug.panic("addWitTreeAsInputs: cannot open '{s}': {t}", .{ rel_root, e }),
    };
    defer dir.close(io);
    var walker = dir.walk(b.allocator) catch |e|
        std.debug.panic("addWitTreeAsInputs: walker init failed: {t}", .{e});
    defer walker.deinit(io);
    while (true) {
        const maybe_entry = walker.next(io) catch |e|
            std.debug.panic("addWitTreeAsInputs: walker step failed: {t}", .{e});
        const entry = maybe_entry orelse break;
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".wit")) continue;
        const rel = b.fmt("{s}/{s}", .{ rel_root, entry.path });
        run.addFileInput(b.path(rel));
    }
}
```

## Building several components

The root `build.zig` of this repository builds every example, and each of its steps is a self-contained pipeline you can adapt.

`http-get` and `wasi-demo` flatten a `deps/` tree for `gen` as above, but give `embed` the WIT directory itself, with the same `addWitTreeAsInputs` calls.

If you build several components from WIT that's already in a single file, copy its `addComponent` helper.

It runs the whole pipeline from a small `ComponentSpec` that gives the name, root source file, WIT path and world, plus a `std_io` switch for `std.Io` guests.
