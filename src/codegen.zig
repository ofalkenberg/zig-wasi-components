//! Canonical-ABI code generator.
//!
//! Given a parsed `wit.Package`, emits a `.zig` file that the user's
//! component can `@import`. The generated bindings:
//!
//!   * declare Zig types matching each WIT type definition (record →
//!     struct, variant → `union(enum)`, enum → `enum`, flags → packed
//!     struct, list → slice, string → `[]const u8`, option → `?T`,
//!     result → `union(enum) { ok: T, err: E }`, tuple → struct,
//!     resource → distinct integer handle type);
//!   * declare a host-import namespace `imports` containing one
//!     `@extern` per WIT import plus a Zig wrapper that lowers
//!     arguments and lifts results;
//!   * for each WIT export, emit an `export fn` matching the
//!     canonical-ABI core wasm signature. The function lifts its
//!     parameters (either directly from flat core values, or via the
//!     `args_ptr` indirection when there are more than 16 flat
//!     params), invokes the user's `wit_exports.<name>`, and lowers
//!     the return value either directly (when the result fits in a
//!     single flat core value) or by writing the value into a static
//!     return-area buffer using the canonical *memory* layout and
//!     returning its address. A matching `cabi_post_<name>`
//!     is emitted that resets the realloc arena;
//!   * export `cabi_realloc`.
//!
//! The "canonical memory layout" used by indirect returns and by
//! list elements follows the rules in
//! `design/mvp/CanonicalABI.md` of the component-model spec:
//! primitives have natural alignment and size; records/tuples lay
//! out their fields left-to-right with alignment padding; variants
//! pack a discriminant (1/2/4 bytes by case count) plus the largest
//! payload, aligned to the maximum of the discriminant alignment
//! and any payload alignment.
//!
//! Scope notes: the full canonical-ABI surface of WIT 0.2.x and the
//! stabilized parts of 0.3.x is mapped — including `async` functions
//! (`[async-lift]` / `[async-lower]`), per-payload `stream<T>` /
//! `future<T>` intrinsics, and `error-context` handles. The only
//! types that still return `Error.Unsupported` are the spec-illegal
//! corners (flags with > 32 labels, multi-named result tuples).

const std = @import("std");
const wit = @import("wit.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{
    Unsupported,
    UnknownType,
    UnknownInterface,
    UnknownWorld,
    DuplicateName,
    VersionConflict,
    IncludeCycle,
    ReservedExportName,
    OutOfMemory,
} || std.Io.Writer.Error;

pub const Options = struct {
    /// Module name used when declaring core-wasm imports.
    import_module: []const u8 = "$root",
};

/// WIT names cannot end in `_`, leaving that suffix for escaped names.
fn memberNameAlloc(gpa: Allocator, name: []const u8, reserved: []const []const u8) Allocator.Error![]u8 {
    if (std.mem.startsWith(u8, name, "intrinsics-") or containsString(reserved, name)) {
        return std.fmt.allocPrint(gpa, "{s}_", .{name});
    }
    return gpa.dupe(u8, name);
}

const iface_reserved_names: []const []const u8 = &.{ "types", "resources" };

// =====================================================================
// Resolver — pools every type definition that should be visible
// to a code-generation walk over a given world.
// =====================================================================

const ExportedResource = struct {
    iface_prefix: []const u8,
    name: []const u8,
    /// Name of the export in `wit_exports`.
    local_name: []const u8,
    /// Core instance name used in `[export]<wasm_iface>` imports.
    wasm_iface: []const u8,
    /// Named exports need separate helpers even though they share types.
    named: bool,

    fn writeImplPath(er: ExportedResource, w: *std.Io.Writer) Error!void {
        try w.writeAll("_exports.");
        try zigIdent(w, er.local_name);
        try w.writeAll(".");
        try zigIdent(w, er.name);
    }

    fn writeHelpersNamespace(er: ExportedResource, w: *std.Io.Writer) Error!void {
        try w.writeAll("resources");
        if (!er.named) return;
        try w.writeAll("_");
        try zigIdentPart(w, er.local_name);
    }
};

const Resolver = struct {
    gpa: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// Explicit imports whose borrow handles we can drop.
    /// Also-exported interfaces are excluded because their shared types
    /// cannot distinguish imported and exported borrows.
    droppable_imports: std.ArrayList([]const u8) = .empty,
    /// Includes implicit imports introduced by `use`.
    /// Their resources remain imported even when the interface is also exported.
    imported_closure: std.ArrayList([]const u8) = .empty,
    /// Core instance name selecting the implementation for this export's borrows.
    current_export: []const u8 = "",
    exported_resources: std.ArrayList(ExportedResource) = .empty,
    /// Names already taken in the generated file.
    names: *Names,
    /// Distinct iface prefix strings owned by this resolver. Entries'
    /// `iface_prefix` slices are interned into this list so they stay
    /// valid for the resolver's lifetime, regardless of where the
    /// caller's temporary buffer for the prefix lives.
    prefix_pool: std.ArrayList([]u8) = .empty,
    /// Monotonic counter to make labelled blocks (`blk_lr_N` etc.)
    /// unique across the file. emitLoadMem-style helpers consume one
    /// label per nested result/variant/option in the same expression.
    label_counter: u32 = 0,
    /// WIT scope that unqualified type names resolve in, as the
    /// Zig-mangled interface prefix. Empty at world scope. An export
    /// thunk sits at file scope, but a `use`d record still resolves its
    /// fields in the interface that defines them.
    type_scope: []const u8 = "",

    pub const Entry = struct {
        /// Interface this type belongs to, expressed as the Zig-mangled
        /// interface name (e.g., `wasi_http_types`). Empty for
        /// world-scope or pkg-scope types.
        iface_prefix: []const u8 = "",
        td: wit.TypeDef,
        /// True for entries that come from `use` items.
        /// They point to the type in the interface that defines it.
        is_use_alias: bool = false,
        /// For use-alias entries, the source iface's Zig-mangled
        /// prefix, used when emitting the alias decl.
        source_iface_prefix: []const u8 = "",
        /// For use-alias entries, the name in the source interface
        /// (may differ from `td.name` when `as` rename is used).
        source_name: []const u8 = "",
    };

    fn deinit(self: *Resolver) void {
        for (self.prefix_pool.items) |s| self.gpa.free(s);
        self.prefix_pool.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.droppable_imports.deinit(self.gpa);
        self.imported_closure.deinit(self.gpa);
        self.exported_resources.deinit(self.gpa);
    }

    fn addImport(self: *Resolver, prefix: []const u8) Allocator.Error!void {
        if (!try self.addToImportedClosure(prefix)) return;
        try self.droppable_imports.append(self.gpa, try self.internPrefix(prefix));
    }

    fn addToImportedClosure(self: *Resolver, prefix: []const u8) Allocator.Error!bool {
        if (containsString(self.imported_closure.items, prefix)) return false;
        try self.imported_closure.append(self.gpa, try self.internPrefix(prefix));
        return true;
    }

    fn addExportedResources(self: *Resolver, prefix: []const u8, local_name: []const u8, wasm_iface: []const u8, named: bool, types: []const wit.TypeDef) Error!void {
        for (self.droppable_imports.items, 0..) |p, i| {
            if (std.mem.eql(u8, p, prefix)) {
                _ = self.droppable_imports.orderedRemove(i);
                break;
            }
        }
        if (containsString(self.imported_closure.items, prefix)) return;
        const interned_prefix = try self.internPrefix(prefix);
        const interned_iface = try self.internPrefix(wasm_iface);
        for (types) |t| {
            if (t.body != .resource) continue;
            try self.exported_resources.append(self.gpa, .{
                .iface_prefix = interned_prefix,
                .name = t.name,
                .local_name = local_name,
                .wasm_iface = interned_iface,
                .named = named,
            });
        }
    }

    /// Borrows of resources implemented here arrive as state pointers.
    fn exportedResource(self: *Resolver, name: []const u8) ?ExportedResource {
        const entry = self.resolveEntry(name) orelse return null;
        var first: ?ExportedResource = null;
        for (self.exported_resources.items) |er| {
            if (!std.mem.eql(u8, er.iface_prefix, entry.iface_prefix) or
                !std.mem.eql(u8, er.name, entry.td.name)) continue;
            if (std.mem.eql(u8, er.wasm_iface, self.current_export)) return er;
            if (first == null) first = er;
        }
        return first;
    }

    fn importedResource(self: *Resolver, name: []const u8) ?Entry {
        const entry = self.resolveEntry(name) orelse return null;
        if (entry.td.body != .resource) return null;
        if (!containsString(self.droppable_imports.items, entry.iface_prefix)) return null;
        return entry;
    }

    fn worldTypeName(self: *Resolver, wit_name: []const u8) []const u8 {
        return self.names.world_types.get(wit_name) orelse wit_name;
    }

    fn add(self: *Resolver, t: wit.TypeDef) Allocator.Error!void {
        return self.addWithPrefix("", t);
    }

    fn addWithPrefix(self: *Resolver, iface_prefix: []const u8, t: wit.TypeDef) Allocator.Error!void {
        for (self.entries.items) |existing| {
            if (std.mem.eql(u8, existing.iface_prefix, iface_prefix) and
                std.mem.eql(u8, existing.td.name, t.name)) return;
        }
        // Resolver owns the prefix bytes so the slice stored on each
        // entry stays valid for the lifetime of the resolver.
        const ifp_owned = if (iface_prefix.len == 0) "" else try self.internPrefix(iface_prefix);
        try self.entries.append(self.gpa, .{ .iface_prefix = ifp_owned, .td = t });
    }

    /// Add a `use` item as an alias that points back to the type in its own interface.
    /// If the name is already there, the first one wins.
    fn addUseAlias(self: *Resolver, iface_prefix: []const u8, local: []const u8, source_prefix: []const u8, source_name: []const u8) Allocator.Error!void {
        const prefix = try self.internPrefix(iface_prefix);
        const name = try self.internPrefix(local);
        if (self.findInScope(prefix, name) != null) return;
        try self.entries.append(self.gpa, .{
            .iface_prefix = prefix,
            .td = .{ .name = name, .body = .{ .alias = .{ .kind = .{ .named = "" } } } },
            .is_use_alias = true,
            .source_iface_prefix = try self.internPrefix(source_prefix),
            .source_name = try self.internPrefix(source_name),
        });
    }

    fn internPrefix(self: *Resolver, s: []const u8) Allocator.Error![]const u8 {
        for (self.prefix_pool.items) |existing| {
            if (std.mem.eql(u8, existing, s)) return existing;
        }
        const dup = try self.gpa.dupe(u8, s);
        try self.prefix_pool.append(self.gpa, dup);
        return dup;
    }

    fn findInScope(self: *Resolver, prefix: []const u8, name: []const u8) ?Entry {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.iface_prefix, prefix) and
                std.mem.eql(u8, e.td.name, name)) return e;
        }
        return null;
    }

    fn findEntry(self: *Resolver, name: []const u8) ?Entry {
        return self.findInScope(self.type_scope, name);
    }

    fn resolveEntry(self: *Resolver, name: []const u8) ?Entry {
        var entry = self.findEntry(name) orelse return null;
        // Bound malformed alias cycles without restricting valid chains.
        for (0..self.entries.items.len) |_| {
            if (!entry.is_use_alias) return entry;
            entry = self.findInScope(entry.source_iface_prefix, entry.source_name) orelse return null;
        }
        return null;
    }

    const TypeScope = struct {
        resolver: *Resolver,
        previous: []const u8,
        entry: Entry,

        fn deinit(self: TypeScope) void {
            self.resolver.type_scope = self.previous;
        }
    };

    fn enterType(self: *Resolver, name: []const u8) ?TypeScope {
        const entry = self.resolveEntry(name) orelse return null;
        const scope: TypeScope = .{ .resolver = self, .previous = self.type_scope, .entry = entry };
        self.type_scope = entry.iface_prefix;
        return scope;
    }
};

// =====================================================================
// Canonical-ABI layout helpers (compile-time)
// =====================================================================

const Layout = struct {
    size: u32,
    @"align": u32,
};

fn discSize(case_count: usize) u32 {
    if (case_count <= 256) return 1;
    if (case_count <= 65536) return 2;
    return 4;
}

fn discAlign(case_count: usize) u32 {
    return discSize(case_count);
}

fn alignTo(n: u32, a: u32) u32 {
    return (n + a - 1) & ~(a - 1);
}

fn layoutOf(r: *Resolver, ty: wit.TypeRef) Error!Layout {
    return switch (ty.kind) {
        .bool, .s8, .u8 => .{ .size = 1, .@"align" = 1 },
        .s16, .u16 => .{ .size = 2, .@"align" = 2 },
        .s32, .u32, .f32, .char => .{ .size = 4, .@"align" = 4 },
        .s64, .u64, .f64 => .{ .size = 8, .@"align" = 8 },
        .string => .{ .size = 8, .@"align" = 4 },
        .list, .map => .{ .size = 8, .@"align" = 4 },
        .list_fixed => |info| blk: {
            const inner = try layoutOf(r, info.elem.*);
            break :blk .{ .size = inner.size * info.len, .@"align" = inner.@"align" };
        },
        .own, .borrow => .{ .size = 4, .@"align" = 4 },
        .option => |inner| try layoutVariant(r, &[_]?wit.TypeRef{ null, inner.* }),
        .result => |info| blk: {
            const cases = [_]?wit.TypeRef{
                if (info.ok) |p| p.* else null,
                if (info.err) |p| p.* else null,
            };
            break :blk try layoutVariant(r, &cases);
        },
        .tuple => |elems| try layoutSeq(r, elems, null),
        .error_context => .{ .size = 4, .@"align" = 4 },
        // `stream<T>` and `future<T>` are 4-byte handles at the
        // canonical-ABI level (the actual queue of values lives in
        // the runtime, not in linear memory). We model them as
        // opaque integers; operations on them go through specific
        // `[stream-*]` / `[future-*]` host imports which are not
        // yet generated, but values can already be passed across
        // the boundary.
        .stream, .future => .{ .size = 4, .@"align" = 4 },
        .named => |name| try layoutNamed(r, name),
    };
}

fn layoutSeq(r: *Resolver, elems: []const wit.TypeRef, fields: ?[]const wit.Field) Error!Layout {
    var total: u32 = 0;
    var max_align: u32 = 1;
    if (fields) |fs| {
        for (fs) |f| {
            const l = try layoutOf(r, f.ty);
            total = alignTo(total, l.@"align") + l.size;
            if (l.@"align" > max_align) max_align = l.@"align";
        }
    } else {
        for (elems) |e| {
            const l = try layoutOf(r, e);
            total = alignTo(total, l.@"align") + l.size;
            if (l.@"align" > max_align) max_align = l.@"align";
        }
    }
    total = alignTo(total, max_align);
    return .{ .size = total, .@"align" = max_align };
}

fn layoutVariant(r: *Resolver, case_tys: []const ?wit.TypeRef) Error!Layout {
    const disc_s = discSize(case_tys.len);
    const disc_a = discAlign(case_tys.len);
    var payload_align: u32 = 1;
    var payload_size: u32 = 0;
    for (case_tys) |ct| {
        if (ct == null) continue;
        const l = try layoutOf(r, ct.?);
        if (l.@"align" > payload_align) payload_align = l.@"align";
        if (l.size > payload_size) payload_size = l.size;
    }
    const total_align = if (payload_align > disc_a) payload_align else disc_a;
    const payload_start = alignTo(disc_s, payload_align);
    var total = payload_start + payload_size;
    total = alignTo(total, total_align);
    return .{ .size = total, .@"align" = total_align };
}

fn payloadOffset(disc_size: u32, payload_align: u32) u32 {
    return alignTo(disc_size, payload_align);
}

fn layoutNamed(r: *Resolver, name: []const u8) Error!Layout {
    const scope = r.enterType(name) orelse return Error.UnknownType;
    defer scope.deinit();
    const td = scope.entry.td;
    return switch (td.body) {
        .record => |fields| try layoutSeq(r, &.{}, fields),
        .variant => |cases| blk: {
            const tmp = try r.gpa.alloc(?wit.TypeRef, cases.len);
            defer r.gpa.free(tmp);
            for (cases, 0..) |c, i| tmp[i] = c.ty;
            break :blk try layoutVariant(r, tmp);
        },
        .@"enum" => |cases| .{
            .size = discSize(cases.len),
            .@"align" = discAlign(cases.len),
        },
        .flags => |labels| blk: {
            const sz: u32 = if (labels.len <= 8) 1 else if (labels.len <= 16) 2 else if (labels.len <= 32) 4 else @intCast(((labels.len + 31) / 32) * 4);
            break :blk .{ .size = sz, .@"align" = if (sz <= 4) sz else 4 };
        },
        .alias => |t| try layoutOf(r, t),
        .resource => .{ .size = 4, .@"align" = 4 },
    };
}

// =====================================================================
// Flat representation (`flattenType`)
// =====================================================================

pub const CoreType = enum {
    i32,
    i64,
    f32,
    f64,

    pub fn zigName(self: CoreType) []const u8 {
        return switch (self) {
            .i32 => "i32",
            .i64 => "i64",
            .f32 => "f32",
            .f64 => "f64",
        };
    }
};

pub fn flattenType(out: *std.ArrayList(CoreType), gpa: Allocator, r: *Resolver, t: wit.TypeRef) Error!void {
    switch (t.kind) {
        .bool, .s8, .u8, .s16, .u16, .s32, .u32, .char => try out.append(gpa, .i32),
        .s64, .u64 => try out.append(gpa, .i64),
        .f32 => try out.append(gpa, .f32),
        .f64 => try out.append(gpa, .f64),
        .string, .list, .map => {
            try out.append(gpa, .i32);
            try out.append(gpa, .i32);
        },
        .list_fixed => |info| {
            var i: u32 = 0;
            while (i < info.len) : (i += 1) try flattenType(out, gpa, r, info.elem.*);
        },
        .option => |inner| {
            try out.append(gpa, .i32);
            var payload: std.ArrayList(CoreType) = .empty;
            defer payload.deinit(gpa);
            try flattenType(&payload, gpa, r, inner.*);
            try out.appendSlice(gpa, payload.items);
        },
        .result => |info| {
            try out.append(gpa, .i32);
            var ok_flat: std.ArrayList(CoreType) = .empty;
            defer ok_flat.deinit(gpa);
            var er_flat: std.ArrayList(CoreType) = .empty;
            defer er_flat.deinit(gpa);
            if (info.ok) |p| try flattenType(&ok_flat, gpa, r, p.*);
            if (info.err) |p| try flattenType(&er_flat, gpa, r, p.*);
            const joined = try joinFlats(gpa, ok_flat.items, er_flat.items);
            defer gpa.free(joined);
            try out.appendSlice(gpa, joined);
        },
        .tuple => |elems| for (elems) |e| try flattenType(out, gpa, r, e),
        .own, .borrow => try out.append(gpa, .i32),
        .error_context => try out.append(gpa, .i32),
        .stream, .future => try out.append(gpa, .i32),
        .named => |name| {
            const scope = r.enterType(name) orelse return Error.UnknownType;
            defer scope.deinit();
            const td = scope.entry.td;
            switch (td.body) {
                .record => |fields| for (fields) |f| try flattenType(out, gpa, r, f.ty),
                .variant => |cases| {
                    try out.append(gpa, .i32);
                    const joined = try variantJoinedPayload(gpa, r, cases);
                    defer gpa.free(joined);
                    try out.appendSlice(gpa, joined);
                },
                .@"enum" => try out.append(gpa, .i32),
                .flags => |labels| {
                    const w: usize = if (labels.len <= 32) 1 else if (labels.len <= 64) 2 else (labels.len + 31) / 32;
                    var i: usize = 0;
                    while (i < w) : (i += 1) try out.append(gpa, .i32);
                },
                .alias => |alias_ty| try flattenType(out, gpa, r, alias_ty),
                .resource => try out.append(gpa, .i32),
            }
        },
    }
}

fn joinFlats(gpa: Allocator, a: []const CoreType, b: []const CoreType) Allocator.Error![]CoreType {
    const n = @max(a.len, b.len);
    const out = try gpa.alloc(CoreType, n);
    for (out, 0..) |*slot, i| {
        const av: ?CoreType = if (i < a.len) a[i] else null;
        const bv: ?CoreType = if (i < b.len) b[i] else null;
        slot.* = joinOne(av, bv);
    }
    return out;
}

fn joinOne(a: ?CoreType, b: ?CoreType) CoreType {
    if (a == null) return b.?;
    if (b == null) return a.?;
    if (a.? == b.?) return a.?;
    if ((a.? == .i32 and b.? == .f32) or (a.? == .f32 and b.? == .i32)) return .i32;
    return .i64;
}

/// Joined flat types of a variant's payload (everything after the
/// i32 discriminant), folded across all cases per the spec's
/// flatten_variant. Caller owns the returned slice.
fn variantJoinedPayload(gpa: Allocator, r: *Resolver, cases: []const wit.Case) Error![]CoreType {
    var joined = try gpa.alloc(CoreType, 0);
    errdefer gpa.free(joined);
    for (cases) |c| {
        if (c.ty == null) continue;
        var flat: std.ArrayList(CoreType) = .empty;
        defer flat.deinit(gpa);
        try flattenType(&flat, gpa, r, c.ty.?);
        const merged = try joinFlats(gpa, joined, flat.items);
        gpa.free(joined);
        joined = merged;
    }
    return joined;
}

/// Reinterpret wrapper applied when lowering a case payload's own
/// flat value (`have`) into the variant's joined slot type (`want`),
/// per the spec's lower_flat_variant. i32 payloads widen into i64
/// slots zero-extended (core flat values carry the unsigned
/// representation; the lifting side wraps back to the low 32 bits).
fn lowerCoerce(have: CoreType, want: CoreType) struct { pre: []const u8, post: []const u8 } {
    if (have == want) return .{ .pre = "", .post = "" };
    return switch (have) {
        .f32 => switch (want) {
            .i32 => .{ .pre = "@as(i32, @bitCast(", .post = "))" },
            .i64 => .{ .pre = "@as(i64, @as(u32, @bitCast(", .post = ")))" },
            else => unreachable,
        },
        .f64 => .{ .pre = "@as(i64, @bitCast(", .post = "))" },
        .i32 => .{ .pre = "@as(i64, @as(u32, @bitCast(", .post = ")))" },
        else => unreachable,
    };
}

/// Emit `p<idx>` coerced from its declared (joined) core type
/// `slots[idx]` to the flat type a case payload's lift expects,
/// mirroring the spec's lift_flat_variant CoerceValueIter.
fn emitSlotAs(w: *std.Io.Writer, slots: []const CoreType, idx: usize, want: CoreType) Error!void {
    const have: CoreType = if (idx < slots.len) slots[idx] else want;
    if (have == want) {
        try w.print("_f{d}", .{idx});
        return;
    }
    switch (have) {
        .i64 => switch (want) {
            .i32 => try w.print("@as(i32, @truncate(_f{d}))", .{idx}),
            .f32 => try w.print("@as(f32, @bitCast(@as(i32, @truncate(_f{d}))))", .{idx}),
            .f64 => try w.print("@as(f64, @bitCast(_f{d}))", .{idx}),
            else => return Error.Unsupported,
        },
        .i32 => switch (want) {
            .f32 => try w.print("@as(f32, @bitCast(_f{d}))", .{idx}),
            else => return Error.Unsupported,
        },
        else => return Error.Unsupported,
    }
}

fn slotAsAlloc(gpa: Allocator, slots: []const CoreType, idx: usize, want: CoreType) Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try emitSlotAs(&aw.writer, slots, idx, want);
    return aw.toOwnedSlice();
}

/// True when the element's generated Zig in-memory layout is
/// bit-identical to its canonical-ABI element layout on wasm32, so a
/// canonical list buffer can be reinterpreted as `[]const T` in
/// place. Aggregates (records, tuples, variants, options, results)
/// use Zig's unspecified automatic layout and must go element-wise;
/// char is excluded so lifting funnels through `abi.liftChar`.
fn isPunnableListElem(r: *Resolver, ty: wit.TypeRef) bool {
    return switch (ty.kind) {
        .bool, .s8, .u8, .s16, .u16, .s32, .u32, .s64, .u64, .f32, .f64 => true,
        .char => false,
        .string => true,
        .own, .borrow, .stream, .future, .error_context => true,
        .list, .map => |inner| isPunnableListElem(r, inner.*),
        .list_fixed => |info| isPunnableListElem(r, info.elem.*),
        .named => |nm| {
            const scope = r.enterType(nm) orelse return false;
            defer scope.deinit();
            const td = scope.entry.td;
            return switch (td.body) {
                .@"enum", .flags, .resource => true,
                .alias => |a| isPunnableListElem(r, a),
                .record, .variant => false,
            };
        },
        .option, .result, .tuple => false,
    };
}

/// Backing-integer width of a `flags<N>` type, capped at the
/// canonical-ABI spec's `0 < n <= 32` boundary. Used by every site
/// that emits a flags struct or bit-casts to/from one.
fn flagBackingBits(label_count: usize) usize {
    return if (label_count <= 8) 8 else if (label_count <= 16) 16 else 32;
}

// =====================================================================
// Identifier helpers
// =====================================================================

/// Write a fragment of a larger identifier. Escaping a fragment would
/// produce invalid syntax such as `_a_@"type"`.
fn zigIdentPart(w: *std.Io.Writer, raw: []const u8) Error!void {
    for (raw) |c| try w.writeByte(if (c == '-') '_' else c);
}

/// Write a complete identifier. A kebab name becomes a snake name,
/// which can still hit a keyword or a C-ABI primitive such as `c_int`.
/// The escaping test therefore runs on the converted form.
fn zigIdent(w: *std.Io.Writer, raw: []const u8) Error!void {
    var buf: [64]u8 = undefined;
    if (raw.len > buf.len) return zigIdentPart(w, raw);
    const name = buf[0..raw.len];
    @memcpy(name, raw);
    std.mem.replaceScalar(u8, name, '-', '_');
    try w.print("{f}", .{std.zig.fmtId(name)});
}

fn zigExportIdent(w: *std.Io.Writer, raw: []const u8) Error!void {
    var needs_escape = false;
    for (raw) |c| switch (c) {
        '-', '#', '[', ']', '.' => {
            needs_escape = true;
            break;
        },
        else => {},
    };
    if (needs_escape) {
        try w.print("@\"{s}\"", .{raw});
    } else {
        try zigIdent(w, raw);
    }
}

/// Emit a parameter name that cannot shadow any same-named WIT type.
/// Used in import wrapper signatures and bodies — a WIT method like
/// `outgoing_request_new(headers: headers)` would otherwise have the
/// param `headers` shadow the type `headers`.
fn emitParamName(w: *std.Io.Writer, raw_name: []const u8) Error!void {
    try w.writeAll("_a_");
    try zigIdentPart(w, raw_name);
}

fn paramNameAlloc(gpa: Allocator, raw_name: []const u8) Allocator.Error![]u8 {
    const name = try std.fmt.allocPrint(gpa, "_a_{s}", .{raw_name});
    std.mem.replaceScalar(u8, name, '-', '_');
    return name;
}

fn zigIdentAlloc(gpa: Allocator, s: []const u8) Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    zigIdent(&aw.writer, s) catch |e| switch (e) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        else => unreachable,
    };
    var list = aw.toArrayList();
    return list.toOwnedSlice(gpa);
}

fn appendZigIdent(buf: *std.ArrayList(u8), gpa: Allocator, s: []const u8) Allocator.Error!void {
    const id = try zigIdentAlloc(gpa, s);
    defer gpa.free(id);
    try buf.appendSlice(gpa, id);
}

fn emitDispatchPath(w: *std.Io.Writer, path: []const u8) Error!void {
    var it = std.mem.splitScalar(u8, path, '.');
    var first = true;
    while (it.next()) |seg| {
        if (!first) try w.writeAll(".");
        first = false;
        try zigIdent(w, seg);
    }
}

fn needsAlias(kind: wit.TypeRef.Kind) bool {
    return switch (kind) {
        .option, .result, .tuple => true,
        else => containsResult(kind),
    };
}

/// Zig gives each result union a distinct type, so nested results need an alias.
fn containsResult(kind: wit.TypeRef.Kind) bool {
    return switch (kind) {
        .result => true,
        .list, .map, .option => |inner| containsResult(inner.kind),
        .list_fixed => |info| containsResult(info.elem.kind),
        .tuple => |elems| for (elems) |e| {
            if (containsResult(e.kind)) break true;
        } else false,
        else => false,
    };
}

/// Joint canonical-ABI layout for a sequence of params, used for both
/// indirect-result retareas (`flat_results > 1`) and indirect-param
/// argument areas (`flat_params > 16`). Each field is laid out at its
/// own alignment with a running offset; the total is padded to the
/// joint alignment so arrays of these structs stay aligned.
fn jointLayout(r: *Resolver, params: []const wit.Param) Error!Layout {
    if (params.len == 1) return layoutOf(r, params[0].ty);
    return jointLayoutWithLeading(r, .{ .size = 0, .@"align" = 1 }, params);
}

/// Joint layout with a pre-existing prefix slot (used by resource
/// methods, which pack a 4-byte self handle at offset 0 before the
/// user-declared params). The prefix's size/align participate in the
/// fold exactly as if it were a leading param.
fn jointLayoutWithLeading(r: *Resolver, leading: Layout, params: []const wit.Param) Error!Layout {
    var size: u32 = leading.size;
    var al: u32 = if (leading.@"align" == 0) 1 else leading.@"align";
    for (params) |p| {
        const l = try layoutOf(r, p.ty);
        if (l.@"align" > al) al = l.@"align";
        size = alignTo(size, l.@"align") + l.size;
    }
    return .{ .size = alignTo(size, al), .@"align" = al };
}

fn emitParamType(w: *std.Io.Writer, r: *Resolver, alias_prefix: []const u8, p: wit.Param) Error!void {
    if (needsAlias(p.ty.kind)) {
        try emitAliasName(w, r, alias_prefix, .{ .param = p.name });
    } else {
        try emitTypeRef(w, r, p.ty);
    }
}

fn functionReturnTypeAlloc(gpa: Allocator, name: []const u8) Allocator.Error![]u8 {
    const id = try zigIdentAlloc(gpa, name);
    defer gpa.free(id);
    return std.fmt.allocPrint(gpa, "@typeInfo(@TypeOf(@This().{s})).@\"fn\".return_type.?", .{id});
}

fn fieldTypeAlloc(gpa: Allocator, parent: []const u8, name: []const u8) Allocator.Error![]u8 {
    const id = try zigIdentAlloc(gpa, name);
    defer gpa.free(id);
    return std.fmt.allocPrint(gpa, "@TypeOf(@as({s}, undefined).{s})", .{ parent, id });
}

fn tupleFieldTypeAlloc(gpa: Allocator, parent: []const u8, index: usize) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "@TypeOf(@as({s}, undefined)[{d}])", .{ parent, index });
}

fn arrayChildTypeAlloc(gpa: Allocator, parent: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "@typeInfo({s}).array.child", .{parent});
}

fn optionalChildTypeAlloc(gpa: Allocator, parent: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "@typeInfo({s}).optional.child", .{parent});
}

const LiftSource = union(enum) {
    flat: struct { slots: []const CoreType, slot: *usize },
    memory: struct { base: []const u8, offset: u32 },
};

/// Bind the parameter's exact Zig type, so a nested lift can name its
/// child types instead of re-emitting an anonymous union.
fn emitLiftedParam(w: *std.Io.Writer, r: *Resolver, alias_prefix: ?[]const u8, p: wit.Param, source: LiftSource) Error!void {
    const name = try paramNameAlloc(r.gpa, p.name);
    defer r.gpa.free(name);
    const type_name = try std.fmt.allocPrint(r.gpa, "_T{s}", .{name});
    defer r.gpa.free(type_name);
    try w.print("    const {s} = ", .{type_name});
    if (alias_prefix) |prefix| try emitParamType(w, r, prefix, p) else try emitTypeRef(w, r, p.ty);
    try w.print(";\n    const {s}: {s} = ", .{ name, type_name });
    switch (source) {
        .flat => |flat| try emitLiftFlat(w, r, p.ty, flat.slots, flat.slot, type_name),
        .memory => |memory| try emitLoadMem(w, r, p.ty, memory.base, memory.offset, type_name),
    }
    try w.writeAll(";\n");
}

/// Lift every parameter into an `_a_<name>` local, reading either the
/// canonical argument area or the flat slots.
fn emitLiftedParams(w: *std.Io.Writer, r: *Resolver, alias_prefix: ?[]const u8, f: wit.Func, indirect: bool, flat_params: []const CoreType) Error!void {
    if (indirect) {
        try w.writeAll("    const _args_base: usize = @intCast(@as(u32, @bitCast(_args_ptr)));\n");
        var offset: u32 = 0;
        for (f.params) |p| {
            const l = try layoutOf(r, p.ty);
            offset = alignTo(offset, l.@"align");
            try emitLiftedParam(w, r, alias_prefix, p, .{ .memory = .{ .base = "_args_base", .offset = offset } });
            offset += l.size;
        }
    } else {
        var slot: usize = 0;
        for (f.params) |p| {
            try emitLiftedParam(w, r, alias_prefix, p, .{ .flat = .{ .slots = flat_params, .slot = &slot } });
        }
    }
}

/// A nested optional payload must be pinned to its exact child type.
/// Without it the inner `null` adopts the outer optional and `some(none)`
/// collapses to `none`.
fn isOptional(r: *Resolver, ty: wit.TypeRef) bool {
    return switch (ty.kind) {
        .option => true,
        .named => |name| blk: {
            const scope = r.enterType(name) orelse break :blk false;
            defer scope.deinit();
            break :blk switch (scope.entry.td.body) {
                .alias => |inner| isOptional(r, inner),
                else => false,
            };
        },
        else => false,
    };
}

fn emitLowerImportSlots(w: *std.Io.Writer, r: *Resolver, ty: wit.TypeRef, expr: []const u8, slot: *usize) Error!void {
    switch (ty.kind) {
        .bool => {
            try w.print("        const _p{d}: i32 = if ({s}) 1 else 0;\n", .{ slot.*, expr });
            slot.* += 1;
        },
        .s8, .s16, .s32 => {
            try w.print("        const _p{d}: i32 = {s};\n", .{ slot.*, expr });
            slot.* += 1;
        },
        .u8, .u16, .u32, .char => {
            try w.print("        const _p{d}: i32 = @bitCast(@as(u32, {s}));\n", .{ slot.*, expr });
            slot.* += 1;
        },
        .s64 => {
            try w.print("        const _p{d}: i64 = {s};\n", .{ slot.*, expr });
            slot.* += 1;
        },
        .u64 => {
            try w.print("        const _p{d}: i64 = @bitCast({s});\n", .{ slot.*, expr });
            slot.* += 1;
        },
        .f32, .f64 => {
            try w.print("        const _p{d} = {s};\n", .{ slot.*, expr });
            slot.* += 1;
        },
        .string => {
            try w.print("        const _p{d}: i32 = @bitCast(@as(u32, @intCast(@intFromPtr({s}.ptr))));\n", .{ slot.*, expr });
            try w.print("        const _p{d}: i32 = @bitCast(@as(u32, @intCast({s}.len)));\n", .{ slot.* + 1, expr });
            slot.* += 2;
        },
        .list, .map => |inner| {
            try w.print("        const _p{d}: i32 = @bitCast(@as(u32, @intCast(", .{slot.*});
            try emitLowerListExpr(w, r, inner.*, expr);
            try w.writeAll(")));\n");
            try w.print("        const _p{d}: i32 = @bitCast(@as(u32, @intCast({s}.len)));\n", .{ slot.* + 1, expr });
            slot.* += 2;
        },
        .own, .borrow, .error_context, .stream, .future => {
            try w.print("        const _p{d}: i32 = @bitCast(@intFromEnum({s}));\n", .{ slot.*, expr });
            slot.* += 1;
        },
        .tuple => |elems| {
            for (elems, 0..) |e, i| {
                const sub_expr = try std.fmt.allocPrint(r.gpa, "{s}[{d}]", .{ expr, i });
                defer r.gpa.free(sub_expr);
                try emitLowerImportSlots(w, r, e, sub_expr, slot);
            }
        },
        .named => |nm| {
            const scope = r.enterType(nm) orelse return Error.UnknownType;
            defer scope.deinit();
            const td = scope.entry.td;
            switch (td.body) {
                .record => |fields| for (fields) |fld| {
                    const fld_name = try zigIdentAlloc(r.gpa, fld.name);
                    defer r.gpa.free(fld_name);
                    const sub_expr = try std.fmt.allocPrint(r.gpa, "{s}.{s}", .{ expr, fld_name });
                    defer r.gpa.free(sub_expr);
                    try emitLowerImportSlots(w, r, fld.ty, sub_expr, slot);
                },
                .@"enum" => {
                    try w.print("        const _p{d}: i32 = @bitCast(@as(u32, @intFromEnum({s})));\n", .{ slot.*, expr });
                    slot.* += 1;
                },
                .flags => |labels| {
                    if (labels.len > 32) return Error.Unsupported;
                    const backing_bits = flagBackingBits(labels.len);
                    try w.print("        const _p{d}: i32 = @bitCast(@as(u32, @as(u{d}, @bitCast({s}))));\n", .{ slot.*, backing_bits, expr });
                    slot.* += 1;
                },
                .alias => |a| try emitLowerImportSlots(w, r, a, expr, slot),
                .resource => {
                    try w.print("        const _p{d}: i32 = @bitCast(@intFromEnum({s}));\n", .{ slot.*, expr });
                    slot.* += 1;
                },
                .variant => |cases| {
                    var v_flat: std.ArrayList(CoreType) = .empty;
                    defer v_flat.deinit(r.gpa);
                    try flattenType(&v_flat, r.gpa, r, .{ .kind = .{ .named = td.name } });
                    for (v_flat.items, 0..) |t, idx| {
                        try w.print("        const _p{d}: {s} = ", .{ slot.* + idx, t.zigName() });
                        try emitVariantSlotExpr(w, r, cases, expr, idx);
                        try w.writeAll(";\n");
                    }
                    slot.* += v_flat.items.len;
                },
            }
        },
        .option => |inner| try emitLowerOptionSlots(w, r, inner.*, expr, slot),
        .result => |info| try emitLowerResultSlots(w, r, info, expr, slot),
        .list_fixed => |info| {
            var i: u32 = 0;
            while (i < info.len) : (i += 1) {
                const sub_expr = try std.fmt.allocPrint(r.gpa, "{s}[{d}]", .{ expr, i });
                defer r.gpa.free(sub_expr);
                try emitLowerImportSlots(w, r, info.elem.*, sub_expr, slot);
            }
        },
    }
}

/// Allocate a unique capture name like `_v<n>` using the resolver's
/// counter so nested `if (...) |_v|` / `switch (...) |_v|` patterns
/// don't shadow each other.
fn allocCapture(r: *Resolver, buf: *[16]u8) []const u8 {
    const n = r.label_counter;
    r.label_counter += 1;
    return std.fmt.bufPrint(buf, "_v{d}", .{n}) catch unreachable;
}

fn emitLowerOptionSlots(w: *std.Io.Writer, r: *Resolver, inner: wit.TypeRef, expr: []const u8, slot: *usize) Error!void {
    var inner_flat: std.ArrayList(CoreType) = .empty;
    defer inner_flat.deinit(r.gpa);
    try flattenType(&inner_flat, r.gpa, r, inner);

    try w.print("        const _p{d}: i32 = if ({s} == null) 0 else 1;\n", .{ slot.*, expr });
    slot.* += 1;
    for (inner_flat.items, 0..) |t, idx| {
        var nb: [16]u8 = undefined;
        const cap = allocCapture(r, &nb);
        try w.print("        const _p{d}: {s} = if ({s}) |{s}| ", .{ slot.* + idx, t.zigName(), expr, cap });
        try emitFlatSlotExpr(w, r, inner, cap, idx);
        try w.print(" else @as({s}, 0);\n", .{t.zigName()});
    }
    slot.* += inner_flat.items.len;
}

fn emitLowerResultSlots(w: *std.Io.Writer, r: *Resolver, info: anytype, expr: []const u8, slot: *usize) Error!void {
    var ok_flat: std.ArrayList(CoreType) = .empty;
    defer ok_flat.deinit(r.gpa);
    if (info.ok) |p| try flattenType(&ok_flat, r.gpa, r, p.*);
    var err_flat: std.ArrayList(CoreType) = .empty;
    defer err_flat.deinit(r.gpa);
    if (info.err) |p| try flattenType(&err_flat, r.gpa, r, p.*);

    const joined = try joinFlats(r.gpa, ok_flat.items, err_flat.items);
    defer r.gpa.free(joined);

    try w.print("        const _p{d}: i32 = @intFromEnum({s});\n", .{ slot.*, expr });
    slot.* += 1;
    for (joined, 0..) |t, idx| {
        try w.print("        const _p{d}: {s} = switch ({s}) {{ ", .{ slot.* + idx, t.zigName(), expr });
        if (info.ok) |p| {
            if (idx < ok_flat.items.len) {
                var nb: [16]u8 = undefined;
                const cap = allocCapture(r, &nb);
                const co = lowerCoerce(ok_flat.items[idx], t);
                try w.print(".ok => |{s}| {s}", .{ cap, co.pre });
                try emitFlatSlotExpr(w, r, p.*, cap, idx);
                try w.writeAll(co.post);
            } else {
                try w.print(".ok => @as({s}, 0)", .{t.zigName()});
            }
        } else {
            try w.print(".ok => @as({s}, 0)", .{t.zigName()});
        }
        try w.writeAll(", ");
        if (info.err) |p| {
            if (idx < err_flat.items.len) {
                var nb: [16]u8 = undefined;
                const cap = allocCapture(r, &nb);
                const co = lowerCoerce(err_flat.items[idx], t);
                try w.print(".err => |{s}| {s}", .{ cap, co.pre });
                try emitFlatSlotExpr(w, r, p.*, cap, idx);
                try w.writeAll(co.post);
            } else {
                try w.print(".err => @as({s}, 0)", .{t.zigName()});
            }
        } else {
            try w.print(".err => @as({s}, 0)", .{t.zigName()});
        }
        try w.writeAll(" };\n");
    }
    slot.* += joined.len;
}

fn emitVariantSlotExpr(w: *std.Io.Writer, r: *Resolver, cases: []const wit.Case, expr: []const u8, slot_idx: usize) Error!void {
    if (slot_idx == 0) {
        try w.print("@as(i32, switch ({s}) {{", .{expr});
        for (cases, 0..) |c, i| {
            try w.writeAll(" .");
            try zigIdent(w, c.name);
            try w.print(" => {d},", .{i});
        }
        try w.writeAll(" })");
        return;
    }
    const joined = try variantJoinedPayload(r.gpa, r, cases);
    defer r.gpa.free(joined);
    try w.print("switch ({s}) {{", .{expr});
    for (cases) |c| {
        try w.writeAll(" .");
        try zigIdent(w, c.name);
        if (c.ty) |pty| {
            var case_flat: std.ArrayList(CoreType) = .empty;
            defer case_flat.deinit(r.gpa);
            try flattenType(&case_flat, r.gpa, r, pty);
            const payload_slot = slot_idx - 1;
            if (payload_slot < case_flat.items.len) {
                var nb: [16]u8 = undefined;
                const cap = allocCapture(r, &nb);
                const co = lowerCoerce(case_flat.items[payload_slot], joined[payload_slot]);
                try w.print(" => |{s}| {s}", .{ cap, co.pre });
                try emitFlatSlotExpr(w, r, pty, cap, payload_slot);
                try w.print("{s},", .{co.post});
                continue;
            }
        }
        try w.writeAll(" => 0,");
    }
    try w.writeAll(" }");
}

fn emitFlatSlotExpr(w: *std.Io.Writer, r: *Resolver, ty: wit.TypeRef, expr: []const u8, slot_idx: usize) Error!void {
    switch (ty.kind) {
        .bool => {
            if (slot_idx != 0) return Error.Unsupported;
            try w.print("@as(i32, if ({s}) 1 else 0)", .{expr});
        },
        .s8, .s16, .s32 => {
            if (slot_idx != 0) return Error.Unsupported;
            try w.print("@as(i32, {s})", .{expr});
        },
        .u8, .u16, .u32, .char => {
            if (slot_idx != 0) return Error.Unsupported;
            try w.print("@as(i32, @bitCast(@as(u32, {s})))", .{expr});
        },
        .s64 => {
            if (slot_idx != 0) return Error.Unsupported;
            try w.print("@as(i64, {s})", .{expr});
        },
        .u64 => {
            if (slot_idx != 0) return Error.Unsupported;
            try w.print("@as(i64, @bitCast({s}))", .{expr});
        },
        .f32, .f64 => {
            if (slot_idx != 0) return Error.Unsupported;
            try w.writeAll(expr);
        },
        .string => {
            switch (slot_idx) {
                0 => try w.print("@as(i32, @bitCast(@as(u32, @intCast(@intFromPtr({s}.ptr)))))", .{expr}),
                1 => try w.print("@as(i32, @bitCast(@as(u32, @intCast({s}.len))))", .{expr}),
                else => return Error.Unsupported,
            }
        },
        .list, .map => |inner| {
            switch (slot_idx) {
                0 => {
                    try w.writeAll("@as(i32, @bitCast(@as(u32, @intCast(");
                    try emitLowerListExpr(w, r, inner.*, expr);
                    try w.writeAll("))))");
                },
                1 => try w.print("@as(i32, @bitCast(@as(u32, @intCast({s}.len))))", .{expr}),
                else => return Error.Unsupported,
            }
        },
        .own, .borrow, .error_context, .stream, .future => {
            if (slot_idx != 0) return Error.Unsupported;
            try w.print("@as(i32, @bitCast(@intFromEnum({s})))", .{expr});
        },
        .named => |nm| {
            const scope = r.enterType(nm) orelse return Error.UnknownType;
            defer scope.deinit();
            const td = scope.entry.td;
            switch (td.body) {
                .alias => |a| try emitFlatSlotExpr(w, r, a, expr, slot_idx),
                .@"enum" => {
                    if (slot_idx != 0) return Error.Unsupported;
                    try w.print("@as(i32, @bitCast(@as(u32, @intFromEnum({s}))))", .{expr});
                },
                .resource => {
                    if (slot_idx != 0) return Error.Unsupported;
                    try w.print("@as(i32, @bitCast(@intFromEnum({s})))", .{expr});
                },
                .flags => |labels| {
                    if (slot_idx != 0 or labels.len > 32) return Error.Unsupported;
                    const backing_bits = flagBackingBits(labels.len);
                    try w.print("@as(i32, @bitCast(@as(u32, @as(u{d}, @bitCast({s})))))", .{ backing_bits, expr });
                },
                .variant => |cases| try emitVariantSlotExpr(w, r, cases, expr, slot_idx),
                .record => |fields| try emitRecordSlotExpr(w, r, fields, expr, slot_idx),
            }
        },
        .tuple => |elems| try emitTupleSlotExpr(w, r, elems, expr, slot_idx),
        .option => |inner| try emitOptionSlotExpr(w, r, inner.*, expr, slot_idx),
        .result => |info| try emitResultSlotExpr(w, r, info, expr, slot_idx),
        .list_fixed => |info| try emitListFixedSlotExpr(w, r, info, expr, slot_idx),
    }
}

fn emitListFixedSlotExpr(w: *std.Io.Writer, r: *Resolver, info: anytype, expr: []const u8, slot_idx: usize) Error!void {
    var elem_flat: std.ArrayList(CoreType) = .empty;
    defer elem_flat.deinit(r.gpa);
    try flattenType(&elem_flat, r.gpa, r, info.elem.*);
    if (elem_flat.items.len == 0) return Error.Unsupported;
    const target_elem = slot_idx / elem_flat.items.len;
    const target_subslot = slot_idx % elem_flat.items.len;
    if (target_elem >= info.len) return Error.Unsupported;
    const sub_expr = try std.fmt.allocPrint(r.gpa, "{s}[{d}]", .{ expr, target_elem });
    defer r.gpa.free(sub_expr);
    try emitFlatSlotExpr(w, r, info.elem.*, sub_expr, target_subslot);
}

fn emitRecordSlotExpr(w: *std.Io.Writer, r: *Resolver, fields: []const wit.Field, expr: []const u8, slot_idx: usize) Error!void {
    var seen: usize = 0;
    for (fields) |fld| {
        var field_flat: std.ArrayList(CoreType) = .empty;
        defer field_flat.deinit(r.gpa);
        try flattenType(&field_flat, r.gpa, r, fld.ty);
        if (slot_idx < seen + field_flat.items.len) {
            const fld_zig = try zigIdentAlloc(r.gpa, fld.name);
            defer r.gpa.free(fld_zig);
            const sub_expr = try std.fmt.allocPrint(r.gpa, "{s}.{s}", .{ expr, fld_zig });
            defer r.gpa.free(sub_expr);
            try emitFlatSlotExpr(w, r, fld.ty, sub_expr, slot_idx - seen);
            return;
        }
        seen += field_flat.items.len;
    }
    return Error.Unsupported;
}

fn emitTupleSlotExpr(w: *std.Io.Writer, r: *Resolver, elems: []const wit.TypeRef, expr: []const u8, slot_idx: usize) Error!void {
    var seen: usize = 0;
    for (elems, 0..) |e, i| {
        var e_flat: std.ArrayList(CoreType) = .empty;
        defer e_flat.deinit(r.gpa);
        try flattenType(&e_flat, r.gpa, r, e);
        if (slot_idx < seen + e_flat.items.len) {
            const sub_expr = try std.fmt.allocPrint(r.gpa, "{s}[{d}]", .{ expr, i });
            defer r.gpa.free(sub_expr);
            try emitFlatSlotExpr(w, r, e, sub_expr, slot_idx - seen);
            return;
        }
        seen += e_flat.items.len;
    }
    return Error.Unsupported;
}

fn emitOptionSlotExpr(w: *std.Io.Writer, r: *Resolver, inner: wit.TypeRef, expr: []const u8, slot_idx: usize) Error!void {
    if (slot_idx == 0) {
        try w.print("@as(i32, if ({s} == null) 0 else 1)", .{expr});
        return;
    }
    var name_buf: [16]u8 = undefined;
    const cap = allocCapture(r, &name_buf);
    try w.print("if ({s}) |{s}| ", .{ expr, cap });
    try emitFlatSlotExpr(w, r, inner, cap, slot_idx - 1);
    try w.writeAll(" else 0");
}

fn emitResultSlotExpr(w: *std.Io.Writer, r: *Resolver, info: anytype, expr: []const u8, slot_idx: usize) Error!void {
    if (slot_idx == 0) {
        try w.print("@as(i32, @intFromEnum({s}))", .{expr});
        return;
    }
    var ok_flat: std.ArrayList(CoreType) = .empty;
    defer ok_flat.deinit(r.gpa);
    if (info.ok) |p| try flattenType(&ok_flat, r.gpa, r, p.*);
    var err_flat: std.ArrayList(CoreType) = .empty;
    defer err_flat.deinit(r.gpa);
    if (info.err) |p| try flattenType(&err_flat, r.gpa, r, p.*);
    const payload_slot = slot_idx - 1;
    const joined = try joinFlats(r.gpa, ok_flat.items, err_flat.items);
    defer r.gpa.free(joined);

    try w.print("switch ({s}) {{", .{expr});
    if (info.ok) |p| {
        if (payload_slot < ok_flat.items.len) {
            var nb: [16]u8 = undefined;
            const cap = allocCapture(r, &nb);
            const co = lowerCoerce(ok_flat.items[payload_slot], joined[payload_slot]);
            try w.print(" .ok => |{s}| {s}", .{ cap, co.pre });
            try emitFlatSlotExpr(w, r, p.*, cap, payload_slot);
            try w.print("{s},", .{co.post});
        } else {
            try w.writeAll(" .ok => 0,");
        }
    } else {
        try w.writeAll(" .ok => 0,");
    }
    if (info.err) |p| {
        if (payload_slot < err_flat.items.len) {
            var nb: [16]u8 = undefined;
            const cap = allocCapture(r, &nb);
            const co = lowerCoerce(err_flat.items[payload_slot], joined[payload_slot]);
            try w.print(" .err => |{s}| {s}", .{ cap, co.pre });
            try emitFlatSlotExpr(w, r, p.*, cap, payload_slot);
            try w.print("{s},", .{co.post});
        } else {
            try w.writeAll(" .err => 0,");
        }
    } else {
        try w.writeAll(" .err => 0,");
    }
    try w.writeAll(" }");
}

fn emitFuncAliases(w: *std.Io.Writer, r: *Resolver, fn_prefix: []const u8, f: wit.Func) Error!void {
    if (f.results.len == 1) {
        const ty = f.results[0].ty;
        if (needsAlias(ty.kind)) {
            try w.writeAll("pub const ");
            try emitAliasName(w, r, fn_prefix, .result);
            try w.writeAll(" = ");
            try emitTypeRef(w, r, ty);
            try w.writeAll(";\n");
        }
    }
    for (f.params) |p| {
        if (!needsAlias(p.ty.kind)) continue;
        try w.writeAll("pub const ");
        try emitAliasName(w, r, fn_prefix, .{ .param = p.name });
        try w.writeAll(" = ");
        try emitTypeRef(w, r, p.ty);
        try w.writeAll(";\n");
    }
}

// =====================================================================
// Type emission (Zig declarations corresponding to WIT types)
// =====================================================================

/// Emit `///`-prefixed lines for any non-empty docs payload. The
/// parser collects `///` source lines into a `\n`-joined buffer; this
/// rewrites each line with the Zig doc-comment marker so IDEs can
/// surface hover-help for generated decls. Caller controls indentation.
fn emitDocs(w: *std.Io.Writer, docs: []const u8, indent: []const u8) Error!void {
    const trimmed = std.mem.trimEnd(u8, docs, "\n");
    if (trimmed.len == 0) return;
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    while (it.next()) |line| {
        try w.writeAll(indent);
        if (line.len == 0) {
            try w.writeAll("///\n");
        } else {
            try w.writeAll("/// ");
            try w.writeAll(line);
            try w.writeAll("\n");
        }
    }
}

fn emitTypeDecl(w: *std.Io.Writer, r: *Resolver, decl_name: []const u8, t: wit.TypeDef) Error!void {
    try emitDocs(w, t.docs, "    ");
    try w.writeAll("pub const ");
    try zigIdent(w, decl_name);
    try w.writeAll(" = ");
    switch (t.body) {
        .record => |fields| {
            try w.writeAll("struct {\n");
            for (fields) |f| {
                try emitDocs(w, f.docs, "        ");
                try w.writeAll("    ");
                try zigIdent(w, f.name);
                try w.writeAll(": ");
                try emitTypeRef(w, r, f.ty);
                try w.writeAll(",\n");
            }
            try w.writeAll("};\n\n");
        },
        .variant => |cases| {
            try w.writeAll("union(enum) {\n");
            for (cases) |c| {
                try emitDocs(w, c.docs, "        ");
                try w.writeAll("    ");
                try zigIdent(w, c.name);
                if (c.ty) |ty| {
                    try w.writeAll(": ");
                    try emitTypeRef(w, r, ty);
                } else {
                    try w.writeAll(": void");
                }
                try w.writeAll(",\n");
            }
            try w.writeAll("};\n\n");
        },
        .@"enum" => |cases| {
            const width: usize = if (cases.len <= 256) 8 else if (cases.len <= 65536) 16 else 32;
            try w.print("enum(u{d}) {{\n", .{width});
            for (cases) |c| {
                try emitDocs(w, c.docs, "        ");
                try w.writeAll("    ");
                try zigIdent(w, c.name);
                try w.writeAll(",\n");
            }
            try w.writeAll("};\n\n");
        },
        .flags => |labels| {
            const layout = if (comptime std.zig.Token.getKeyword("bitpack") != null) "bitpack" else "packed";
            try w.writeAll(layout ++ " struct(u");
            const total_bits: usize = if (labels.len <= 8) 8 else if (labels.len <= 16) 16 else if (labels.len <= 32) 32 else ((labels.len + 31) / 32) * 32;
            try w.print("{d}) {{\n", .{total_bits});
            for (labels) |l| {
                try emitDocs(w, l.docs, "        ");
                try w.writeAll("    ");
                try zigIdent(w, l.name);
                try w.writeAll(": bool,\n");
            }
            const pad = total_bits - labels.len;
            if (pad > 0) try w.print("    _pad: u{d} = 0,\n", .{pad});
            try w.writeAll("};\n\n");
        },
        .alias => |ty| {
            try emitTypeRef(w, r, ty);
            try w.writeAll(";\n\n");
        },
        .resource => {
            // Resources are exposed to user code as an opaque handle
            // (a distinct integer type). The host owns the underlying
            // object; the guest only sees the handle's value.
            try w.writeAll("enum(u32) { _ };\n\n");
        },
    }
}

fn emitTypeRef(w: *std.Io.Writer, r: *Resolver, t: wit.TypeRef) Error!void {
    switch (t.kind) {
        .bool => try w.writeAll("bool"),
        .s8 => try w.writeAll("i8"),
        .u8 => try w.writeAll("u8"),
        .s16 => try w.writeAll("i16"),
        .u16 => try w.writeAll("u16"),
        .s32 => try w.writeAll("i32"),
        .u32 => try w.writeAll("u32"),
        .s64 => try w.writeAll("i64"),
        .u64 => try w.writeAll("u64"),
        .f32 => try w.writeAll("f32"),
        .f64 => try w.writeAll("f64"),
        .char => try w.writeAll("u21"),
        .string => try w.writeAll("[]const u8"),
        .error_context => try w.writeAll("_abi.ErrorContext"),
        // A map binds as a slice of key/value pairs, its canonical
        // despecialization. Duplicate-key policy is the consumer's.
        .list, .map => |inner| {
            try w.writeAll("[]const ");
            try emitTypeRef(w, r, inner.*);
        },
        .list_fixed => |info| {
            try w.print("[{d}]", .{info.len});
            try emitTypeRef(w, r, info.elem.*);
        },
        .option => |inner| {
            try w.writeAll("?");
            try emitTypeRef(w, r, inner.*);
        },
        .result => |info| {
            try w.writeAll("union(enum) { ok");
            if (info.ok) |p| {
                try w.writeAll(": ");
                try emitTypeRef(w, r, p.*);
            } else try w.writeAll(": void");
            try w.writeAll(", err");
            if (info.err) |p| {
                try w.writeAll(": ");
                try emitTypeRef(w, r, p.*);
            } else try w.writeAll(": void");
            try w.writeAll(" }");
        },
        .tuple => |elems| {
            try w.writeAll("struct { ");
            for (elems, 0..) |e, i| {
                if (i != 0) try w.writeAll(", ");
                try emitTypeRef(w, r, e);
            }
            try w.writeAll(" }");
        },
        .own => |name| try emitNamedTypeRef(w, r, name),
        .borrow => |name| if (r.exportedResource(name)) |er| {
            try w.writeAll("*");
            try er.writeImplPath(w);
            try w.writeAll(".State");
        } else try emitNamedTypeRef(w, r, name),
        .stream => try w.writeAll("_abi.Stream"),
        .future => try w.writeAll("_abi.Future"),
        .named => |name| try emitNamedTypeRef(w, r, name),
    }
}

/// Rooted paths avoid ambiguity with world aliases and interface members.
fn emitNamedTypeRef(w: *std.Io.Writer, r: *Resolver, name: []const u8) Error!void {
    const entry = r.resolveEntry(name) orelse return Error.UnknownType;
    const owner = entry.iface_prefix;
    if (owner.len == 0) return zigIdent(w, r.worldTypeName(entry.td.name));
    try w.writeAll("_root.");
    try zigIdent(w, owner);
    try w.writeAll(".types.");
    try zigIdent(w, entry.td.name);
}

// =====================================================================
// Lifting / lowering across the canonical-ABI memory layout.
// =====================================================================

/// Emit an expression that lifts a list from linear memory into a
/// `[]const T`. Punnable elements reinterpret the canonical buffer in
/// place; everything else copies element-by-element into a fresh
/// array from the realloc arena, lifting each element through its
/// canonical layout. `ptr_expr` / `len_expr` must be usize-typed.
fn emitLiftListExpr(w: *std.Io.Writer, r: *Resolver, elem: wit.TypeRef, ptr_expr: []const u8, len_expr: []const u8, zig_type: []const u8) Error!void {
    if (isPunnableListElem(r, elem)) {
        try w.print("@as([*]const @typeInfo({s}).pointer.child, @ptrFromInt({s}))[0..{s}]", .{ zig_type, ptr_expr, len_expr });
        return;
    }
    const n = r.label_counter;
    r.label_counter += 1;
    const el = try layoutOf(r, elem);
    // Re-emitting an anonymous result creates a distinct Zig union.
    // Reuse the element type of the destination slice throughout.
    try w.print("blk_le_{d}: {{ const _lp_{d}: usize = {s}; const _ln_{d}: usize = {s}; const _LT_{d} = @typeInfo({s}).pointer.child; var _lo_{d}: []const _LT_{d} = &.{{}}; ", .{ n, n, ptr_expr, n, len_expr, n, zig_type, n, n });
    try w.print("if (_ln_{d} != 0) {{ const _lb_{d}: [*]_LT_{d} = @ptrCast(@alignCast(cabi_realloc(null, 0, @alignOf(_LT_{d}), _ln_{d} * @sizeOf(_LT_{d})).?)); ", .{ n, n, n, n, n, n });
    try w.print("for (0.._ln_{d}) |_li_{d}| _lb_{d}[_li_{d}] = ", .{ n, n, n, n });
    const base = try std.fmt.allocPrint(r.gpa, "(_lp_{d} + _li_{d} * {d})", .{ n, n, el.size });
    defer r.gpa.free(base);
    const elem_type = try std.fmt.allocPrint(r.gpa, "_LT_{d}", .{n});
    defer r.gpa.free(elem_type);
    try emitLoadMem(w, r, elem, base, 0, elem_type);
    try w.print("; _lo_{d} = _lb_{d}[0.._ln_{d}]; }} break :blk_le_{d} _lo_{d}; }}", .{ n, n, n, n, n });
}

/// Emit an expression yielding the canonical buffer address of `expr`
/// (a Zig slice) as a usize. Punnable elements pass the slice's own
/// storage; everything else lowers element-by-element into a buffer
/// from the realloc arena, which lives until the surrounding task's
/// exit — the lifetime the host needs to lift it. For an empty slice
/// no allocation is made and an aligned dangling address is produced
/// (the spec only checks alignment and bounds for zero-length views).
fn emitLowerListExpr(w: *std.Io.Writer, r: *Resolver, elem: wit.TypeRef, expr: []const u8) Error!void {
    if (isPunnableListElem(r, elem)) {
        try w.print("@intFromPtr({s}.ptr)", .{expr});
        return;
    }
    const n = r.label_counter;
    r.label_counter += 1;
    const el = try layoutOf(r, elem);
    try w.print("blk_ls_{d}: {{ const _sb_{d}: usize = if ({s}.len == 0) {d} else @intFromPtr(cabi_realloc(null, 0, {d}, {s}.len * {d}).?); for ({s}, 0..) |_se_{d}, _si_{d}| {{\n", .{ n, n, expr, el.@"align", el.@"align", expr, el.size, expr, n, n });
    const base = try std.fmt.allocPrint(r.gpa, "(_sb_{d} + _si_{d} * {d})", .{ n, n, el.size });
    defer r.gpa.free(base);
    const elem_expr = try std.fmt.allocPrint(r.gpa, "_se_{d}", .{n});
    defer r.gpa.free(elem_expr);
    try emitStoreMem(w, r, elem, elem_expr, base, 0);
    try w.print("    }} break :blk_ls_{d} _sb_{d}; }}", .{ n, n });
}

/// Emit a Zig expression that loads a value of WIT type `ty` from
/// linear memory at `base_ptr_expr + offset`.
fn emitLoadMem(w: *std.Io.Writer, r: *Resolver, ty: wit.TypeRef, base: []const u8, offset: u32, zig_type: []const u8) Error!void {
    switch (ty.kind) {
        .bool => try w.print("(@as(*const u8, @ptrFromInt({s} + {d})).* != 0)", .{ base, offset }),
        .s8 => try w.print("@as(*const i8, @ptrFromInt({s} + {d})).*", .{ base, offset }),
        .u8 => try w.print("@as(*const u8, @ptrFromInt({s} + {d})).*", .{ base, offset }),
        .s16 => try w.print("@as(*align(2) const i16, @ptrFromInt({s} + {d})).*", .{ base, offset }),
        .u16 => try w.print("@as(*align(2) const u16, @ptrFromInt({s} + {d})).*", .{ base, offset }),
        .s32 => try w.print("@as(*align(4) const i32, @ptrFromInt({s} + {d})).*", .{ base, offset }),
        .u32 => try w.print("@as(*align(4) const u32, @ptrFromInt({s} + {d})).*", .{ base, offset }),
        .s64 => try w.print("@as(*align(8) const i64, @ptrFromInt({s} + {d})).*", .{ base, offset }),
        .u64 => try w.print("@as(*align(8) const u64, @ptrFromInt({s} + {d})).*", .{ base, offset }),
        .f32 => try w.print("@as(*align(4) const f32, @ptrFromInt({s} + {d})).*", .{ base, offset }),
        .f64 => try w.print("@as(*align(8) const f64, @ptrFromInt({s} + {d})).*", .{ base, offset }),
        .char => try w.print("_abi.liftChar(@as(*align(4) const u32, @ptrFromInt({s} + {d})).*)", .{ base, offset }),
        .string => {
            try w.print("@as([*]const u8, @ptrFromInt(@as(*align(4) const u32, @ptrFromInt({s} + {d})).*))[0..@as(*align(4) const u32, @ptrFromInt({s} + {d})).*]", .{ base, offset, base, offset + 4 });
        },
        .list, .map => |inner| {
            const ptr_expr = try std.fmt.allocPrint(r.gpa, "@as(usize, @intCast(@as(*align(4) const u32, @ptrFromInt({s} + {d})).*))", .{ base, offset });
            defer r.gpa.free(ptr_expr);
            const len_expr = try std.fmt.allocPrint(r.gpa, "@as(usize, @intCast(@as(*align(4) const u32, @ptrFromInt({s} + {d})).*))", .{ base, offset + 4 });
            defer r.gpa.free(len_expr);
            try emitLiftListExpr(w, r, inner.*, ptr_expr, len_expr, zig_type);
        },
        .own, .borrow => |name| {
            const is_rep = ty.kind == .borrow and r.exportedResource(name) != null;
            const cast = if (is_rep) "@ptrFromInt(@as(usize, " else "@enumFromInt((";
            try w.print("{s}@as(*align(4) const u32, @ptrFromInt({s} + {d})).*))", .{ cast, base, offset });
        },
        .error_context => try w.print("@as(_abi.ErrorContext, @enumFromInt(@as(*align(4) const u32, @ptrFromInt({s} + {d})).*))", .{ base, offset }),
        .stream => try w.print("@as(_abi.Stream, @enumFromInt(@as(*align(4) const u32, @ptrFromInt({s} + {d})).*))", .{ base, offset }),
        .future => try w.print("@as(_abi.Future, @enumFromInt(@as(*align(4) const u32, @ptrFromInt({s} + {d})).*))", .{ base, offset }),
        .named => |nm| {
            const scope = r.enterType(nm) orelse return Error.UnknownType;
            defer scope.deinit();
            const td = scope.entry.td;
            switch (td.body) {
                .record => |fields| {
                    var f_off: u32 = 0;
                    try w.writeAll(".{");
                    for (fields, 0..) |f, i| {
                        const fl = try layoutOf(r, f.ty);
                        f_off = alignTo(f_off, fl.@"align");
                        if (i != 0) try w.writeAll(",");
                        try w.writeAll(" .");
                        try zigIdent(w, f.name);
                        try w.writeAll(" = ");
                        const field_type = try fieldTypeAlloc(r.gpa, zig_type, f.name);
                        defer r.gpa.free(field_type);
                        try emitLoadMem(w, r, f.ty, base, offset + f_off, field_type);
                        f_off += fl.size;
                    }
                    try w.writeAll(" }");
                },
                .variant => |cases| {
                    const disc_s = discSize(cases.len);
                    var payload_align: u32 = 1;
                    for (cases) |c| {
                        if (c.ty == null) continue;
                        const cl = try layoutOf(r, c.ty.?);
                        if (cl.@"align" > payload_align) payload_align = cl.@"align";
                    }
                    const p_off = payloadOffset(disc_s, payload_align);
                    const n = r.label_counter;
                    r.label_counter += 1;
                    try w.print("blk_lv_{d}: {{ const _dlv_{d} = ", .{ n, n });
                    try emitLoadDisc(w, base, offset, disc_s);
                    try w.print("; break :blk_lv_{d} switch (_dlv_{d}) {{", .{ n, n });
                    for (cases, 0..) |c, i| {
                        try w.print(" {d} => .{{ .", .{i});
                        try zigIdent(w, c.name);
                        if (c.ty) |pty| {
                            try w.writeAll(" = ");
                            const field_type = try fieldTypeAlloc(r.gpa, zig_type, c.name);
                            defer r.gpa.free(field_type);
                            try emitLoadMem(w, r, pty, base, offset + p_off, field_type);
                        } else try w.writeAll(" = {}");
                        try w.writeAll(" },");
                    }
                    try w.writeAll(" else => _abi.trap() }; }");
                },
                .@"enum" => |cases| {
                    try w.writeAll("_abi.liftEnum(");
                    try emitNamedTypeRef(w, r, td.name);
                    try w.writeAll(", ");
                    try emitLoadDisc(w, base, offset, discSize(cases.len));
                    try w.writeAll(")");
                },
                .flags => |labels| {
                    const sz = (try layoutNamed(r, td.name)).size;
                    _ = labels;
                    try w.print("@bitCast(@as([{d}]u8, @as(*const [{d}]u8, @ptrFromInt({s} + {d})).*))", .{ sz, sz, base, offset });
                },
                .alias => |a| try emitLoadMem(w, r, a, base, offset, zig_type),
                .resource => try w.print("@enumFromInt(@as(*align(4) const u32, @ptrFromInt({s} + {d})).*)", .{ base, offset }),
            }
        },
        .option => |inner| {
            const inner_layout = try layoutOf(r, inner.*);
            const p_off = payloadOffset(1, inner_layout.@"align");
            const n = r.label_counter;
            r.label_counter += 1;
            try w.print("blk_lo_{d}: {{ const _dlo_{d} = ", .{ n, n });
            try emitLoadDisc(w, base, offset, 1);
            try w.print("; break :blk_lo_{d} switch (_dlo_{d}) {{ 0 => null, 1 => ", .{ n, n });
            const child_type = try optionalChildTypeAlloc(r.gpa, zig_type);
            defer r.gpa.free(child_type);
            const wrap = isOptional(r, inner.*);
            if (wrap) try w.print("@as({s}, ", .{child_type});
            try emitLoadMem(w, r, inner.*, base, offset + p_off, child_type);
            if (wrap) try w.writeAll(")");
            try w.writeAll(", else => _abi.trap() }; }");
        },
        .result => |info| {
            var payload_align: u32 = 1;
            if (info.ok) |p| {
                const l = try layoutOf(r, p.*);
                if (l.@"align" > payload_align) payload_align = l.@"align";
            }
            if (info.err) |p| {
                const l = try layoutOf(r, p.*);
                if (l.@"align" > payload_align) payload_align = l.@"align";
            }
            const p_off = payloadOffset(1, payload_align);
            const n = r.label_counter;
            r.label_counter += 1;
            try w.print("blk_lr_{d}: {{ const _dlr_{d} = ", .{ n, n });
            try emitLoadDisc(w, base, offset, 1);
            try w.print("; break :blk_lr_{d} switch (_dlr_{d}) {{ 0 => .{{ .ok = ", .{ n, n });
            if (info.ok) |p| {
                const field_type = try fieldTypeAlloc(r.gpa, zig_type, "ok");
                defer r.gpa.free(field_type);
                try emitLoadMem(w, r, p.*, base, offset + p_off, field_type);
            } else try w.writeAll("{}");
            try w.writeAll(" }, 1 => .{ .err = ");
            if (info.err) |p| {
                const field_type = try fieldTypeAlloc(r.gpa, zig_type, "err");
                defer r.gpa.free(field_type);
                try emitLoadMem(w, r, p.*, base, offset + p_off, field_type);
            } else try w.writeAll("{}");
            try w.writeAll(" }, else => _abi.trap() }; }");
        },
        .tuple => |elems| {
            try w.writeAll(".{");
            var f_off: u32 = 0;
            for (elems, 0..) |e, i| {
                const fl = try layoutOf(r, e);
                f_off = alignTo(f_off, fl.@"align");
                if (i != 0) try w.writeAll(",");
                try w.writeAll(" ");
                const field_type = try tupleFieldTypeAlloc(r.gpa, zig_type, i);
                defer r.gpa.free(field_type);
                try emitLoadMem(w, r, e, base, offset + f_off, field_type);
                f_off += fl.size;
            }
            try w.writeAll(" }");
        },
        .list_fixed => |info| {
            const el = try layoutOf(r, info.elem.*);
            try w.writeAll(".{");
            const elem_type = try arrayChildTypeAlloc(r.gpa, zig_type);
            defer r.gpa.free(elem_type);
            var i: u32 = 0;
            while (i < info.len) : (i += 1) {
                if (i != 0) try w.writeAll(",");
                try w.writeAll(" ");
                try emitLoadMem(w, r, info.elem.*, base, offset + i * el.size, elem_type);
            }
            try w.writeAll(" }");
        },
    }
}

fn emitLoadDisc(w: *std.Io.Writer, base: []const u8, offset: u32, size: u32) Error!void {
    switch (size) {
        1 => try w.print("@as(*const u8, @ptrFromInt({s} + {d})).*", .{ base, offset }),
        2 => try w.print("@as(*align(2) const u16, @ptrFromInt({s} + {d})).*", .{ base, offset }),
        4 => try w.print("@as(*align(4) const u32, @ptrFromInt({s} + {d})).*", .{ base, offset }),
        else => unreachable,
    }
}

/// Emit Zig statements that store `expr` of WIT type `ty` to
/// `base + offset`. The expression is reused literally several times,
/// so callers should already have it inside a let-bound name to
/// avoid re-evaluation.
fn emitStoreMem(w: *std.Io.Writer, r: *Resolver, ty: wit.TypeRef, expr: []const u8, base: []const u8, offset: u32) Error!void {
    switch (ty.kind) {
        .bool => try w.print("    @as(*u8, @ptrFromInt({s} + {d})).* = if ({s}) 1 else 0;\n", .{ base, offset, expr }),
        .s8 => try w.print("    @as(*i8, @ptrFromInt({s} + {d})).* = {s};\n", .{ base, offset, expr }),
        .u8 => try w.print("    @as(*u8, @ptrFromInt({s} + {d})).* = {s};\n", .{ base, offset, expr }),
        .s16 => try w.print("    @as(*align(2) i16, @ptrFromInt({s} + {d})).* = {s};\n", .{ base, offset, expr }),
        .u16 => try w.print("    @as(*align(2) u16, @ptrFromInt({s} + {d})).* = {s};\n", .{ base, offset, expr }),
        .s32 => try w.print("    @as(*align(4) i32, @ptrFromInt({s} + {d})).* = {s};\n", .{ base, offset, expr }),
        .u32 => try w.print("    @as(*align(4) u32, @ptrFromInt({s} + {d})).* = {s};\n", .{ base, offset, expr }),
        .s64 => try w.print("    @as(*align(8) i64, @ptrFromInt({s} + {d})).* = {s};\n", .{ base, offset, expr }),
        .u64 => try w.print("    @as(*align(8) u64, @ptrFromInt({s} + {d})).* = {s};\n", .{ base, offset, expr }),
        .f32 => try w.print("    @as(*align(4) f32, @ptrFromInt({s} + {d})).* = {s};\n", .{ base, offset, expr }),
        .f64 => try w.print("    @as(*align(8) f64, @ptrFromInt({s} + {d})).* = {s};\n", .{ base, offset, expr }),
        .char => try w.print("    @as(*align(4) u32, @ptrFromInt({s} + {d})).* = {s};\n", .{ base, offset, expr }),
        .string => {
            try w.print("    @as(*align(4) u32, @ptrFromInt({s} + {d})).* = @intCast(@intFromPtr({s}.ptr));\n", .{ base, offset, expr });
            try w.print("    @as(*align(4) u32, @ptrFromInt({s} + {d})).* = @intCast({s}.len);\n", .{ base, offset + 4, expr });
        },
        .list, .map => |inner| {
            try w.print("    @as(*align(4) u32, @ptrFromInt({s} + {d})).* = @intCast(", .{ base, offset });
            try emitLowerListExpr(w, r, inner.*, expr);
            try w.writeAll(");\n");
            try w.print("    @as(*align(4) u32, @ptrFromInt({s} + {d})).* = @intCast({s}.len);\n", .{ base, offset + 4, expr });
        },
        .own, .borrow, .error_context, .stream, .future => try w.print("    @as(*align(4) u32, @ptrFromInt({s} + {d})).* = @intFromEnum({s});\n", .{ base, offset, expr }),
        .named => |nm| {
            const scope = r.enterType(nm) orelse return Error.UnknownType;
            defer scope.deinit();
            const td = scope.entry.td;
            switch (td.body) {
                .record => |fields| {
                    var f_off: u32 = 0;
                    for (fields) |f| {
                        const fl = try layoutOf(r, f.ty);
                        f_off = alignTo(f_off, fl.@"align");
                        var sub: std.ArrayList(u8) = .empty;
                        defer sub.deinit(r.gpa);
                        try sub.appendSlice(r.gpa, expr);
                        try sub.append(r.gpa, '.');
                        try appendZigIdent(&sub, r.gpa, f.name);
                        try emitStoreMem(w, r, f.ty, sub.items, base, offset + f_off);
                        f_off += fl.size;
                    }
                },
                .variant => |cases| {
                    const disc_s = discSize(cases.len);
                    var payload_align: u32 = 1;
                    for (cases) |c| {
                        if (c.ty == null) continue;
                        const cl = try layoutOf(r, c.ty.?);
                        if (cl.@"align" > payload_align) payload_align = cl.@"align";
                    }
                    const p_off = payloadOffset(disc_s, payload_align);
                    try w.print("    switch ({s}) {{\n", .{expr});
                    for (cases, 0..) |c, i| {
                        try w.writeAll("        .");
                        try zigIdent(w, c.name);
                        var nb: [16]u8 = undefined;
                        const cap = allocCapture(r, &nb);
                        if (c.ty != null) {
                            try w.print(" => |{s}| {{\n", .{cap});
                        } else {
                            try w.writeAll(" => {\n");
                        }
                        try emitStoreDisc(w, base, offset, disc_s, i);
                        if (c.ty) |pty| {
                            try emitStoreMem(w, r, pty, cap, base, offset + p_off);
                        }
                        try w.writeAll("        },\n");
                    }
                    try w.writeAll("    }\n");
                },
                .@"enum" => |cases| {
                    try emitStoreDiscExpr(w, base, offset, discSize(cases.len), expr);
                },
                .flags => {
                    const sz = (try layoutNamed(r, td.name)).size;
                    try w.print("    @as(*[{d}]u8, @ptrFromInt({s} + {d})).* = @bitCast({s});\n", .{ sz, base, offset, expr });
                },
                .alias => |a| try emitStoreMem(w, r, a, expr, base, offset),
                .resource => try w.print("    @as(*align(4) u32, @ptrFromInt({s} + {d})).* = @intFromEnum({s});\n", .{ base, offset, expr }),
            }
        },
        .option => |inner| {
            const il = try layoutOf(r, inner.*);
            const p_off = payloadOffset(1, il.@"align");
            var nb: [16]u8 = undefined;
            const cap = allocCapture(r, &nb);
            try w.print("    if ({s}) |{s}| {{\n", .{ expr, cap });
            try emitStoreDisc(w, base, offset, 1, 1);
            try emitStoreMem(w, r, inner.*, cap, base, offset + p_off);
            try w.writeAll("    } else {\n");
            try emitStoreDisc(w, base, offset, 1, 0);
            try w.writeAll("    }\n");
        },
        .result => |info| {
            var payload_align: u32 = 1;
            if (info.ok) |p| {
                const l = try layoutOf(r, p.*);
                if (l.@"align" > payload_align) payload_align = l.@"align";
            }
            if (info.err) |p| {
                const l = try layoutOf(r, p.*);
                if (l.@"align" > payload_align) payload_align = l.@"align";
            }
            const p_off = payloadOffset(1, payload_align);
            var ok_nb: [16]u8 = undefined;
            const ok_cap = allocCapture(r, &ok_nb);
            var err_nb: [16]u8 = undefined;
            const err_cap = allocCapture(r, &err_nb);
            try w.print("    switch ({s}) {{\n", .{expr});
            try w.writeAll("        .ok");
            if (info.ok != null) try w.print(" => |{s}| {{\n", .{ok_cap}) else try w.writeAll(" => {\n");
            try emitStoreDisc(w, base, offset, 1, 0);
            if (info.ok) |p| try emitStoreMem(w, r, p.*, ok_cap, base, offset + p_off);
            try w.writeAll("        },\n");
            try w.writeAll("        .err");
            if (info.err != null) try w.print(" => |{s}| {{\n", .{err_cap}) else try w.writeAll(" => {\n");
            try emitStoreDisc(w, base, offset, 1, 1);
            if (info.err) |p| try emitStoreMem(w, r, p.*, err_cap, base, offset + p_off);
            try w.writeAll("        },\n");
            try w.writeAll("    }\n");
        },
        .tuple => |elems| {
            var f_off: u32 = 0;
            for (elems, 0..) |e, i| {
                const fl = try layoutOf(r, e);
                f_off = alignTo(f_off, fl.@"align");
                var sub: std.ArrayList(u8) = .empty;
                defer sub.deinit(r.gpa);
                try sub.appendSlice(r.gpa, expr);
                var num_buf: [16]u8 = undefined;
                const num_str = std.fmt.bufPrint(&num_buf, ".@\"{d}\"", .{i}) catch return Error.OutOfMemory;
                try sub.appendSlice(r.gpa, num_str);
                try emitStoreMem(w, r, e, sub.items, base, offset + f_off);
                f_off += fl.size;
            }
        },
        .list_fixed => |info| {
            const el = try layoutOf(r, info.elem.*);
            var i: u32 = 0;
            while (i < info.len) : (i += 1) {
                const sub = try std.fmt.allocPrint(r.gpa, "{s}[{d}]", .{ expr, i });
                defer r.gpa.free(sub);
                try emitStoreMem(w, r, info.elem.*, sub, base, offset + i * el.size);
            }
        },
    }
}

fn emitStoreDisc(w: *std.Io.Writer, base: []const u8, offset: u32, size: u32, value: usize) Error!void {
    switch (size) {
        1 => try w.print("            @as(*u8, @ptrFromInt({s} + {d})).* = {d};\n", .{ base, offset, value }),
        2 => try w.print("            @as(*align(2) u16, @ptrFromInt({s} + {d})).* = {d};\n", .{ base, offset, value }),
        4 => try w.print("            @as(*align(4) u32, @ptrFromInt({s} + {d})).* = {d};\n", .{ base, offset, value }),
        else => unreachable,
    }
}

fn emitStoreDiscExpr(w: *std.Io.Writer, base: []const u8, offset: u32, size: u32, expr: []const u8) Error!void {
    switch (size) {
        1 => try w.print("    @as(*u8, @ptrFromInt({s} + {d})).* = @intFromEnum({s});\n", .{ base, offset, expr }),
        2 => try w.print("    @as(*align(2) u16, @ptrFromInt({s} + {d})).* = @intFromEnum({s});\n", .{ base, offset, expr }),
        4 => try w.print("    @as(*align(4) u32, @ptrFromInt({s} + {d})).* = @intFromEnum({s});\n", .{ base, offset, expr }),
        else => unreachable,
    }
}

// =====================================================================
// Flat lifting / lowering
// =====================================================================

/// Emit a Zig expression that lifts a value of WIT type `ty` from the
/// flat parameter slots starting at `*slot`. Advances `*slot` past
/// the slots used. Slot identifiers are `p0`, `p1`, ... whose actual
/// core types are `slots` (the function's full flat signature, which
/// carries variant joins); each read coerces from the joined type to
/// the type this lift expects via emitSlotAs.
fn emitLiftFlat(w: *std.Io.Writer, r: *Resolver, ty: wit.TypeRef, slots: []const CoreType, slot: *usize, zig_type: []const u8) Error!void {
    switch (ty.kind) {
        .bool => {
            try w.writeAll("(");
            try emitSlotAs(w, slots, slot.*, .i32);
            try w.writeAll(" != 0)");
            slot.* += 1;
        },
        .s8 => {
            try w.writeAll("@as(i8, @truncate(");
            try emitSlotAs(w, slots, slot.*, .i32);
            try w.writeAll("))");
            slot.* += 1;
        },
        .u8 => {
            try w.writeAll("@as(u8, @truncate(@as(u32, @bitCast(");
            try emitSlotAs(w, slots, slot.*, .i32);
            try w.writeAll("))))");
            slot.* += 1;
        },
        .s16 => {
            try w.writeAll("@as(i16, @truncate(");
            try emitSlotAs(w, slots, slot.*, .i32);
            try w.writeAll("))");
            slot.* += 1;
        },
        .u16 => {
            try w.writeAll("@as(u16, @truncate(@as(u32, @bitCast(");
            try emitSlotAs(w, slots, slot.*, .i32);
            try w.writeAll("))))");
            slot.* += 1;
        },
        .s32 => {
            try emitSlotAs(w, slots, slot.*, .i32);
            slot.* += 1;
        },
        .u32 => {
            try w.writeAll("@as(u32, @bitCast(");
            try emitSlotAs(w, slots, slot.*, .i32);
            try w.writeAll("))");
            slot.* += 1;
        },
        .s64 => {
            try emitSlotAs(w, slots, slot.*, .i64);
            slot.* += 1;
        },
        .u64 => {
            try w.writeAll("@as(u64, @bitCast(");
            try emitSlotAs(w, slots, slot.*, .i64);
            try w.writeAll("))");
            slot.* += 1;
        },
        .f32 => {
            try emitSlotAs(w, slots, slot.*, .f32);
            slot.* += 1;
        },
        .f64 => {
            try emitSlotAs(w, slots, slot.*, .f64);
            slot.* += 1;
        },
        .char => {
            try w.writeAll("_abi.liftChar(@as(u32, @bitCast(");
            try emitSlotAs(w, slots, slot.*, .i32);
            try w.writeAll(")))");
            slot.* += 1;
        },
        .string => {
            try w.writeAll("@as([*]const u8, @ptrFromInt(@as(usize, @intCast(@as(u32, @bitCast(");
            try emitSlotAs(w, slots, slot.*, .i32);
            try w.writeAll("))))))[0..@as(usize, @intCast(@as(u32, @bitCast(");
            try emitSlotAs(w, slots, slot.* + 1, .i32);
            try w.writeAll("))))]");
            slot.* += 2;
        },
        .list, .map => |inner| {
            const p_slot = try slotAsAlloc(r.gpa, slots, slot.*, .i32);
            defer r.gpa.free(p_slot);
            const l_slot = try slotAsAlloc(r.gpa, slots, slot.* + 1, .i32);
            defer r.gpa.free(l_slot);
            const ptr_expr = try std.fmt.allocPrint(r.gpa, "@as(usize, @intCast(@as(u32, @bitCast({s}))))", .{p_slot});
            defer r.gpa.free(ptr_expr);
            const len_expr = try std.fmt.allocPrint(r.gpa, "@as(usize, @intCast(@as(u32, @bitCast({s}))))", .{l_slot});
            defer r.gpa.free(len_expr);
            try emitLiftListExpr(w, r, inner.*, ptr_expr, len_expr, zig_type);
            slot.* += 2;
        },
        .own, .borrow => |name| {
            const is_rep = ty.kind == .borrow and r.exportedResource(name) != null;
            try w.writeAll(if (is_rep) "@ptrFromInt(@as(usize, @as(u32, @bitCast(" else "@enumFromInt(@as(u32, @bitCast(");
            try emitSlotAs(w, slots, slot.*, .i32);
            try w.writeAll(if (is_rep) "))))" else ")))");
            slot.* += 1;
        },
        .option => |inner| {
            const n = r.label_counter;
            r.label_counter += 1;
            try w.print("blk_o_{d}: {{ const _do_{d} = ", .{ n, n });
            try emitSlotAs(w, slots, slot.*, .i32);
            try w.print("; break :blk_o_{d} switch (_do_{d}) {{ 0 => null, 1 => ", .{ n, n });
            slot.* += 1;
            const child_type = try optionalChildTypeAlloc(r.gpa, zig_type);
            defer r.gpa.free(child_type);
            const wrap = isOptional(r, inner.*);
            if (wrap) try w.print("@as({s}, ", .{child_type});
            try emitLiftFlat(w, r, inner.*, slots, slot, child_type);
            if (wrap) try w.writeAll(")");
            try w.writeAll(", else => _abi.trap() }; }");
        },
        .result => |info| {
            const n = r.label_counter;
            r.label_counter += 1;
            try w.print("blk_r_{d}: {{ const _dr_{d} = ", .{ n, n });
            try emitSlotAs(w, slots, slot.*, .i32);
            try w.print("; break :blk_r_{d} switch (_dr_{d}) {{ 0 => .{{ .ok = ", .{ n, n });
            slot.* += 1;
            const after_disc = slot.*;
            if (info.ok) |p| {
                const field_type = try fieldTypeAlloc(r.gpa, zig_type, "ok");
                defer r.gpa.free(field_type);
                try emitLiftFlat(w, r, p.*, slots, slot, field_type);
            } else try w.writeAll("{}");
            const ok_end = slot.*;
            try w.writeAll(" }, 1 => .{ .err = ");
            slot.* = after_disc;
            if (info.err) |p| {
                const field_type = try fieldTypeAlloc(r.gpa, zig_type, "err");
                defer r.gpa.free(field_type);
                try emitLiftFlat(w, r, p.*, slots, slot, field_type);
            } else try w.writeAll("{}");
            const err_end = slot.*;
            try w.writeAll(" }, else => _abi.trap() }; }");
            slot.* = if (ok_end > err_end) ok_end else err_end;
        },
        .tuple => |elems| {
            try w.writeAll(".{ ");
            for (elems, 0..) |e, i| {
                if (i != 0) try w.writeAll(", ");
                const field_type = try tupleFieldTypeAlloc(r.gpa, zig_type, i);
                defer r.gpa.free(field_type);
                try emitLiftFlat(w, r, e, slots, slot, field_type);
            }
            try w.writeAll(" }");
        },
        .named => |nm| {
            const scope = r.enterType(nm) orelse return Error.UnknownType;
            defer scope.deinit();
            const td = scope.entry.td;
            switch (td.body) {
                .record => |fields| {
                    try w.writeAll(".{ ");
                    for (fields, 0..) |f, i| {
                        if (i != 0) try w.writeAll(", ");
                        try w.writeAll(".");
                        try zigIdent(w, f.name);
                        try w.writeAll(" = ");
                        const field_type = try fieldTypeAlloc(r.gpa, zig_type, f.name);
                        defer r.gpa.free(field_type);
                        try emitLiftFlat(w, r, f.ty, slots, slot, field_type);
                    }
                    try w.writeAll(" }");
                },
                .variant => |cases| {
                    const n = r.label_counter;
                    r.label_counter += 1;
                    try w.print("blk_v_{d}: {{ const _dv_{d} = ", .{ n, n });
                    try emitSlotAs(w, slots, slot.*, .i32);
                    try w.print("; break :blk_v_{d} switch (_dv_{d}) {{", .{ n, n });
                    slot.* += 1;
                    const after_disc = slot.*;
                    const joined = try variantJoinedPayload(r.gpa, r, cases);
                    defer r.gpa.free(joined);
                    for (cases, 0..) |c, i| {
                        try w.print(" {d} => .{{ .", .{i});
                        try zigIdent(w, c.name);
                        if (c.ty) |pty| {
                            try w.writeAll(" = ");
                            slot.* = after_disc;
                            const field_type = try fieldTypeAlloc(r.gpa, zig_type, c.name);
                            defer r.gpa.free(field_type);
                            try emitLiftFlat(w, r, pty, slots, slot, field_type);
                        } else try w.writeAll(" = {}");
                        try w.writeAll(" },");
                    }
                    try w.writeAll(" else => _abi.trap() }; }");
                    slot.* = after_disc + joined.len;
                },
                .@"enum" => {
                    try w.writeAll("_abi.liftEnum(");
                    try emitNamedTypeRef(w, r, td.name);
                    try w.writeAll(", @as(u32, @bitCast(");
                    try emitSlotAs(w, slots, slot.*, .i32);
                    try w.writeAll(")))");
                    slot.* += 1;
                },
                .flags => |labels| {
                    const w_count: usize = if (labels.len <= 32) 1 else if (labels.len <= 64) 2 else (labels.len + 31) / 32;
                    if (w_count == 1) {
                        const backing_bits = flagBackingBits(labels.len);
                        try w.print("@bitCast(@as(u{d}, @truncate(@as(u32, @bitCast(", .{backing_bits});
                        try emitSlotAs(w, slots, slot.*, .i32);
                        try w.writeAll(")))))");
                        slot.* += 1;
                    } else return Error.Unsupported;
                },
                .alias => |a| try emitLiftFlat(w, r, a, slots, slot, zig_type),
                .resource => {
                    try w.writeAll("@enumFromInt(@as(u32, @bitCast(");
                    try emitSlotAs(w, slots, slot.*, .i32);
                    try w.writeAll(")))");
                    slot.* += 1;
                },
            }
        },
        .error_context => {
            try w.writeAll("@as(_abi.ErrorContext, @enumFromInt(@as(u32, @bitCast(");
            try emitSlotAs(w, slots, slot.*, .i32);
            try w.writeAll("))))");
            slot.* += 1;
        },
        .stream, .future => {
            try w.writeAll("@enumFromInt(@as(u32, @bitCast(");
            try emitSlotAs(w, slots, slot.*, .i32);
            try w.writeAll(")))");
            slot.* += 1;
        },
        .list_fixed => |info| {
            try w.writeAll(".{ ");
            const elem_type = try arrayChildTypeAlloc(r.gpa, zig_type);
            defer r.gpa.free(elem_type);
            var i: u32 = 0;
            while (i < info.len) : (i += 1) {
                if (i != 0) try w.writeAll(", ");
                try emitLiftFlat(w, r, info.elem.*, slots, slot, elem_type);
            }
            try w.writeAll(" }");
        },
    }
}

fn hasImportedBorrow(r: *Resolver, ty: wit.TypeRef) bool {
    return switch (ty.kind) {
        .borrow => |name| r.importedResource(name) != null,
        .list, .map, .option => |inner| hasImportedBorrow(r, inner.*),
        .list_fixed => |info| hasImportedBorrow(r, info.elem.*),
        .result => |info| (if (info.ok) |p| hasImportedBorrow(r, p.*) else false) or
            (if (info.err) |p| hasImportedBorrow(r, p.*) else false),
        .tuple => |elems| for (elems) |e| {
            if (hasImportedBorrow(r, e)) break true;
        } else false,
        .named => |name| blk: {
            const scope = r.enterType(name) orelse break :blk false;
            defer scope.deinit();
            break :blk switch (scope.entry.td.body) {
                .record => |fields| for (fields) |f| {
                    if (hasImportedBorrow(r, f.ty)) break true;
                } else false,
                .variant => |cases| for (cases) |c| {
                    if (c.ty) |t| if (hasImportedBorrow(r, t)) break true;
                } else false,
                .alias => |a| hasImportedBorrow(r, a),
                else => false,
            };
        },
        else => false,
    };
}

/// The canonical ABI requires imported borrows to be dropped before task completion.
fn emitBorrowDrops(w: *std.Io.Writer, r: *Resolver, ty: wit.TypeRef, expr: []const u8) Error!void {
    if (!hasImportedBorrow(r, ty)) return;
    switch (ty.kind) {
        .borrow => |name| {
            const entry = r.importedResource(name).?;
            try w.writeAll("    _root.");
            try zigIdent(w, entry.iface_prefix);
            try w.writeAll(".resources.");
            try zigIdent(w, entry.td.name);
            try w.print(".drop({s});\n", .{expr});
        },
        .list, .map => |inner| try emitBorrowDropsLoop(w, r, inner.*, expr),
        .list_fixed => |info| try emitBorrowDropsLoop(w, r, info.elem.*, expr),
        .option => |inner| {
            var buf: [16]u8 = undefined;
            const capture = allocCapture(r, &buf);
            try w.print("    if ({s}) |{s}| {{\n", .{ expr, capture });
            try emitBorrowDrops(w, r, inner.*, capture);
            try w.writeAll("    }\n");
        },
        .result => |info| {
            try w.print("    switch ({s}) {{\n", .{expr});
            try emitBorrowDropsProng(w, r, "ok", if (info.ok) |p| p.* else null);
            try emitBorrowDropsProng(w, r, "err", if (info.err) |p| p.* else null);
            try w.writeAll("    }\n");
        },
        .tuple => |elems| for (elems, 0..) |e, i| {
            const field = try std.fmt.allocPrint(r.gpa, "{s}.@\"{d}\"", .{ expr, i });
            defer r.gpa.free(field);
            try emitBorrowDrops(w, r, e, field);
        },
        .named => |name| {
            const scope = r.enterType(name) orelse return Error.UnknownType;
            defer scope.deinit();
            switch (scope.entry.td.body) {
                .record => |fields| for (fields) |f| {
                    var field: std.Io.Writer.Allocating = .init(r.gpa);
                    defer field.deinit();
                    try field.writer.print("{s}.", .{expr});
                    try zigIdent(&field.writer, f.name);
                    try emitBorrowDrops(w, r, f.ty, field.writer.buffered());
                },
                .variant => |cases| {
                    try w.print("    switch ({s}) {{\n", .{expr});
                    for (cases) |c| try emitBorrowDropsProng(w, r, c.name, c.ty);
                    try w.writeAll("    }\n");
                },
                .alias => |a| try emitBorrowDrops(w, r, a, expr),
                else => unreachable,
            }
        },
        else => unreachable,
    }
}

fn emitBorrowDropsLoop(w: *std.Io.Writer, r: *Resolver, elem: wit.TypeRef, expr: []const u8) Error!void {
    var buf: [16]u8 = undefined;
    const capture = allocCapture(r, &buf);
    try w.print("    for ({s}) |{s}| {{\n", .{ expr, capture });
    try emitBorrowDrops(w, r, elem, capture);
    try w.writeAll("    }\n");
}

fn emitBorrowDropsProng(w: *std.Io.Writer, r: *Resolver, case_name: []const u8, payload: ?wit.TypeRef) Error!void {
    try w.writeAll("    .");
    try zigIdent(w, case_name);
    const t = payload orelse return w.writeAll(" => {},\n");
    if (!hasImportedBorrow(r, t)) return w.writeAll(" => {},\n");
    var buf: [16]u8 = undefined;
    const capture = allocCapture(r, &buf);
    try w.print(" => |{s}| {{\n", .{capture});
    try emitBorrowDrops(w, r, t, capture);
    try w.writeAll("    },\n");
}

fn emitParamBorrowDrops(w: *std.Io.Writer, r: *Resolver, params: []const wit.Param) Error!void {
    for (params) |p| {
        const name = try paramNameAlloc(r.gpa, p.name);
        defer r.gpa.free(name);
        try emitBorrowDrops(w, r, p.ty, name);
    }
}

/// Emit Zig code that, given a value `expr` of WIT type `ty`,
/// produces a single flat core value to be returned. Only valid when
/// the type has exactly one flat representation slot; delegates to
/// the slot-projection walk, which also handles single-flat records
/// and payload-less variants.
fn emitLowerDirect(w: *std.Io.Writer, r: *Resolver, ty: wit.TypeRef, expr: []const u8) Error!void {
    try emitFlatSlotExpr(w, r, ty, expr, 0);
}

// =====================================================================
// Function wrappers (exports and imports)
// =====================================================================

/// `name` preserves the WIT import name; `zig_name` avoids namespace collisions.
fn emitImportDecl(w: *std.Io.Writer, r: *Resolver, name: []const u8, zig_name: []const u8, f: wit.Func, opts: Options) Error!void {
    if (f.is_async) return emitImportDeclAsync(w, r, name, zig_name, f, opts);
    if (f.results.len > 1) return Error.Unsupported;
    const gpa = std.heap.page_allocator;
    const result_type = try functionReturnTypeAlloc(r.gpa, zig_name);
    defer r.gpa.free(result_type);
    var flat_params: std.ArrayList(CoreType) = .empty;
    defer flat_params.deinit(gpa);
    for (f.params) |p| try flattenType(&flat_params, gpa, r, p.ty);

    var flat_results: std.ArrayList(CoreType) = .empty;
    defer flat_results.deinit(gpa);
    if (f.results.len == 1) try flattenType(&flat_results, gpa, r, f.results[0].ty);
    const indirect_results = flat_results.items.len > 1;
    // Canonical ABI: when total flat-params exceed MAX_FLAT_PARAMS (16),
    // all parameters go through a single i32 pointer to a memory area
    // sized for the joint param layout.
    const indirect_params = flat_params.items.len > 16;

    // (1) raw extern.
    try w.writeAll("    const _import_");
    try zigIdentPart(w, name);
    try w.writeAll(" = @extern(*const fn (");
    if (indirect_params) {
        try w.writeAll("i32");
    } else {
        for (flat_params.items, 0..) |t, i| {
            if (i != 0) try w.writeAll(", ");
            try w.writeAll(t.zigName());
        }
    }
    if (indirect_results) {
        if (indirect_params or flat_params.items.len != 0) try w.writeAll(", ");
        try w.writeAll("i32");
    }
    try w.writeAll(") callconv(.c) ");
    if (indirect_results or flat_results.items.len == 0) {
        try w.writeAll("void");
    } else {
        try w.writeAll(flat_results.items[0].zigName());
    }
    try w.print(", .{{ .name = \"{s}\", .library_name = \"{s}\" }});\n", .{ name, opts.import_module });

    try emitDocs(w, f.docs, "    ");
    try w.writeAll("    pub fn ");
    try zigIdent(w, zig_name);
    try w.writeAll("(");
    for (f.params, 0..) |p, i| {
        if (i != 0) try w.writeAll(", ");
        try emitParamName(w, p.name);
        try w.writeAll(": ");
        try emitTypeRef(w, r, p.ty);
    }
    try w.writeAll(") ");
    if (f.results.len == 0) {
        try w.writeAll("void");
    } else {
        try emitTypeRef(w, r, f.results[0].ty);
    }
    try w.writeAll(" {\n");
    if (indirect_results) {
        const l = try layoutOf(r, f.results[0].ty);
        try w.print("        var _retarea: [{d}]u8 align({d}) = undefined;\n", .{ l.size, l.@"align" });
    }
    var arg_idx: usize = 0;
    if (indirect_params) {
        // Joint param layout (records-style: walk params with running
        // offset and max alignment).
        const l = try jointLayout(r, f.params);
        try w.print("        var _argsarea: [{d}]u8 align({d}) = undefined;\n", .{ l.size, l.@"align" });
        try w.writeAll("        const _args_base: usize = @intFromPtr(&_argsarea);\n");
        var offset: u32 = 0;
        for (f.params) |p| {
            const pl = try layoutOf(r, p.ty);
            offset = alignTo(offset, pl.@"align");
            const expr_buf = try paramNameAlloc(gpa, p.name);
            defer gpa.free(expr_buf);
            try emitStoreMem(w, r, p.ty, expr_buf, "_args_base", offset);
            offset += pl.size;
        }
        try w.writeAll("        const _p0: i32 = @bitCast(@as(u32, @intCast(_args_base)));\n");
        arg_idx = 1;
    } else for (f.params) |p| {
        const expr_buf = try paramNameAlloc(gpa, p.name);
        defer gpa.free(expr_buf);
        try emitLowerImportSlots(w, r, p.ty, expr_buf, &arg_idx);
    }
    try w.writeAll("        ");
    if (!indirect_results and flat_results.items.len == 1) try w.writeAll("const _f0 = ");
    try w.writeAll("_import_");
    try zigIdentPart(w, name);
    try w.writeAll(".*(");
    var k: usize = 0;
    while (k < arg_idx) : (k += 1) {
        if (k != 0) try w.writeAll(", ");
        try w.print("_p{d}", .{k});
    }
    if (indirect_results) {
        if (arg_idx != 0) try w.writeAll(", ");
        try w.writeAll("@bitCast(@as(u32, @intCast(@intFromPtr(&_retarea))))");
    }
    try w.writeAll(");\n");
    if (f.results.len == 1 and !indirect_results) {
        // Direct result: the single flat return value (or none for
        // zero-flat types like an empty record) lifts through the
        // standard flat walk, aliased as slot p0.
        var slot: usize = 0;
        try w.writeAll("        return ");
        try emitLiftFlat(w, r, f.results[0].ty, flat_results.items, &slot, result_type);
        try w.writeAll(";\n");
    } else if (indirect_results) {
        try w.writeAll("        const _base: usize = @intFromPtr(&_retarea);\n");
        try w.writeAll("        return ");
        try emitLoadMem(w, r, f.results[0].ty, "_base", 0, result_type);
        try w.writeAll(";\n");
    }
    try w.writeAll("    }\n");

    // Per-function stream/future intrinsics. WASI 0.3 makes heavy use
    // of *sync* functions that traffic in stream/future handles
    // (`read-via-stream: func() -> tuple<stream<u8>, future<…>>`), so
    // these are not an async-only concern.
    const namespace = try intrinsicsNameAlloc(r.gpa, name);
    defer r.gpa.free(namespace);
    try emitFuncStreamFutureIntrinsics(w, r, opts.import_module, name, namespace, f);
}

/// Emit an async-lowered import. The host function is called via the
/// `[async-lower]<func>` symbol; the return is a packed `i32` whose low
/// 4 bits are the `Status` (STARTING / STARTED / RETURNED / *_CANCELLED)
/// and high 28 bits are the subtask handle (or 0 if Status == RETURNED).
///
/// For now we synthesise a "blocking" wrapper: it issues the async-lower
/// call, then drives the result to completion via the root async
/// `[waitable-set-{new,wait}]` / `[subtask-drop]` builtins. This keeps
/// the user-facing Zig surface synchronous (same shape as the sync
/// path), which is the right default for a guest that doesn't itself
/// run a task scheduler. Real coroutine drive can be layered on later.
fn emitImportDeclAsync(w: *std.Io.Writer, r: *Resolver, name: []const u8, zig_name: []const u8, f: wit.Func, opts: Options) Error!void {
    if (f.results.len > 1) return Error.Unsupported;
    const gpa = std.heap.page_allocator;
    const result_type = try functionReturnTypeAlloc(r.gpa, zig_name);
    defer r.gpa.free(result_type);
    var flat_params: std.ArrayList(CoreType) = .empty;
    defer flat_params.deinit(gpa);
    for (f.params) |p| try flattenType(&flat_params, gpa, r, p.ty);

    const indirect_params = flat_params.items.len > 4; // MAX_FLAT_ASYNC_PARAMS
    const has_result = f.results.len != 0;

    // Raw extern. Always returns i32 (the packed Status | subtask).
    try w.writeAll("    const _import_");
    try zigIdentPart(w, name);
    try w.writeAll(" = @extern(*const fn (");
    var sep = false;
    if (indirect_params) {
        try w.writeAll("i32");
        sep = true;
    } else for (flat_params.items) |t| {
        if (sep) try w.writeAll(", ");
        try w.writeAll(t.zigName());
        sep = true;
    }
    if (has_result) {
        if (sep) try w.writeAll(", ");
        try w.writeAll("i32");
        sep = true;
    }
    try w.print(") callconv(.c) i32, .{{ .name = \"[async-lower]{s}\", .library_name = \"{s}\" }});\n", .{ name, opts.import_module });

    try emitDocs(w, f.docs, "    ");
    try w.writeAll("    pub fn ");
    try zigIdent(w, zig_name);
    try w.writeAll("(");
    for (f.params, 0..) |p, i| {
        if (i != 0) try w.writeAll(", ");
        try emitParamName(w, p.name);
        try w.writeAll(": ");
        try emitTypeRef(w, r, p.ty);
    }
    try w.writeAll(") ");
    if (f.results.len == 0) {
        try w.writeAll("void");
    } else {
        try emitTypeRef(w, r, f.results[0].ty);
    }
    try w.writeAll(" {\n");

    // Result area allocation (when the function has a result the
    // async-lower convention requires a pointer-out param even for
    // single-flat results).
    if (has_result) {
        const l = try layoutOf(r, f.results[0].ty);
        try w.print("        var _retarea: [{d}]u8 align({d}) = undefined;\n", .{ l.size, l.@"align" });
    }

    var arg_idx: usize = 0;
    if (indirect_params) {
        const l = try jointLayout(r, f.params);
        try w.print("        var _argsarea: [{d}]u8 align({d}) = undefined;\n", .{ l.size, l.@"align" });
        try w.writeAll("        const _args_base: usize = @intFromPtr(&_argsarea);\n");
        var offset: u32 = 0;
        for (f.params) |p| {
            const pl = try layoutOf(r, p.ty);
            offset = alignTo(offset, pl.@"align");
            const expr_buf = try paramNameAlloc(gpa, p.name);
            defer gpa.free(expr_buf);
            try emitStoreMem(w, r, p.ty, expr_buf, "_args_base", offset);
            offset += pl.size;
        }
        try w.writeAll("        const _p0: i32 = @bitCast(@as(u32, @intCast(_args_base)));\n");
        arg_idx = 1;
    } else for (f.params) |p| {
        const expr_buf = try paramNameAlloc(gpa, p.name);
        defer gpa.free(expr_buf);
        try emitLowerImportSlots(w, r, p.ty, expr_buf, &arg_idx);
    }

    try w.writeAll("        const _packed = _import_");
    try zigIdentPart(w, name);
    try w.writeAll(".*(");
    var k: usize = 0;
    while (k < arg_idx) : (k += 1) {
        if (k != 0) try w.writeAll(", ");
        try w.print("_p{d}", .{k});
    }
    if (has_result) {
        if (arg_idx != 0) try w.writeAll(", ");
        try w.writeAll("@bitCast(@as(u32, @intCast(@intFromPtr(&_retarea))))");
    }
    try w.writeAll(");\n");

    // Drive the async call to completion. The status code is in the
    // low 4 bits, the subtask handle (when non-zero) in the high 28.
    // If STATUS_RETURNED right away, the result is already in
    // `_retarea` and there's nothing to wait for — fast path. The
    // slow path allocates a fresh waitable-set, attaches the
    // subtask, and blocks until any terminal status is delivered
    // (RETURNED / START_CANCELLED / RETURN_CANCELLED). Subtask-drop
    // implicitly unjoins from the set, so the `defer _set.deinit()`
    // is safe.
    try w.writeAll("        const _result = _abi.SubtaskResult.unpack(@bitCast(_packed));\n");
    try w.writeAll("        if (_result.status != .returned) {\n");
    try w.writeAll("            const _set = _abi.WaitableSet.init();\n");
    try w.writeAll("            defer _set.deinit();\n");
    try w.writeAll("            _set.join(_result.subtask);\n");
    try w.writeAll("            while (true) {\n");
    try w.writeAll("                const _ev = _set.wait();\n");
    try w.writeAll("                if (_ev.code == .subtask and _ev.p1 == _result.subtask) {\n");
    try w.writeAll("                    const _st: _abi.Status = @enumFromInt(_ev.p2);\n");
    // Cancellation paths: don't panic — leave `_retarea` undefined
    // and let the caller see the natural junk value. The host
    // cancelled us; a clean termination is the best we can do here
    // without an error-shaped return type.
    try w.writeAll("                    if (_st == .returned or _st == .start_cancelled or _st == .return_cancelled) break;\n");
    try w.writeAll("                }\n");
    try w.writeAll("            }\n");
    try w.writeAll("            _abi.root_async.@\"[subtask-drop]\"(_result.subtask);\n");
    try w.writeAll("        }\n");

    if (has_result) {
        try w.writeAll("        const _base: usize = @intFromPtr(&_retarea);\n");
        try w.writeAll("        return ");
        try emitLoadMem(w, r, f.results[0].ty, "_base", 0, result_type);
        try w.writeAll(";\n");
    }
    try w.writeAll("    }\n");

    // Per-function stream/future intrinsics for this async import.
    // The module for these is the same as the function's import
    // module (no `[export]` prefix — that's only for exports).
    // emitFuncStreamFutureIntrinsics writes a `pub const … = struct
    // {…};` — for an import wrapper we're already inside the iface
    // struct, so the same emit works (the namespace becomes a nested
    // `pub const intrinsics_<name> = struct {…};`).
    const namespace = try intrinsicsNameAlloc(r.gpa, name);
    defer r.gpa.free(namespace);
    try emitFuncStreamFutureIntrinsics(w, r, opts.import_module, name, namespace, f);
}

fn emitCabiExport(w: *std.Io.Writer, r: *Resolver, name: []const u8, dispatch: []const u8, f: wit.Func) Error!void {
    if (f.is_async) return emitCabiExportAsync(w, r, name, dispatch, f);
    if (f.results.len > 1) return Error.Unsupported;

    const gpa = std.heap.page_allocator;
    var flat_params: std.ArrayList(CoreType) = .empty;
    defer flat_params.deinit(gpa);
    for (f.params) |p| try flattenType(&flat_params, gpa, r, p.ty);

    var flat_results: std.ArrayList(CoreType) = .empty;
    defer flat_results.deinit(gpa);
    if (f.results.len == 1) try flattenType(&flat_results, gpa, r, f.results[0].ty);

    const indirect_params = flat_params.items.len > 16;
    const indirect_results = flat_results.items.len > 1;

    try w.writeAll("export fn ");
    try zigExportIdent(w, name);
    try w.writeAll("(");
    if (indirect_params) {
        try w.writeAll("_args_ptr: i32");
    } else {
        for (flat_params.items, 0..) |t, i| {
            if (i != 0) try w.writeAll(", ");
            try w.print("_f{d}: {s}", .{ i, t.zigName() });
        }
    }
    try w.writeAll(") ");
    if (indirect_results) {
        try w.writeAll("i32");
    } else if (flat_results.items.len == 0) {
        try w.writeAll("void");
    } else {
        try w.writeAll(flat_results.items[0].zigName());
    }
    try w.writeAll(" {\n");
    try w.writeAll("    _realloc_state.enterTask();\n");

    try emitLiftedParams(w, r, dispatch, f, indirect_params, flat_params.items);

    if (f.results.len == 0) {
        try w.writeAll("    _exports.");
    } else {
        try w.writeAll("    const _result = _exports.");
    }
    try emitDispatchPath(w, dispatch);
    try w.writeAll("(");
    for (f.params, 0..) |p, i| {
        if (i != 0) try w.writeAll(", ");
        try emitParamName(w, p.name);
    }
    try w.writeAll(");\n");
    try emitParamBorrowDrops(w, r, f.params);

    if (f.results.len == 0) {
        // nothing
    } else if (flat_results.items.len == 0) {
        // Zero-flat result (e.g. an empty record): nothing to lower.
        try w.writeAll("    _ = _result;\n");
    } else if (!indirect_results) {
        try w.writeAll("    return ");
        try emitLowerDirect(w, r, f.results[0].ty, "_result");
        try w.writeAll(";\n");
    } else {
        const ret_buf_name = try retareaNameAlloc(gpa, name);
        defer gpa.free(ret_buf_name);
        try emitStoreMem(w, r, f.results[0].ty, "_result", ret_buf_name, 0);
        try w.writeAll("    return @bitCast(@as(u32, @intCast(");
        try w.writeAll(ret_buf_name);
        try w.writeAll(")));\n");
    }

    try w.writeAll("}\n\n");

    try emitRetareaAndPostReturn(w, r, name, f.results, indirect_results, flat_results.items);
}

/// Emit an async-lifted export. The core-module surface is:
///
///   export "[async-lift]<name>" : flat_params -> i32 (CallbackCode)
///   export "[callback][async-lift]<name>" : (i32, i32, i32) -> i32
///   import "[export]<iface>"."[task-return]<func>" : flat_results -> ()
///
/// The user-side implementation lives at `exports.<dispatch>` and takes
/// one of two shapes, picked here at comptime.
///
///   - A plain `pub fn fname(args) Result`. The generated `[async-lift]`
///     calls it, lowers the value through `[task-return]`, and exits in
///     one step.
///   - A struct with `State`, `start` and `step`. `[async-lift]` runs
///     `start` and `[callback]` runs `step`. The returned `abi.Step`
///     picks the next CallbackCode, and the user calls the generated
///     `taskReturn` thunk at the right point in the machine.
fn emitCabiExportAsync(w: *std.Io.Writer, r: *Resolver, name: []const u8, dispatch: []const u8, f: wit.Func) Error!void {
    if (f.results.len > 1) return Error.Unsupported;
    const gpa = std.heap.page_allocator;
    var flat_params: std.ArrayList(CoreType) = .empty;
    defer flat_params.deinit(gpa);
    for (f.params) |p| try flattenType(&flat_params, gpa, r, p.ty);

    var flat_results: std.ArrayList(CoreType) = .empty;
    defer flat_results.deinit(gpa);
    if (f.results.len == 1) try flattenType(&flat_results, gpa, r, f.results[0].ty);

    // Async exports still cap params at MAX_FLAT_PARAMS=16 on the lift
    // side (the MAX_FLAT_ASYNC_PARAMS=4 cap only applies to async-lower
    // imports — see Concurrency.md flatten_functype).
    const indirect_params = flat_params.items.len > 16;
    // task.return lowers the result like *parameters* of a call
    // (flatten_functype(result as params, [])), so the direct form
    // carries up to MAX_FLAT_PARAMS=16 flat values and only spills to
    // a single retarea pointer beyond that.
    const indirect_results = flat_results.items.len > 16;

    // task.return import. Module = "[export]<iface-prefix-from-name>" or
    // "[export]$root" if name has no `#`.
    const hash_idx = std.mem.indexOfScalar(u8, name, '#');
    const tr_module = if (hash_idx) |i|
        try std.fmt.allocPrint(gpa, "[export]{s}", .{name[0..i]})
    else
        try gpa.dupe(u8, "[export]$root");
    defer gpa.free(tr_module);
    const tr_func = if (hash_idx) |i| name[i + 1 ..] else name;

    // Declared via `@extern(...)` pointer form so the Zig identifier
    // is unique (sanitized full export name) while the link-name
    // remains the spec-required `[task-return]<bare-func>`. Without
    // this, two async exports sharing a bare WIT name across
    // different interfaces would collide at Zig file scope on the
    // identifier `@"[task-return]<func>"`.
    var tr_ident_buf: std.Io.Writer.Allocating = .init(gpa);
    defer tr_ident_buf.deinit();
    try tr_ident_buf.writer.writeAll("_task_return_");
    try zigSanitizeIdent(&tr_ident_buf.writer, name);
    const tr_ident = try r.names.claim(tr_ident_buf.writer.buffered());
    try w.print("const {s} = @extern(*const fn (", .{tr_ident});
    if (indirect_results) {
        try w.writeAll("i32");
    } else {
        for (flat_results.items, 0..) |t, i| {
            if (i != 0) try w.writeAll(", ");
            try w.writeAll(t.zigName());
        }
    }
    try w.print(") callconv(.c) void, .{{ .name = \"[task-return]{s}\", .library_name = \"{s}\" }});\n\n", .{ tr_func, tr_module });

    // Typed `taskReturn` thunk handed to the state-machine `start`
    // / `step` functions. The user calls it inline to invoke
    // `[task-return]<fn>` with a properly lowered result. Emitted as
    // a free file-scope function so the user can take its address
    // (`&_task_return_helper_<sanitized>`) when their state-machine
    // signature uses `*const fn(R) void` instead of `anytype`.
    var tr_helper_buf: std.Io.Writer.Allocating = .init(gpa);
    defer tr_helper_buf.deinit();
    try tr_helper_buf.writer.writeAll("_task_return_helper_");
    try zigSanitizeIdent(&tr_helper_buf.writer, name);
    const tr_helper = try r.names.claim(tr_helper_buf.writer.buffered());

    try w.print("fn {s}(", .{tr_helper});
    if (f.results.len == 1) {
        try w.writeAll("_value: ");
        if (needsAlias(f.results[0].ty.kind)) {
            try emitAliasName(w, r, dispatch, .result);
        } else {
            try emitTypeRef(w, r, f.results[0].ty);
        }
    }
    try w.writeAll(") void {\n");
    if (f.results.len == 0) {
        try w.print("    {s}.*();\n", .{tr_ident});
    } else {
        try emitTaskReturnLowering(w, r, gpa, f, name, tr_ident, "_value", indirect_results);
    }
    try w.writeAll("}\n\n");

    // Main async-lift export: flat_params -> i32 (CallbackCode).
    try w.writeAll("export fn ");
    try zigExportAsyncLiftIdent(w, name);
    try w.writeAll("(");
    if (indirect_params) {
        try w.writeAll("_args_ptr: i32");
    } else {
        for (flat_params.items, 0..) |t, i| {
            if (i != 0) try w.writeAll(", ");
            try w.print("_f{d}: {s}", .{ i, t.zigName() });
        }
    }
    try w.writeAll(") i32 {\n");
    try w.writeAll("    _realloc_state.enterTask();\n");

    try emitLiftedParams(w, r, dispatch, f, indirect_params, flat_params.items);

    // Two-way dispatch on the user's export. If they wrote a plain
    // `pub fn fname(args) Result` we take the eager path: invoke,
    // task.return, and let `async_cleanup.lift_outcome()` decide the
    // CallbackCode. If they wrote `pub const fname = struct { State,
    // start, step }` we take the typed state-machine path: alloc a
    // slot, call `.start(state, taskReturn, args)`, dispatch the
    // returned `abi.Step` to either EXIT, YIELD, or WAIT(set). The
    // matching `[callback]` mirrors the dispatch — see below. Both
    // branches compile because the dead branch is pruned by Zig at
    // analysis time (comptime-known condition).
    try w.writeAll("    if (comptime @typeInfo(@TypeOf(_exports.");
    try emitDispatchPath(w, dispatch);
    try w.writeAll(")) == .type) {\n");
    try w.writeAll("        const _Sm = _exports.");
    try emitDispatchPath(w, dispatch);
    try w.writeAll(";\n");
    try w.writeAll("        const _Slots = _abi.StateSlots(_Sm.State);\n");
    try w.writeAll("        const _state = _Slots.alloc();\n");
    try w.print("        const _step = _Sm.start(_state, &{s}", .{tr_helper});
    for (f.params) |p| {
        try w.writeAll(", ");
        try emitParamName(w, p.name);
    }
    try w.writeAll(");\n");
    try emitStepDispatch(w);
    try w.writeAll("    } else {\n");

    if (f.results.len == 0) {
        try w.writeAll("        _exports.");
        try emitDispatchPath(w, dispatch);
        try w.writeAll("(");
        for (f.params, 0..) |p, i| {
            if (i != 0) try w.writeAll(", ");
            try emitParamName(w, p.name);
        }
        try w.writeAll(");\n");
        try emitParamBorrowDrops(w, r, f.params);
        try w.print("        {s}.*();\n", .{tr_ident});
    } else {
        try w.writeAll("        const _result = _exports.");
        try emitDispatchPath(w, dispatch);
        try w.writeAll("(");
        for (f.params, 0..) |p, i| {
            if (i != 0) try w.writeAll(", ");
            try emitParamName(w, p.name);
        }
        try w.writeAll(");\n");
        try emitParamBorrowDrops(w, r, f.params);
        try emitTaskReturnLowering(w, r, gpa, f, name, tr_ident, "_result", indirect_results);
    }

    try emitCleanupOutcomeEpilogue(w);
    try w.writeAll("    }\n}\n\n");

    if (indirect_results) {
        const l = try layoutOf(r, f.results[0].ty);
        try w.writeAll("var ");
        try emitRetareaIdent(w, name);
        try w.print(": [{d}]u8 align({d}) = undefined;\n\n", .{ l.size, l.@"align" });
    }

    // Callback. Mirrors the two-way dispatch in `[async-lift]`. In
    // the state-machine path we recover the same state pointer from
    // the task-local context slot, hand it to `Sm.step` along with
    // the event triple, and dispatch the returned `abi.Step(R)`. In
    // the eager / `async_cleanup` path we run any scheduled cleanup;
    // if that cleanup itself called `schedule(...)` to chain another
    // step, `lift_outcome()` picks the new code, otherwise EXIT.
    try w.writeAll("export fn ");
    try zigExportAsyncCallbackIdent(w, name);
    try w.writeAll("(_event0: i32, _event1: i32, _event2: i32) i32 {\n");
    try w.writeAll("    if (comptime @typeInfo(@TypeOf(_exports.");
    try emitDispatchPath(w, dispatch);
    try w.writeAll(")) == .type) {\n");
    try w.writeAll("        const _Sm = _exports.");
    try emitDispatchPath(w, dispatch);
    try w.writeAll(";\n");
    try w.writeAll("        const _Slots = _abi.StateSlots(_Sm.State);\n");
    try w.writeAll("        const _state = _Slots.current();\n");
    try w.writeAll("        const _step = _Sm.step(_state, @as(_abi.Event, @enumFromInt(@as(u32, @bitCast(_event0)))), @as(u32, @bitCast(_event1)), @as(u32, @bitCast(_event2)));\n");
    try emitStepDispatch(w);
    try w.writeAll("    } else {\n");
    try w.writeAll("        _ = .{ _event0, _event1, _event2 };\n");
    try w.writeAll("        _ = _abi.async_cleanup.run();\n");
    try emitCleanupOutcomeEpilogue(w);
    try w.writeAll("    }\n}\n\n");

    // Per-function stream/future intrinsics live in `[export]<iface>`.
    // Their link_name suffix uses the bare WIT function name, not the
    // <iface>#<func> form.
    const namespace = try intrinsicsNameAlloc(r.gpa, name);
    defer r.gpa.free(namespace);
    try emitFuncStreamFutureIntrinsics(w, r, tr_module, tr_func, try r.names.claim(namespace), f);
}

/// Emit the tail that closes the eager branch of both `[async-lift]`
/// and `[callback]`: return the CallbackCode chosen by
/// `async_cleanup` (EXIT when nothing is scheduled, YIELD/WAIT to
/// re-enter the callback otherwise). The task only counts as done —
/// and may only release its share of the realloc arena — once it
/// actually EXITs; wit-component rejects post-return clauses on
/// async exports, so the inline exitTask stands in for the sync
/// cabi_post hook.
fn emitCleanupOutcomeEpilogue(w: *std.Io.Writer) Error!void {
    try w.writeAll("        const _outcome = _abi.async_cleanup.lift_outcome();\n");
    try w.writeAll("        if (_outcome == 0) _realloc_state.exitTask();\n");
    try w.writeAll("        return _outcome;\n");
}

/// Emit the `switch (_step) { .exit => …, .yield => …, .wait => … }`
/// block that closes both the `[async-lift]` and the `[callback]`
/// state-machine branch. `.exit` retires the task's share of the
/// realloc arena, frees the state slot, and returns EXIT (0).
/// `.yield` returns YIELD (1). `.wait` packs the waitable-set handle
/// into WAIT(set) — 2 | (set << 4). `task.return` is decoupled from
/// the variant: the user has already called the typed `taskReturn`
/// thunk from inside start/step at the appropriate moment.
fn emitStepDispatch(w: *std.Io.Writer) Error!void {
    try w.writeAll("        switch (_step) {\n");
    try w.writeAll("            .exit => {\n");
    try w.writeAll("                _realloc_state.exitTask();\n");
    try w.writeAll("                _Slots.free();\n");
    try w.writeAll("                return 0;\n");
    try w.writeAll("            },\n");
    try w.writeAll("            .yield => return 1,\n");
    try w.writeAll("            .wait => |_set| return @as(i32, @bitCast(@as(u32, 2) | (_set << 4))),\n");
    try w.writeAll("        }\n");
}

/// Emit `<tr_ident>.*(<lowering of result_var>)`. Handles the three
/// task.return-side cases:
///   - no results            → `_task_return.*();`
///   - single direct result  → `_task_return.*(<lowered _result>);`
///   - indirect results      → stores fields into the retarea buffer
///                              and calls `_task_return.*(@bitCast(@as(u32, @intCast(retarea))));`
fn emitTaskReturnLowering(
    w: *std.Io.Writer,
    r: *Resolver,
    gpa: Allocator,
    f: wit.Func,
    name: []const u8,
    tr_ident: []const u8,
    result_var: []const u8,
    indirect_results: bool,
) Error!void {
    if (f.results.len == 0) {
        try w.print("    {s}.*();\n", .{tr_ident});
        return;
    }
    if (f.results.len > 1) return Error.Unsupported;
    const ty = f.results[0].ty;
    if (!indirect_results) {
        var flat_count: std.ArrayList(CoreType) = .empty;
        defer flat_count.deinit(gpa);
        try flattenType(&flat_count, gpa, r, ty);
        if (flat_count.items.len == 1) {
            try w.print("    {s}.*(", .{tr_ident});
            try emitLowerDirect(w, r, ty, result_var);
            try w.writeAll(");\n");
            return;
        }
        var slot: usize = 0;
        try emitLowerImportSlots(w, r, ty, result_var, &slot);
        try w.print("    {s}.*(", .{tr_ident});
        for (0..slot) |i| {
            if (i != 0) try w.writeAll(", ");
            try w.print("_p{d}", .{i});
        }
        try w.writeAll(");\n");
        return;
    }
    const ret_buf_name = try retareaNameAlloc(gpa, name);
    defer gpa.free(ret_buf_name);
    try emitStoreMem(w, r, ty, result_var, ret_buf_name, 0);
    try w.print("    {s}.*(@bitCast(@as(u32, @intCast(", .{tr_ident});
    try w.writeAll(ret_buf_name);
    try w.writeAll("))));\n");
}

fn zigExportAsyncLiftIdent(w: *std.Io.Writer, name: []const u8) Error!void {
    try w.print("@\"[async-lift]{s}\"", .{name});
}

fn zigExportAsyncCallbackIdent(w: *std.Io.Writer, name: []const u8) Error!void {
    try w.print("@\"[callback][async-lift]{s}\"", .{name});
}

/// One occurrence of `stream<T>` or `future<T>` in a function's signature.
const PayloadOccurrence = struct {
    kind: enum { stream, future },
    payload: ?wit.TypeRef, // null for stream<>/future<> (no-payload)
    index: u32, // monotonic order across params + results
    type_scope: []const u8,
};

/// Collect every `stream<T>` / `future<T>` in `func` with a stable
/// index. The walk follows spec order: params then results, and each
/// payload before the handle that encloses it. The indices match
/// `Resolve::find_futures_and_streams`, so they agree with the
/// `[stream-new-<i>]<func>` names wit-component looks up.
fn findStreamFutureOccurrences(gpa: Allocator, r: *Resolver, f: wit.Func) Allocator.Error!std.ArrayList(PayloadOccurrence) {
    var out: std.ArrayList(PayloadOccurrence) = .empty;
    errdefer out.deinit(gpa);
    var counter: u32 = 0;
    var visited: std.ArrayList(Resolver.Entry) = .empty;
    defer visited.deinit(gpa);
    for (f.params) |p| try collectStreamFuture(gpa, r, &out, p.ty, &counter, &visited);
    for (f.results) |p| try collectStreamFuture(gpa, r, &out, p.ty, &counter, &visited);
    return out;
}

fn collectStreamFuture(gpa: Allocator, r: *Resolver, out: *std.ArrayList(PayloadOccurrence), ty: wit.TypeRef, counter: *u32, visited: *std.ArrayList(Resolver.Entry)) Allocator.Error!void {
    switch (ty.kind) {
        .stream => |maybe_payload| {
            if (maybe_payload) |p| try collectStreamFuture(gpa, r, out, p.*, counter, visited);
            try out.append(gpa, .{
                .kind = .stream,
                .payload = if (maybe_payload) |p| p.* else null,
                .index = counter.*,
                .type_scope = r.type_scope,
            });
            counter.* += 1;
        },
        .future => |maybe_payload| {
            if (maybe_payload) |p| try collectStreamFuture(gpa, r, out, p.*, counter, visited);
            try out.append(gpa, .{
                .kind = .future,
                .payload = if (maybe_payload) |p| p.* else null,
                .index = counter.*,
                .type_scope = r.type_scope,
            });
            counter.* += 1;
        },
        .list, .map => |inner| try collectStreamFuture(gpa, r, out, inner.*, counter, visited),
        .list_fixed => |info| try collectStreamFuture(gpa, r, out, info.elem.*, counter, visited),
        .option => |inner| try collectStreamFuture(gpa, r, out, inner.*, counter, visited),
        .result => |info| {
            if (info.ok) |o| try collectStreamFuture(gpa, r, out, o.*, counter, visited);
            if (info.err) |e| try collectStreamFuture(gpa, r, out, e.*, counter, visited);
        },
        .tuple => |elems| for (elems) |e| try collectStreamFuture(gpa, r, out, e, counter, visited),
        .named => |name| {
            const scope = r.enterType(name) orelse return;
            defer scope.deinit();
            const entry = scope.entry;
            for (visited.items) |seen| {
                if (std.mem.eql(u8, seen.iface_prefix, entry.iface_prefix) and
                    std.mem.eql(u8, seen.td.name, entry.td.name)) return;
            }
            try visited.append(gpa, entry);
            // Only break recursive cycles. Reusing a named type in a
            // later parameter/result contributes another occurrence.
            defer _ = visited.pop();
            const td = entry.td;
            switch (td.body) {
                .record => |fields| for (fields) |fld| try collectStreamFuture(gpa, r, out, fld.ty, counter, visited),
                .variant => |cases| for (cases) |c| if (c.ty) |t| try collectStreamFuture(gpa, r, out, t, counter, visited),
                .alias => |a| try collectStreamFuture(gpa, r, out, a, counter, visited),
                else => {},
            }
        },
        else => {},
    }
}

/// Sanitize a WIT function name into a Zig identifier suffix used in
/// generated namespace names. Dashes become underscores; `[`, `]`,
/// `.`, etc. become underscores.
fn zigSanitizeIdent(w: *std.Io.Writer, s: []const u8) Error!void {
    for (s) |c| switch (c) {
        '-', '.', ':', '/', '@', '#', '[', ']' => try w.writeByte('_'),
        else => try w.writeByte(c),
    };
}

/// Whether a stream/future payload's generated Zig representation is
/// bit-identical to its canonical-ABI element layout. Only then can the
/// typed `read`/`write` intrinsic wrappers pass `&T` straight to the
/// canon built-in; everything else (strings, lists, records, variants
/// with payloads — Zig's automatic struct layout is unspecified) has to
/// go through `readRaw`/`writeRaw` + `lift`/`lower`.
fn isScalarPayload(r: *Resolver, maybe_p: ?wit.TypeRef) bool {
    const p = maybe_p orelse return true;
    return switch (p.kind) {
        .bool, .u8, .u16, .u32, .u64, .s8, .s16, .s32, .s64, .f32, .f64, .char => true,
        .own, .borrow, .stream, .future, .error_context => true,
        .named => |name| {
            const scope = r.enterType(name) orelse return false;
            defer scope.deinit();
            const td = scope.entry.td;
            return switch (td.body) {
                .@"enum", .flags => true,
                .alias => |a| isScalarPayload(r, a),
                else => false,
            };
        },
        else => false,
    };
}

/// Emit per-function stream/future canonical-ABI intrinsics for an
/// async function. Each occurrence at index `i` of payload type `T`
/// produces a Zig namespace exposing typed Zig wrappers around the
/// canonical `[stream-new-<i>]<fn>` / `[stream-read-<i>]<fn>` etc.
/// externs, with the correct host-import module (`<iface>` for an
/// imported function, `[export]<iface>` for an exported function).
fn emitFuncStreamFutureIntrinsics(
    w: *std.Io.Writer,
    r: *Resolver,
    /// The "module name" wit-component uses for the canon imports
    /// associated with this function. For an exported function, this
    /// is `[export]<iface>` (or `[export]$root`); for an imported
    /// function it's `<iface>` (or `$root`).
    module: []const u8,
    /// The WIT function name (NOT the qualified `<iface>#<fn>` form
    /// — wit-component's intrinsic name uses the bare WIT function
    /// name as the suffix on each link_name).
    wit_func_name: []const u8,
    /// Name of the `intrinsics_*` struct, unique in its scope.
    namespace: []const u8,
    f: wit.Func,
) Error!void {
    var occ = try findStreamFutureOccurrences(r.gpa, r, f);
    defer occ.deinit(r.gpa);
    if (occ.items.len == 0) return;

    try w.print("pub const {s} = struct {{\n", .{namespace});
    for (occ.items) |o| try emitOnePayloadIntrinsicSet(w, r, module, wit_func_name, o);
    try w.writeAll("};\n\n");
}

fn intrinsicsNameAlloc(allocator: Allocator, base: []const u8) Error![]u8 {
    var name: std.Io.Writer.Allocating = .init(allocator);
    errdefer name.deinit();
    try name.writer.writeAll("intrinsics_");
    try zigSanitizeIdent(&name.writer, base);
    return name.toOwnedSlice();
}

fn emitOnePayloadIntrinsicSet(w: *std.Io.Writer, r: *Resolver, module: []const u8, wit_func_name: []const u8, o: PayloadOccurrence) Error!void {
    const saved_scope = r.type_scope;
    r.type_scope = o.type_scope;
    defer r.type_scope = saved_scope;
    const verb = switch (o.kind) {
        .stream => "stream",
        .future => "future",
    };
    try w.print("    pub const {s}{d} = struct {{\n", .{ verb, o.index });

    // Payload Zig type alias.
    try w.writeAll("        pub const T = ");
    if (o.payload) |p| {
        try emitTypeRef(w, r, p);
    } else {
        try w.writeAll("void");
    }
    try w.writeAll(";\n\n");

    // [<verb>-new-<i>]<func> : () -> i64    (lo=readable, hi=writable)
    try w.print("        extern \"{s}\" fn @\"[{s}-new-{d}]{s}\"() callconv(.c) i64;\n", .{ module, verb, o.index, wit_func_name });
    // [<verb>-read-<i>]<func> (blocking)
    if (o.kind == .stream) {
        try w.print("        extern \"{s}\" fn @\"[{s}-read-{d}]{s}\"(handle: u32, ptr: u32, n: u32) callconv(.c) u32;\n", .{ module, verb, o.index, wit_func_name });
        try w.print("        extern \"{s}\" fn @\"[{s}-write-{d}]{s}\"(handle: u32, ptr: u32, n: u32) callconv(.c) u32;\n", .{ module, verb, o.index, wit_func_name });
        try w.print("        extern \"{s}\" fn @\"[async-lower][{s}-read-{d}]{s}\"(handle: u32, ptr: u32, n: u32) callconv(.c) u32;\n", .{ module, verb, o.index, wit_func_name });
        try w.print("        extern \"{s}\" fn @\"[async-lower][{s}-write-{d}]{s}\"(handle: u32, ptr: u32, n: u32) callconv(.c) u32;\n", .{ module, verb, o.index, wit_func_name });
    } else {
        try w.print("        extern \"{s}\" fn @\"[{s}-read-{d}]{s}\"(handle: u32, ptr: u32) callconv(.c) u32;\n", .{ module, verb, o.index, wit_func_name });
        try w.print("        extern \"{s}\" fn @\"[{s}-write-{d}]{s}\"(handle: u32, ptr: u32) callconv(.c) u32;\n", .{ module, verb, o.index, wit_func_name });
        try w.print("        extern \"{s}\" fn @\"[async-lower][{s}-read-{d}]{s}\"(handle: u32, ptr: u32) callconv(.c) u32;\n", .{ module, verb, o.index, wit_func_name });
        try w.print("        extern \"{s}\" fn @\"[async-lower][{s}-write-{d}]{s}\"(handle: u32, ptr: u32) callconv(.c) u32;\n", .{ module, verb, o.index, wit_func_name });
    }
    try w.print("        extern \"{s}\" fn @\"[{s}-cancel-read-{d}]{s}\"(handle: u32) callconv(.c) u32;\n", .{ module, verb, o.index, wit_func_name });
    try w.print("        extern \"{s}\" fn @\"[{s}-cancel-write-{d}]{s}\"(handle: u32) callconv(.c) u32;\n", .{ module, verb, o.index, wit_func_name });
    try w.print("        extern \"{s}\" fn @\"[{s}-drop-readable-{d}]{s}\"(handle: u32) callconv(.c) void;\n", .{ module, verb, o.index, wit_func_name });
    try w.print("        extern \"{s}\" fn @\"[{s}-drop-writable-{d}]{s}\"(handle: u32) callconv(.c) void;\n", .{ module, verb, o.index, wit_func_name });
    try w.writeAll("\n");

    // Typed wrappers.
    try w.writeAll("        pub const Ends = struct { readable: _abi.");
    try w.writeAll(if (o.kind == .stream) "Stream" else "Future");
    try w.writeAll(", writable: _abi.");
    try w.writeAll(if (o.kind == .stream) "Stream" else "Future");
    try w.writeAll(" };\n\n");

    try w.print("        pub fn new() Ends {{\n", .{});
    try w.print("            const _packed: u64 = @bitCast(@\"[{s}-new-{d}]{s}\"());\n", .{ verb, o.index, wit_func_name });
    try w.writeAll("            const _ends = _abi.StreamEndsI64.unpack(_packed);\n");
    try w.writeAll("            return .{ .readable = @enumFromInt(_ends.readable), .writable = @enumFromInt(_ends.writable) };\n");
    try w.writeAll("        }\n\n");

    // Typed read/write pass `&T` straight to the canon built-in, which
    // is only layout-correct when the payload's Zig representation is
    // bit-identical to its canonical element layout. Pointer-carrying
    // and aggregate payloads only get the raw + lift/lower surface, so
    // a layout mismatch is a missing-method compile error instead of
    // silent memory corruption.
    if (isScalarPayload(r, o.payload)) {
        if (o.kind == .stream) {
            // read/write take element-count, NOT byte-count (per spec).
            try w.print("        pub fn read(_handle: _abi.Stream, _buf: []T) _abi.CopyOutcome {{\n", .{});
            try w.print("            return _abi.CopyOutcome.unpack(@\"[stream-read-{d}]{s}\"(@intFromEnum(_handle), @intCast(@intFromPtr(_buf.ptr)), @intCast(_buf.len)));\n", .{ o.index, wit_func_name });
            try w.writeAll("        }\n\n");

            try w.print("        pub fn write(_handle: _abi.Stream, _buf: []const T) _abi.CopyOutcome {{\n", .{});
            try w.print("            return _abi.CopyOutcome.unpack(@\"[stream-write-{d}]{s}\"(@intFromEnum(_handle), @intCast(@intFromPtr(_buf.ptr)), @intCast(_buf.len)));\n", .{ o.index, wit_func_name });
            try w.writeAll("        }\n\n");

            try w.print("        pub fn readAsync(_handle: _abi.Stream, _buf: []T) _abi.CopyOutcome {{\n", .{});
            try w.print("            return _abi.CopyOutcome.unpack(@\"[async-lower][stream-read-{d}]{s}\"(@intFromEnum(_handle), @intCast(@intFromPtr(_buf.ptr)), @intCast(_buf.len)));\n", .{ o.index, wit_func_name });
            try w.writeAll("        }\n\n");

            try w.print("        pub fn writeAsync(_handle: _abi.Stream, _buf: []const T) _abi.CopyOutcome {{\n", .{});
            try w.print("            return _abi.CopyOutcome.unpack(@\"[async-lower][stream-write-{d}]{s}\"(@intFromEnum(_handle), @intCast(@intFromPtr(_buf.ptr)), @intCast(_buf.len)));\n", .{ o.index, wit_func_name });
            try w.writeAll("        }\n\n");
        } else {
            try w.print("        pub fn read(_handle: _abi.Future, _dst: *T) _abi.CopyOutcome {{\n", .{});
            try w.print("            return _abi.CopyOutcome.unpack(@\"[future-read-{d}]{s}\"(@intFromEnum(_handle), @intCast(@intFromPtr(_dst))));\n", .{ o.index, wit_func_name });
            try w.writeAll("        }\n\n");

            try w.print("        pub fn write(_handle: _abi.Future, _value: *const T) _abi.CopyOutcome {{\n", .{});
            try w.print("            return _abi.CopyOutcome.unpack(@\"[future-write-{d}]{s}\"(@intFromEnum(_handle), @intCast(@intFromPtr(_value))));\n", .{ o.index, wit_func_name });
            try w.writeAll("        }\n\n");

            try w.print("        pub fn readAsync(_handle: _abi.Future, _dst: *T) _abi.CopyOutcome {{\n", .{});
            try w.print("            return _abi.CopyOutcome.unpack(@\"[async-lower][future-read-{d}]{s}\"(@intFromEnum(_handle), @intCast(@intFromPtr(_dst))));\n", .{ o.index, wit_func_name });
            try w.writeAll("        }\n\n");

            try w.print("        pub fn writeAsync(_handle: _abi.Future, _value: *const T) _abi.CopyOutcome {{\n", .{});
            try w.print("            return _abi.CopyOutcome.unpack(@\"[async-lower][future-write-{d}]{s}\"(@intFromEnum(_handle), @intCast(@intFromPtr(_value))));\n", .{ o.index, wit_func_name });
            try w.writeAll("        }\n\n");
        }
    }

    // Raw-pointer variants: read into a `[elem_size]u8 align(elem_align)`
    // buffer and `lift`, or `lower` into one and write. This is the only
    // correct path for payloads whose canonical element layout differs
    // from their Zig layout (strings, records, variants with payloads).
    const handle_ty = if (o.kind == .stream) "Stream" else "Future";
    const n_param = if (o.kind == .stream) ", _n: u32" else "";
    const n_arg = if (o.kind == .stream) ", _n" else "";
    const raw_variants = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "readRaw", "read", "" },
        .{ "writeRaw", "write", "" },
        .{ "readRawAsync", "read", "[async-lower]" },
        .{ "writeRawAsync", "write", "[async-lower]" },
    };
    for (raw_variants) |v| {
        try w.print("        pub fn {s}(_handle: _abi.{s}, _ptr: usize{s}) _abi.CopyOutcome {{\n", .{ v[0], handle_ty, n_param });
        try w.print("            return _abi.CopyOutcome.unpack(@\"{s}[{s}-{s}-{d}]{s}\"(@intFromEnum(_handle), @intCast(_ptr){s}));\n", .{ v[2], verb, v[1], o.index, wit_func_name, n_arg });
        try w.writeAll("        }\n\n");
    }

    if (o.payload) |p| {
        const l = try layoutOf(r, p);
        try w.print("        pub const elem_size: u32 = {d};\n", .{l.size});
        try w.print("        pub const elem_align: u32 = {d};\n\n", .{l.@"align"});

        try w.writeAll("        pub fn lift(_base: usize) T {\n");
        try w.writeAll("            return ");
        try emitLoadMem(w, r, p, "_base", 0, "T");
        try w.writeAll(";\n");
        try w.writeAll("        }\n\n");

        try w.writeAll("        pub fn lower(_value: T, _base: usize) void {\n");
        try emitStoreMem(w, r, p, "_value", "_base", 0);
        try w.writeAll("        }\n\n");
    }

    try w.print("        pub fn cancelRead(_handle: _abi.{s}) _abi.CopyOutcome {{\n", .{if (o.kind == .stream) "Stream" else "Future"});
    try w.print("            return _abi.CopyOutcome.unpack(@\"[{s}-cancel-read-{d}]{s}\"(@intFromEnum(_handle)));\n", .{ verb, o.index, wit_func_name });
    try w.writeAll("        }\n\n");

    try w.print("        pub fn cancelWrite(_handle: _abi.{s}) _abi.CopyOutcome {{\n", .{if (o.kind == .stream) "Stream" else "Future"});
    try w.print("            return _abi.CopyOutcome.unpack(@\"[{s}-cancel-write-{d}]{s}\"(@intFromEnum(_handle)));\n", .{ verb, o.index, wit_func_name });
    try w.writeAll("        }\n\n");

    try w.print("        pub fn dropReadable(_handle: _abi.{s}) void {{\n", .{if (o.kind == .stream) "Stream" else "Future"});
    try w.print("            @\"[{s}-drop-readable-{d}]{s}\"(@intFromEnum(_handle));\n", .{ verb, o.index, wit_func_name });
    try w.writeAll("        }\n\n");

    try w.print("        pub fn dropWritable(_handle: _abi.{s}) void {{\n", .{if (o.kind == .stream) "Stream" else "Future"});
    try w.print("            @\"[{s}-drop-writable-{d}]{s}\"(@intFromEnum(_handle));\n", .{ verb, o.index, wit_func_name });
    try w.writeAll("        }\n");
    try w.writeAll("    };\n\n");
}

/// Emit the per-export `_retarea_<name>` (when indirect-result) and
/// `cabi_post_<name>` epilogue used by both top-level and resource-
/// method exports. wit-component looks up the post-return by this exact
/// name and calls it after the host has consumed the return value, so
/// we must emit it for every export (otherwise strings/lists allocated
/// via cabi_realloc leak between calls).
fn emitRetareaAndPostReturn(
    w: *std.Io.Writer,
    r: *Resolver,
    name: []const u8,
    results: []const wit.Param,
    indirect_results: bool,
    flat_results: []const CoreType,
) Error!void {
    if (indirect_results) {
        const l = try layoutOf(r, results[0].ty);
        try w.writeAll("var ");
        try emitRetareaIdent(w, name);
        try w.print(": [{d}]u8 align({d}) = undefined;\n", .{ l.size, l.@"align" });
    }

    try w.writeAll("export fn ");
    try emitPostReturnIdent(w, name);
    try w.writeAll("(");
    if (indirect_results) {
        try w.writeAll("_ptr: i32");
    } else if (flat_results.len == 1) {
        try w.print("_r: {s}", .{flat_results[0].zigName()});
    }
    try w.writeAll(") void {\n");
    if (indirect_results) try w.writeAll("    _ = _ptr;\n");
    if (!indirect_results and flat_results.len == 1) try w.writeAll("    _ = _r;\n");
    try w.writeAll("    _realloc_state.exitTask();\n}\n\n");
}

fn retareaNameAlloc(gpa: Allocator, fn_name: []const u8) Allocator.Error![]u8 {
    if (nameNeedsEscape(fn_name)) {
        return std.fmt.allocPrint(gpa, "@intFromPtr(&@\"_retarea_{s}\")", .{fn_name});
    }
    return std.fmt.allocPrint(gpa, "@intFromPtr(&_retarea_{s})", .{fn_name});
}

fn nameNeedsEscape(name: []const u8) bool {
    for (name) |c| switch (c) {
        '-', '#', '[', ']', '.', ':', '/', '@' => return true,
        else => {},
    };
    return false;
}

fn emitRetareaIdent(w: *std.Io.Writer, name: []const u8) Error!void {
    if (nameNeedsEscape(name)) {
        try w.print("@\"_retarea_{s}\"", .{name});
    } else {
        try w.print("_retarea_{s}", .{name});
    }
}

fn emitPostReturnIdent(w: *std.Io.Writer, name: []const u8) Error!void {
    if (nameNeedsEscape(name)) {
        try w.print("@\"cabi_post_{s}\"", .{name});
    } else {
        try w.print("cabi_post_{s}", .{name});
    }
}

// =====================================================================
// Top-level entry point
// =====================================================================

pub fn generateWorld(gpa: Allocator, pkg: wit.Package, world: wit.World, opts: Options) Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;

    // Flatten the world by expanding `include` clauses (e.g.
    // `world client { include wasi:cli/command@0.2.6; }`).
    var flat_arena: std.heap.ArenaAllocator = .init(gpa);
    defer flat_arena.deinit();
    const flat = try expandIncludes(flat_arena.allocator(), &pkg, &world);
    var names: Names = .{ .arena = flat_arena.allocator() };
    try names.assign(&pkg, &flat);

    var resolver: Resolver = .{ .gpa = gpa, .names = &names };
    defer resolver.deinit();
    // World-scope types live at file scope (no iface prefix).
    try registerWorldTypes(&resolver, flat.scope);
    // Interface types are scoped to that interface's struct namespace.
    // The iface_prefix is the Zig-mangled iface name (e.g.
    // `wasi_http_types`). Resolver lookups prefer same-iface matches,
    // and cross-iface references emit a qualified `<iface>.types.<X>`.
    for (names.interfaces.keys(), names.interfaces.values()) |iface, namespace| {
        for (iface.types) |t| try resolver.addWithPrefix(namespace.name, t);
    }
    for (flat.externs) |item| {
        const e = item.ext;
        if (e.body == .inline_interface) {
            for (e.body.inline_interface.types) |t| try resolver.addWithPrefix(item.namespace, t);
            try registerIfaceUses(&resolver, &pkg, item.pkg, e.body.inline_interface.uses, item.namespace);
        }
        // A plain-named import (`import users: store;`) gets its own
        // type namespace under the plain name. Two imports of the same
        // interface then have distinct handle types, matching the
        // instances being distinct. Named exports keep the canonical
        // prefix instead.
        if (e.named and e.kind == .import and e.body == .plain) {
            const lookup = item.iface.?;
            for (lookup.iface.types) |t| try resolver.addWithPrefix(item.namespace, t);
            try registerIfaceUses(&resolver, &pkg, lookup.pkg, lookup.iface.uses, item.namespace);
        }
    }

    // Register `use` items so they resolve as same-iface aliases when
    // referenced (e.g. wasi:http/types `use wasi:io/error.{error as io-error}`
    // adds `io-error` as belonging to wasi_http_types).
    try registerUseAliases(&resolver, &pkg);

    for (flat.externs) |item| {
        if (item.ext.kind == .import and item.namespace.len != 0) try resolver.addImport(item.namespace);
    }
    var closure_grew = true;
    while (closure_grew) {
        closure_grew = false;
        for (resolver.entries.items) |entry| {
            if (!entry.is_use_alias or entry.source_iface_prefix.len == 0) continue;
            if (!containsString(resolver.imported_closure.items, entry.iface_prefix)) continue;
            if (try resolver.addToImportedClosure(entry.source_iface_prefix)) closure_grew = true;
        }
    }

    for (flat.externs) |item| {
        if (item.ext.kind != .@"export" or item.namespace.len == 0) continue;
        try resolver.addExportedResources(item.namespace, item.local, item.wasm_name, item.ext.named, item.types());
    }

    const ver_str = if (pkg.version) |v| v.text else "";
    const ver_at: []const u8 = if (ver_str.len != 0) "@" else "";
    try w.print(
        \\// Generated by zig-wasi-components from package {s}:{s}{s}{s} world {s}.
        \\// Hand edits will be lost.
        \\
        \\const _std = @import("std");
        \\const _abi = @import("zig_wasi_components").abi;
        \\const _root = @This();
        \\
        \\
    , .{ pkg.namespace, pkg.name, ver_at, ver_str, world.name });

    // File-scope: only world-scope (no iface prefix) types.
    for (resolver.entries.items) |entry| {
        if (entry.iface_prefix.len != 0) continue;
        const name = resolver.worldTypeName(entry.td.name);
        if (entry.is_use_alias) {
            try w.writeAll("pub const ");
            try zigIdent(w, name);
            try w.writeAll(" = _root.");
            try zigIdent(w, entry.source_iface_prefix);
            try w.writeAll(".types.");
            try zigIdent(w, entry.source_name);
            try w.writeAll(";\n");
        } else try emitTypeDecl(w, &resolver, name, entry.td);
    }

    for (flat.externs) |item| {
        if (item.ext.kind != .@"export") continue;
        if (item.ext.body == .func) {
            try emitFuncAliases(w, &resolver, item.local, item.ext.body.func);
            continue;
        }
        const saved = resolver.type_scope;
        resolver.type_scope = item.namespace;
        defer resolver.type_scope = saved;
        resolver.current_export = item.wasm_name;
        defer resolver.current_export = "";
        for (item.funcs()) |f| {
            const prefix = try std.fmt.allocPrint(gpa, "{s}.{s}", .{ item.local, f.name });
            defer gpa.free(prefix);
            try emitFuncAliases(w, &resolver, prefix, f);
        }
    }
    try w.writeAll("\n");

    // Imported interfaces are emitted as file-scope structs so that
    // cross-interface references can use the `<iface>.<type>` path.
    // Loose (world-level) function imports stay inside `pub const
    // imports = struct {…};` for ergonomics.
    var world_level_func_imports: bool = false;
    // Struct prefixes emitted so far, so the export pass knows which
    // types-only structs are still missing. Owned strings.
    var emitted_structs: std.ArrayList([]u8) = .empty;
    defer {
        for (emitted_structs.items) |s| gpa.free(s);
        emitted_structs.deinit(gpa);
    }
    for (flat.externs) |item| {
        if (item.ext.kind != .import) continue;
        switch (item.ext.body) {
            .plain, .inline_interface => {
                try emitInterfaceImports(w, &resolver, item);
                try emitted_structs.append(gpa, try gpa.dupe(u8, item.namespace));
            },
            .func => world_level_func_imports = true,
            .value => {},
        }
    }

    // Export-only interfaces still need a struct: their thunks reach
    // the types as `<prefix>.types.<name>`. Named exports resolve
    // through the canonical prefix, so emit that one.
    for (flat.externs) |item| {
        if (item.ext.kind == .@"export" and item.namespace.len != 0) try maybeEmitTypesOnly(w, &resolver, &emitted_structs, item.namespace);
    }

    // The `use` aliases inside the emitted structs point at their
    // source interface's struct. Emit a types-only struct for any
    // source still missing, until the closure is complete.
    var closed = false;
    while (!closed) {
        closed = true;
        for (resolver.entries.items) |entry| {
            if (!entry.is_use_alias) continue;
            if (entry.source_iface_prefix.len == 0) continue;
            if (entry.iface_prefix.len != 0 and !containsString(emitted_structs.items, entry.iface_prefix)) continue;
            if (containsString(emitted_structs.items, entry.source_iface_prefix)) continue;
            try emitInterfaceTypesOnly(w, &resolver, entry.source_iface_prefix);
            try emitted_structs.append(gpa, try gpa.dupe(u8, entry.source_iface_prefix));
            closed = false;
        }
    }

    if (world_level_func_imports) {
        try w.writeAll("/// Functions the host must provide (world-level imports).\npub const ");
        try zigIdent(w, names.imports);
        try w.writeAll(" = struct {\n");
        for (flat.externs) |item| {
            const e = item.ext;
            if (e.kind != .import) continue;
            if (e.body != .func) continue;
            try emitImportDecl(w, &resolver, e.name, e.name, e.body.func, opts);
        }
        try w.writeAll("};\n\n");
    }

    try w.writeAll(
        \\/// Reference to the user's `wit_exports` namespace declared
        \\/// in the root source file.
        \\const _exports = @import("root").wit_exports;
        \\
        \\/// Backing arena for `cabi_realloc`.
        \\var _realloc_state: _abi.Realloc = .init(_std.heap.wasm_allocator);
        \\
        \\export fn cabi_realloc(_old_ptr: ?*anyopaque, _old_size: usize, _alignment: u32, _new_size: usize) ?*anyopaque {
        \\    return _realloc_state.realloc(_old_ptr, _old_size, _alignment, _new_size);
        \\}
        \\
        \\
    );

    for (flat.externs) |item| {
        const e = item.ext;
        if (e.kind != .@"export") continue;
        switch (e.body) {
            .func => |f| try emitCabiExport(w, &resolver, e.name, item.local, f),
            .plain, .inline_interface => {
                resolver.current_export = item.wasm_name;
                defer resolver.current_export = "";
                try emitInterfaceExports(w, &resolver, item);
            },
            .value => {},
        }
    }

    var list = aw.toArrayList();
    return list.toOwnedSlice(gpa);
}

fn emitInterfaceExports(w: *std.Io.Writer, r: *Resolver, item: WorldExtern) Error!void {
    // Resolve in the WIT interface while emitting fully qualified
    // references from the file-scope Zig export thunks.
    const saved_scope = r.type_scope;
    r.type_scope = item.namespace;
    defer r.type_scope = saved_scope;
    for (item.funcs()) |f| {
        const prefixed = try std.fmt.allocPrint(r.gpa, "{s}#{s}", .{ item.wasm_name, f.name });
        defer r.gpa.free(prefixed);
        const dispatch = try std.fmt.allocPrint(r.gpa, "{s}.{s}", .{ item.local, f.name });
        defer r.gpa.free(dispatch);
        try emitCabiExport(w, r, prefixed, dispatch, f);
    }
    for (item.types()) |t| {
        if (t.body == .resource) try emitResourceExports(w, r, item.local, item.wasm_name, t.name, t.body.resource);
    }
}

/// The `pub const types = struct { ... };` block of an interface
/// struct: `use` aliases, then the interface's own types. The nested
/// sub-struct keeps method names from shadowing same-named types.
fn emitIfaceTypesBlock(w: *std.Io.Writer, r: *Resolver, this_prefix: []const u8) Error!void {
    try w.writeAll("    pub const types = struct {\n");
    // Explicit `use` aliases: `pub const local = <other>.types.<orig>;`
    for (r.entries.items) |entry| {
        if (!entry.is_use_alias) continue;
        if (!std.mem.eql(u8, entry.iface_prefix, this_prefix)) continue;
        try w.writeAll("        pub const ");
        try zigIdent(w, entry.td.name);
        try w.writeAll(" = _root.");
        try zigIdent(w, entry.source_iface_prefix);
        try w.writeAll(".types.");
        try zigIdent(w, entry.source_name);
        try w.writeAll(";\n");
    }
    for (r.entries.items) |entry| {
        if (entry.is_use_alias) continue;
        if (std.mem.eql(u8, entry.iface_prefix, this_prefix)) {
            try emitTypeDecl(w, r, entry.td.name, entry.td);
        }
    }
    try w.writeAll("    };\n");
    // Neither WIT members nor an interface named `types` can shadow this alias.
    try w.writeAll("    const _types = @This().types;\n\n");
}

fn containsString(list: []const []const u8, s: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, s)) return true;
    }
    return false;
}

/// Emit a types-only struct for an exported interface, unless one
/// already exists under `prefix` or the interface has no types.
/// Appends the prefix to `emitted` when it writes something.
fn maybeEmitTypesOnly(w: *std.Io.Writer, r: *Resolver, emitted: *std.ArrayList([]u8), prefix: []const u8) Error!void {
    if (containsString(emitted.items, prefix)) return;
    var has_types = false;
    for (r.entries.items) |entry| {
        if (std.mem.eql(u8, entry.iface_prefix, prefix)) {
            has_types = true;
            break;
        }
    }
    if (!has_types) return;
    try emitInterfaceTypesOnly(w, r, prefix);
    try emitted.append(r.gpa, try r.gpa.dupe(u8, prefix));
}

/// Exported types and handle helpers need a namespace even without import wrappers.
fn emitInterfaceTypesOnly(w: *std.Io.Writer, r: *Resolver, this_prefix: []const u8) Error!void {
    try w.writeAll("pub const ");
    try zigIdent(w, this_prefix);
    try w.writeAll(" = struct {\n");
    const saved_scope = r.type_scope;
    r.type_scope = this_prefix;
    defer r.type_scope = saved_scope;
    try emitIfaceTypesBlock(w, r, this_prefix);
    try emitExportedResourceHelpers(w, r, this_prefix);
    try w.writeAll("};\n\n");
}

fn emitExportedResourceHelpers(w: *std.Io.Writer, r: *Resolver, this_prefix: []const u8) Error!void {
    // Registration keeps each export's resources contiguous.
    var open: ?[]const u8 = null;
    for (r.exported_resources.items) |er| {
        if (!std.mem.eql(u8, er.iface_prefix, this_prefix)) continue;
        if (open == null or !std.mem.eql(u8, open.?, er.wasm_iface)) {
            if (open != null) try w.writeAll("    };\n");
            try w.writeAll("    pub const ");
            try er.writeHelpersNamespace(w);
            try w.writeAll(" = struct {\n");
            open = er.wasm_iface;
        }
        try emitResourceHelpers(w, er);
    }
    if (open != null) try w.writeAll("    };\n");
}

fn emitResourceHelpers(w: *std.Io.Writer, er: ExportedResource) Error!void {
    try w.writeAll("        pub const ");
    try zigIdent(w, er.name);
    try w.writeAll(" = struct {\n");
    try w.writeAll("            const State = ");
    try er.writeImplPath(w);
    try w.writeAll(".State;\n");
    try w.print(
        \\            const _new = @extern(*const fn (i32) callconv(.c) i32, .{{ .name = "[resource-new]{0s}", .library_name = "[export]{1s}" }});
        \\            const _rep = @extern(*const fn (i32) callconv(.c) i32, .{{ .name = "[resource-rep]{0s}", .library_name = "[export]{1s}" }});
        \\            const _drop = @extern(*const fn (i32) callconv(.c) void, .{{ .name = "[resource-drop]{0s}", .library_name = "[export]{1s}" }});
        \\
    , .{ er.name, er.wasm_iface });
    try w.writeAll("            /// Create an owned handle for a state.\n");
    try w.writeAll("            /// Each handle runs `destructor` when dropped; never wrap the same state twice.\n");
    try w.writeAll("            pub fn new(_state: *State) ");
    try emitIfaceTypePath(w, er.name);
    try w.writeAll(" {\n                return @enumFromInt(@as(u32, @bitCast(_new.*(@bitCast(@as(u32, @intCast(@intFromPtr(_state))))))));\n            }\n");
    try w.writeAll("            /// The state behind an owned handle.\n");
    try w.writeAll("            pub fn rep(_self: ");
    try emitIfaceTypePath(w, er.name);
    try w.writeAll(") *State {\n                return @ptrFromInt(@as(usize, @as(u32, @bitCast(_rep.*(@bitCast(@intFromEnum(_self)))))));\n            }\n");
    try w.writeAll("            /// Drop an owned handle, which runs `destructor` on its state.\n");
    try w.writeAll("            pub fn drop(_self: ");
    try emitIfaceTypePath(w, er.name);
    try w.writeAll(") void {\n                _drop.*(@bitCast(@intFromEnum(_self)));\n            }\n");
    try w.writeAll("        };\n");
}

fn emitIfaceTypePath(w: *std.Io.Writer, name: []const u8) Error!void {
    try w.writeAll("_types.");
    try zigIdent(w, name);
}

fn emitInterfaceImports(w: *std.Io.Writer, r: *Resolver, item: WorldExtern) Error!void {
    if (item.iface) |lookup| try emitDocs(w, lookup.iface.docs, "");
    try w.writeAll("pub const ");
    try zigIdent(w, item.namespace);
    try w.writeAll(" = struct {\n");
    const saved_scope = r.type_scope;
    r.type_scope = item.namespace;
    defer r.type_scope = saved_scope;

    try emitIfaceTypesBlock(w, r, item.namespace);

    // Resources live inside `resources.<name>` to avoid ambiguity with
    // same-named types. `<iface>.types.<name>` is the type, and
    // `<iface>.resources.<name>` is the methods namespace.
    var any_res = false;
    for (item.types()) |t| {
        if (t.body == .resource) {
            if (!any_res) {
                try w.writeAll("    pub const resources = struct {\n");
                any_res = true;
            }
            try emitResourceImports(w, r, item.wasm_name, t.name, t.body.resource);
        }
    }
    if (any_res) try w.writeAll("    };\n");
    for (item.funcs()) |f| {
        const member = try memberNameAlloc(r.gpa, f.name, iface_reserved_names);
        defer r.gpa.free(member);
        try emitImportDecl(w, r, f.name, member, f, .{ .import_module = item.wasm_name });
    }
    try w.writeAll("};\n\n");
}

/// Register the `use` items of every interface the world uses.
fn registerUseAliases(resolver: *Resolver, root: *const wit.Package) Error!void {
    for (resolver.names.interfaces.keys(), resolver.names.interfaces.values()) |iface, namespace| {
        try registerIfaceUses(resolver, root, namespace.pkg, iface.uses, namespace.name);
    }
}

/// Register the world's own types and `use` items, including the ones that come from included worlds.
fn registerWorldTypes(resolver: *Resolver, scope: []const WorldScopeItem) Error!void {
    for (scope) |item| switch (item) {
        .type => |td| try resolver.add(td),
        .use => |u| try resolver.addUseAlias("", u.local, resolver.names.iface(u.source.iface), u.name),
    };
}

/// `ctx` is the package the `use` statements come from, which is where bare names and aliases get looked up.
fn registerIfaceUses(resolver: *Resolver, root: *const wit.Package, ctx: *const wit.Package, uses: []const wit.Use, ifp: []const u8) Error!void {
    for (uses) |u| {
        const items = u.items orelse continue;
        const source = findInterface(root, ctx, u.path) orelse continue;
        const namespace = resolver.names.interfaces.get(source.iface) orelse continue;
        for (items) |it| try resolver.addUseAlias(ifp, it.alias orelse it.name, namespace.name, it.name);
    }
}

fn emitResourceImports(w: *std.Io.Writer, r: *Resolver, wasm_iface: []const u8, res_name: []const u8, members: []const wit.ResourceMember) Error!void {
    // Nested namespace for each resource: `pub const <resource> = struct { ... };`
    // inside the iface struct. Resource type lives at `<iface>.types.<resource>`;
    // the methods sub-struct lives at `<iface>.<resource>` — different paths.
    try w.writeAll("    pub const ");
    try zigIdent(w, res_name);
    try w.writeAll(" = struct {\n");

    {
        const drop_name = try std.fmt.allocPrint(r.gpa, "[resource-drop]{s}", .{res_name});
        defer r.gpa.free(drop_name);
        try w.writeAll("        const _drop = @extern(*const fn (i32) callconv(.c) void, .{");
        try w.print(" .name = \"{s}\", .library_name = \"{s}\" ", .{ drop_name, wasm_iface });
        try w.writeAll("});\n");
        try w.writeAll("        pub fn drop(_self: ");
        try emitIfaceTypePath(w, res_name);
        try w.writeAll(") void { _drop.*(@bitCast(@intFromEnum(_self))); }\n");
    }

    const has_constructor = for (members) |m| {
        if (m.kind == .constructor) break true;
    } else false;
    for (members) |m| {
        const tag = switch (m.kind) {
            .constructor => "[constructor]",
            .method => "[method]",
            .static => "[static]",
        };
        const wasm_member_name = if (m.kind == .constructor)
            try std.fmt.allocPrint(r.gpa, "{s}{s}", .{ tag, res_name })
        else
            try std.fmt.allocPrint(r.gpa, "{s}{s}.{s}", .{ tag, res_name, m.func.name });
        defer r.gpa.free(wasm_member_name);

        const zig_fn_name = if (m.kind == .constructor)
            try r.gpa.dupe(u8, "new")
        else
            try memberNameAlloc(r.gpa, m.func.name, if (has_constructor) &.{ "new", "drop" } else &.{"drop"});
        defer r.gpa.free(zig_fn_name);
        try emitResourceMemberImport(w, r, wasm_iface, wasm_member_name, zig_fn_name, res_name, m);

        // WIT names keep intrinsic namespaces distinct from renamed methods.
        const ns_base = if (m.kind == .constructor) "constructor" else m.func.name;
        const namespace = try intrinsicsNameAlloc(r.gpa, ns_base);
        defer r.gpa.free(namespace);
        try emitFuncStreamFutureIntrinsics(w, r, wasm_iface, wasm_member_name, namespace, m.func);
    }
    try w.writeAll("    };\n");
}

fn emitResourceMemberImport(
    w: *std.Io.Writer,
    r: *Resolver,
    wasm_iface: []const u8,
    wasm_member_name: []const u8,
    zig_fn_name: []const u8,
    res_name: []const u8,
    m: wit.ResourceMember,
) Error!void {
    const f = m.func;
    if (f.results.len > 1) return Error.Unsupported;
    const gpa = std.heap.page_allocator;
    const result_type = try functionReturnTypeAlloc(r.gpa, zig_fn_name);
    defer r.gpa.free(result_type);

    var flat_params: std.ArrayList(CoreType) = .empty;
    defer flat_params.deinit(gpa);
    if (m.kind == .method) try flat_params.append(gpa, .i32);
    for (f.params) |p| try flattenType(&flat_params, gpa, r, p.ty);

    var flat_results: std.ArrayList(CoreType) = .empty;
    defer flat_results.deinit(gpa);
    if (m.kind == .constructor) {
        try flat_results.append(gpa, .i32);
    } else if (f.results.len == 1) {
        try flattenType(&flat_results, gpa, r, f.results[0].ty);
    }
    const indirect_results = flat_results.items.len > 1;
    const indirect_params = flat_params.items.len > 16;

    try w.writeAll("            const _import_");
    try zigIdentPart(w, zig_fn_name);
    try w.writeAll(" = @extern(*const fn (");
    if (indirect_params) {
        try w.writeAll("i32");
    } else {
        for (flat_params.items, 0..) |t, i| {
            if (i != 0) try w.writeAll(", ");
            try w.writeAll(t.zigName());
        }
    }
    if (indirect_results) {
        if (indirect_params or flat_params.items.len != 0) try w.writeAll(", ");
        try w.writeAll("i32");
    }
    try w.writeAll(") callconv(.c) ");
    if (indirect_results or flat_results.items.len == 0) {
        try w.writeAll("void");
    } else {
        try w.writeAll(flat_results.items[0].zigName());
    }
    try w.print(", .{{ .name = \"{s}\", .library_name = \"{s}\" }});\n", .{ wasm_member_name, wasm_iface });

    try emitDocs(w, m.docs, "        ");
    try w.writeAll("        pub fn ");
    try zigIdent(w, zig_fn_name);
    try w.writeAll("(");
    if (m.kind == .method) {
        try w.writeAll("_self: ");
        try emitIfaceTypePath(w, res_name);
        if (f.params.len != 0) try w.writeAll(", ");
    }
    for (f.params, 0..) |p, i| {
        if (i != 0) try w.writeAll(", ");
        try emitParamName(w, p.name);
        try w.writeAll(": ");
        try emitTypeRef(w, r, p.ty);
    }
    try w.writeAll(") ");
    if (m.kind == .constructor) {
        try emitIfaceTypePath(w, res_name);
    } else if (f.results.len == 0) {
        try w.writeAll("void");
    } else {
        try emitTypeRef(w, r, f.results[0].ty);
    }
    try w.writeAll(" {\n");

    var arg_idx: usize = 0;
    if (indirect_params) {
        const self_slot: Layout = if (m.kind == .method)
            .{ .size = 4, .@"align" = 4 }
        else
            .{ .size = 0, .@"align" = 1 };
        const l = try jointLayoutWithLeading(r, self_slot, f.params);
        try w.print("                var _argsarea: [{d}]u8 align({d}) = undefined;\n", .{ l.size, l.@"align" });
        try w.writeAll("                const _args_base: usize = @intFromPtr(&_argsarea);\n");
        var offset: u32 = 0;
        if (m.kind == .method) {
            try w.writeAll("                @as(*i32, @ptrFromInt(_args_base + 0)).* = @bitCast(@intFromEnum(_self));\n");
            offset = 4;
        }
        for (f.params) |p| {
            const pl = try layoutOf(r, p.ty);
            offset = alignTo(offset, pl.@"align");
            const expr_buf = try paramNameAlloc(gpa, p.name);
            defer gpa.free(expr_buf);
            try emitStoreMem(w, r, p.ty, expr_buf, "_args_base", offset);
            offset += pl.size;
        }
        try w.writeAll("                const _p0: i32 = @bitCast(@as(u32, @intCast(_args_base)));\n");
        arg_idx = 1;
    } else {
        if (m.kind == .method) {
            try w.writeAll("                const _p0: i32 = @bitCast(@intFromEnum(_self));\n");
            arg_idx = 1;
        }
        for (f.params) |p| {
            const expr_buf = try paramNameAlloc(gpa, p.name);
            defer gpa.free(expr_buf);
            try emitLowerImportSlots(w, r, p.ty, expr_buf, &arg_idx);
        }
    }

    if (indirect_results) {
        const l = try layoutOf(r, f.results[0].ty);
        try w.print("                var _retarea: [{d}]u8 align({d}) = undefined;\n", .{ l.size, l.@"align" });
    }
    try w.writeAll("                ");
    if (m.kind == .constructor) {
        try w.writeAll("const _r = ");
    } else if (!indirect_results and flat_results.items.len == 1) {
        try w.writeAll("const _f0 = ");
    }
    try w.writeAll("_import_");
    try zigIdentPart(w, zig_fn_name);
    try w.writeAll(".*(");
    var k: usize = 0;
    while (k < arg_idx) : (k += 1) {
        if (k != 0) try w.writeAll(", ");
        try w.print("_p{d}", .{k});
    }
    if (indirect_results) {
        if (arg_idx != 0) try w.writeAll(", ");
        try w.writeAll("@bitCast(@as(u32, @intCast(@intFromPtr(&_retarea))))");
    }
    try w.writeAll(");\n");

    if (m.kind == .constructor) {
        try w.writeAll("                return @enumFromInt(@as(u32, @bitCast(_r)));\n");
    } else if (f.results.len == 1 and !indirect_results) {
        var slot: usize = 0;
        try w.writeAll("                return ");
        try emitLiftFlat(w, r, f.results[0].ty, flat_results.items, &slot, result_type);
        try w.writeAll(";\n");
    } else if (indirect_results and f.results.len == 1) {
        try w.writeAll("                const _base: usize = @intFromPtr(&_retarea);\n");
        try w.writeAll("                return ");
        try emitLoadMem(w, r, f.results[0].ty, "_base", 0, result_type);
        try w.writeAll(";\n");
    }
    try w.writeAll("            }\n");
}

/// Build the fully-qualified WIT-level name of an interface:
/// `<ns>:<pkg>/<iface>@<ver>`, e.g. `demo:res/counters@0.1.0`.
fn fullInterfaceName(gpa: Allocator, pkg: wit.Package, iface_name: []const u8) Allocator.Error![]u8 {
    if (pkg.version) |v| {
        return std.fmt.allocPrint(gpa, "{s}:{s}/{s}@{s}", .{ pkg.namespace, pkg.name, iface_name, v.text });
    }
    return std.fmt.allocPrint(gpa, "{s}:{s}/{s}", .{ pkg.namespace, pkg.name, iface_name });
}

const InterfaceLookup = struct {
    pkg: *const wit.Package,
    iface: *const wit.Interface,
};

/// The package a path refers to when it appears inside `ctx`.
/// A bare path names a sibling in `ctx`.
/// A qualified path must match a package id exactly, version included, like wasm-tools requires.
fn findPackage(root: *const wit.Package, ctx: *const wit.Package, path: wit.PackagePath) ?*const wit.Package {
    if (path.namespace.len == 0) return ctx;
    if (isPackage(root, path)) return root;
    for (root.deps) |*dep| {
        if (isPackage(dep, path)) return dep;
    }
    return null;
}

fn isPackage(pkg: *const wit.Package, path: wit.PackagePath) bool {
    if (!std.mem.eql(u8, pkg.namespace, path.namespace) or !std.mem.eql(u8, pkg.name, path.name)) return false;
    const wanted = path.version orelse return pkg.version == null;
    const version = pkg.version orelse return false;
    return std.mem.eql(u8, version.text, wanted.text);
}

/// A bare name can be a file-level alias: `use ns:pkg/iface as name;`
/// for an interface, or `use sibling as name;` for an interface or world.
fn followAlias(ctx: *const wit.Package, path: wit.PackagePath) wit.PackagePath {
    if (path.namespace.len != 0) return path;
    const name = path.interface orelse return path;
    for (ctx.uses) |u| {
        if (u.items != null) continue;
        const local = u.alias orelse u.path.interface orelse continue;
        if (std.mem.eql(u8, local, name)) return u.path;
    }
    return path;
}

fn findInterface(root: *const wit.Package, ctx: *const wit.Package, path: wit.PackagePath) ?InterfaceLookup {
    const target = followAlias(ctx, path);
    const name = target.interface orelse return null;
    const pkg = findPackage(root, ctx, target) orelse return null;
    for (pkg.interfaces) |*iface| {
        if (std.mem.eql(u8, iface.name, name)) return .{ .pkg = pkg, .iface = iface };
    }
    return null;
}

const WorldLookup = struct { pkg: *const wit.Package, world: *const wit.World };

fn findWorld(root: *const wit.Package, ctx: *const wit.Package, path: wit.PackagePath) ?WorldLookup {
    const target = followAlias(ctx, path);
    const name = target.interface orelse return null;
    const pkg = findPackage(root, ctx, target) orelse return null;
    for (pkg.worlds) |*world| {
        if (std.mem.eql(u8, world.name, name)) return .{ .pkg = pkg, .world = world };
    }
    return null;
}

/// An import or export of a world after its includes have been expanded.
const WorldExtern = struct {
    ext: wit.Extern,
    /// Package of the world that declared it.
    /// Bare names inside the extern, such as `use types.{x}`, resolve there.
    pkg: *const wit.Package,
    /// Interface a plain extern refers to.
    iface: ?InterfaceLookup,
    /// Struct that holds the extern's types, and an import's functions.
    namespace: []const u8 = "",
    /// Where the user implements an export in `wit_exports`.
    local: []const u8 = "",
    /// Name of the interface instance in the component.
    wasm_name: []const u8 = "",

    fn funcs(item: WorldExtern) []const wit.Func {
        return switch (item.ext.body) {
            .plain => item.iface.?.iface.funcs,
            .inline_interface => |iface| iface.funcs,
            .func, .value => &.{},
        };
    }

    fn types(item: WorldExtern) []const wit.TypeDef {
        return switch (item.ext.body) {
            .plain => item.iface.?.iface.types,
            .inline_interface => |iface| iface.types,
            .func, .value => &.{},
        };
    }
};

/// A type or `use` item declared at the world level.
const WorldScopeItem = union(enum) {
    type: wit.TypeDef,
    use: struct {
        /// Name in the world, after `as` and include renames.
        local: []const u8,
        /// Name in the interface it comes from.
        name: []const u8,
        source: InterfaceLookup,
    },

    fn name(item: WorldScopeItem) []const u8 {
        return switch (item) {
            .type => |td| td.name,
            .use => |u| u.local,
        };
    }
};

const WorldMembers = struct {
    externs: []WorldExtern,
    /// A world's own items come first, then those of the worlds it includes.
    scope: []const WorldScopeItem,
};

const FlatWorld = struct {
    externs: []WorldExtern,
    scope: []const WorldScopeItem,
    /// Every interface the world depends on, directly or through `use`.
    used: []const InterfaceLookup,
};

/// Expand `include` clauses recursively, applying rename clauses to the included members.
fn expandIncludes(arena: Allocator, root: *const wit.Package, world: *const wit.World) Error!FlatWorld {
    var expander: IncludeExpander = .{ .arena = arena, .root = root };
    const members = try expander.expand(root, world);

    var used: UsedInterfaces = .{ .arena = arena, .root = root };
    for (members.externs) |item| switch (item.ext.body) {
        .plain => try used.add(item.iface.?),
        .inline_interface => |iface| try used.addUses(item.pkg, iface.uses),
        else => {},
    };
    for (members.scope) |item| switch (item) {
        .use => |u| try used.add(u.source),
        .type => {},
    };
    var i: usize = 0;
    while (i < used.list.items.len) : (i += 1) {
        const lookup = used.list.items[i];
        try used.addUses(lookup.pkg, lookup.iface.uses);
    }
    return .{ .externs = members.externs, .scope = members.scope, .used = used.list.items };
}

/// Interfaces a world depends on, through its externs and `use` statements.
/// Generated names leave the version out, so a world can only use one
/// version of each package.
const UsedInterfaces = struct {
    arena: Allocator,
    root: *const wit.Package,
    list: std.ArrayList(InterfaceLookup) = .empty,

    fn add(self: *UsedInterfaces, lookup: InterfaceLookup) Error!void {
        for (self.list.items) |seen| {
            if (seen.iface == lookup.iface) return;
            if (seen.pkg != lookup.pkg and samePackageName(seen.pkg, lookup.pkg)) return Error.VersionConflict;
        }
        try self.list.append(self.arena, lookup);
    }

    fn addUses(self: *UsedInterfaces, pkg: *const wit.Package, uses: []const wit.Use) Error!void {
        for (uses) |u| {
            const items = u.items orelse continue;
            if (items.len == 0) continue;
            try self.add(findInterface(self.root, pkg, u.path) orelse return Error.UnknownInterface);
        }
    }
};

fn samePackageName(a: *const wit.Package, b: *const wit.Package) bool {
    return std.mem.eql(u8, a.namespace, b.namespace) and std.mem.eql(u8, a.name, b.name);
}

const IncludeExpander = struct {
    arena: Allocator,
    root: *const wit.Package,
    /// Members of each world already expanded, before the includer's renames.
    /// Null while the world is still being expanded.
    expanded: std.AutoHashMapUnmanaged(*const wit.World, ?WorldMembers) = .empty,

    fn expand(self: *IncludeExpander, pkg: *const wit.Package, world: *const wit.World) Error!WorldMembers {
        const slot = try self.expanded.getOrPut(self.arena, world);
        if (slot.found_existing) return slot.value_ptr.* orelse Error.IncludeCycle;
        slot.value_ptr.* = null;

        var externs: std.ArrayList(WorldExtern) = .empty;
        var scope: std.ArrayList(WorldScopeItem) = .empty;
        for (world.types) |td| try scope.append(self.arena, .{ .type = td });
        for (world.uses) |u| {
            const items = u.items orelse continue;
            if (items.len == 0) continue;
            const source = findInterface(self.root, pkg, u.path) orelse return Error.UnknownInterface;
            for (items) |item| try scope.append(self.arena, .{ .use = .{
                .local = item.alias orelse item.name,
                .name = item.name,
                .source = source,
            } });
        }
        for (world.externs) |ext| {
            const iface: ?InterfaceLookup = switch (ext.body) {
                .plain => |path| findInterface(self.root, pkg, path) orelse return Error.UnknownInterface,
                else => null,
            };
            try externs.append(self.arena, .{ .ext = ext, .pkg = pkg, .iface = iface });
        }
        for (world.includes) |inc| {
            const found = findWorld(self.root, pkg, inc.path) orelse return Error.UnknownWorld;
            const included = try self.expand(found.pkg, found.world);
            const renames: Renames = .{ .arena = self.arena, .list = inc.renames };
            for (included.externs) |member| try externs.append(self.arena, try renames.externOf(member));
            for (included.scope) |item| try scope.append(self.arena, try renames.scopeItem(item));
        }
        const merged = try self.merge(externs.items, scope.items);
        try self.expanded.put(self.arena, world, merged);
        return merged;
    }

    /// An interface reached through several includes is kept once, like wasm-tools does.
    /// Any other name that shows up twice is an error, as it is in wasm-tools.
    /// World-level types and `use` items count as imports here.
    /// Doing this at every level keeps repeated includes from piling up copies.
    fn merge(self: *IncludeExpander, externs: []WorldExtern, scope: []const WorldScopeItem) Error!WorldMembers {
        var unnamed: std.AutoHashMapUnmanaged(struct { wit.ExternKind, *const wit.Interface }, void) = .empty;
        var names: std.EnumArray(wit.ExternKind, std.StringHashMapUnmanaged(void)) = .initFill(.empty);
        for (scope) |item| {
            if ((try names.getPtr(.import).getOrPut(self.arena, item.name())).found_existing) return Error.DuplicateName;
        }
        var count: usize = 0;
        for (externs) |item| {
            if (item.ext.body == .plain and !item.ext.named) {
                if ((try unnamed.getOrPut(self.arena, .{ item.ext.kind, item.iface.?.iface })).found_existing) continue;
            } else if ((try names.getPtr(item.ext.kind).getOrPut(self.arena, item.ext.name)).found_existing) {
                return Error.DuplicateName;
            }
            externs[count] = item;
            count += 1;
        }
        return .{ .externs = externs[0..count], .scope = scope };
    }
};

/// The `with { a as b }` part of an include.
/// It renames functions, interfaces and world-level types, and updates the type references that point to them.
const Renames = struct {
    arena: Allocator,
    list: []const wit.Include.Rename,

    fn apply(self: Renames, name: []const u8) []const u8 {
        for (self.list) |rename| {
            if (std.mem.eql(u8, rename.from, name)) return rename.to;
        }
        return name;
    }

    fn externOf(self: Renames, member: WorldExtern) Allocator.Error!WorldExtern {
        if (self.list.len == 0) return member;
        var renamed = member;
        renamed.ext.name = self.apply(member.ext.name);
        switch (member.ext.body) {
            .func => |f| renamed.ext.body = .{ .func = try self.func(f) },
            .value => |ty| renamed.ext.body = .{ .value = try self.typeRef(ty) },
            .plain, .inline_interface => {},
        }
        return renamed;
    }

    fn scopeItem(self: Renames, item: WorldScopeItem) Allocator.Error!WorldScopeItem {
        if (self.list.len == 0) return item;
        switch (item) {
            .type => |td| {
                var renamed = td;
                renamed.name = self.apply(td.name);
                renamed.body = switch (td.body) {
                    .record => |fields| .{ .record = blk: {
                        const out = try self.arena.dupe(wit.Field, fields);
                        for (out) |*field| field.ty = try self.typeRef(field.ty);
                        break :blk out;
                    } },
                    .variant => |cases| .{ .variant = blk: {
                        const out = try self.arena.dupe(wit.Case, cases);
                        for (out) |*case| {
                            if (case.ty) |ty| case.ty = try self.typeRef(ty);
                        }
                        break :blk out;
                    } },
                    .alias => |ty| .{ .alias = try self.typeRef(ty) },
                    .resource => |members| .{ .resource = blk: {
                        const out = try self.arena.dupe(wit.ResourceMember, members);
                        for (out) |*member| member.func = try self.func(member.func);
                        break :blk out;
                    } },
                    .@"enum", .flags => td.body,
                };
                return .{ .type = renamed };
            },
            .use => |u| {
                var renamed = u;
                renamed.local = self.apply(u.local);
                return .{ .use = renamed };
            },
        }
    }

    fn func(self: Renames, f: wit.Func) Allocator.Error!wit.Func {
        var renamed = f;
        const params = try self.arena.dupe(wit.Param, f.params);
        for (params) |*p| p.ty = try self.typeRef(p.ty);
        const results = try self.arena.dupe(wit.Param, f.results);
        for (results) |*p| p.ty = try self.typeRef(p.ty);
        renamed.params = params;
        renamed.results = results;
        return renamed;
    }

    fn typeRef(self: Renames, ty: wit.TypeRef) Allocator.Error!wit.TypeRef {
        return .{ .kind = switch (ty.kind) {
            .list => |elem| .{ .list = try self.typeRefPtr(elem) },
            .list_fixed => |fixed| .{ .list_fixed = .{ .elem = try self.typeRefPtr(fixed.elem), .len = fixed.len } },
            .option => |inner| .{ .option = try self.typeRefPtr(inner) },
            .result => |res| .{ .result = .{
                .ok = if (res.ok) |ok| try self.typeRefPtr(ok) else null,
                .err = if (res.err) |err| try self.typeRefPtr(err) else null,
            } },
            .tuple => |items| .{ .tuple = blk: {
                const out = try self.arena.alloc(wit.TypeRef, items.len);
                for (out, items) |*o, item| o.* = try self.typeRef(item);
                break :blk out;
            } },
            .map => |entry| .{ .map = try self.typeRefPtr(entry) },
            .stream => |payload| .{ .stream = if (payload) |p| try self.typeRefPtr(p) else null },
            .future => |payload| .{ .future = if (payload) |p| try self.typeRefPtr(p) else null },
            .own => |res| .{ .own = self.apply(res) },
            .borrow => |res| .{ .borrow = self.apply(res) },
            .named => |n| .{ .named = self.apply(n) },
            else => ty.kind,
        } };
    }

    fn typeRefPtr(self: Renames, ty: *const wit.TypeRef) Allocator.Error!*const wit.TypeRef {
        const out = try self.arena.create(wit.TypeRef);
        out.* = try self.typeRef(ty.*);
        return out;
    }
};

/// Hands out the top-level names of the generated file, and the members of the user's `wit_exports`.
/// WIT keeps interfaces, imports, exports and world types apart, but they all end up in one Zig file once `-`, `:` and `/` turn into `_`.
/// The first one to ask for a name gets it, and later ones get `__2`, `__3` and so on.
/// No WIT name can contain `__`, so a suffixed name never takes a real one.
const Names = struct {
    arena: Allocator,
    file: NameSet = .{},
    exports: NameSet = .{},
    /// Namespace of each interface the world uses, in file order.
    interfaces: std.AutoArrayHashMapUnmanaged(*const wit.Interface, Namespace) = .empty,
    /// Zig names of world-level types and `use` items, by WIT name.
    world_types: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Names of the `_result` and parameter aliases of exported functions.
    aliases: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Name of the struct holding world-level function imports.
    imports: []const u8 = "imports",

    const Namespace = struct { pkg: *const wit.Package, name: []const u8 };

    const NameSet = struct {
        taken: std.StringHashMapUnmanaged(void) = .empty,

        fn claim(self: *NameSet, arena: Allocator, natural: []const u8) Allocator.Error![]const u8 {
            var name = natural;
            var n: usize = 2;
            while ((try self.taken.getOrPut(arena, name)).found_existing) : (n += 1) {
                name = try std.fmt.allocPrint(arena, "{s}__{d}", .{ natural, n });
            }
            return name;
        }
    };

    fn claim(self: *Names, wit_name: []const u8) Allocator.Error![]const u8 {
        return self.file.claim(self.arena, try snakeNameAlloc(self.arena, wit_name));
    }

    fn iface(self: *const Names, i: *const wit.Interface) []const u8 {
        return self.interfaces.get(i).?.name;
    }

    fn addInterface(self: *Names, pkg: *const wit.Package, i: *const wit.Interface) Allocator.Error!void {
        const id = try std.fmt.allocPrint(self.arena, "{s}:{s}/{s}", .{ pkg.namespace, pkg.name, i.name });
        try self.interfaces.put(self.arena, i, .{ .pkg = pkg, .name = try self.claim(id) });
    }

    /// Pick every name that's known before writing starts, in a fixed order.
    fn assign(self: *Names, root: *const wit.Package, flat: *const FlatWorld) Error!void {
        _ = try self.claim("cabi_realloc");
        // The host finds exported functions by name, so those names can't move.
        var func_imports = false;
        for (flat.externs) |item| {
            if (item.ext.body != .func) continue;
            if (item.ext.kind == .import) func_imports = true;
            if (item.ext.kind == .import or item.ext.body.func.is_async) continue;
            // The linear memory is exported as `memory` too, and wasm-tools can't encode both either.
            if (std.mem.eql(u8, item.ext.name, "memory")) return Error.ReservedExportName;
            if (nameNeedsEscape(item.ext.name)) continue;
            _ = try self.claim(item.ext.name);
            _ = try self.claim(try std.fmt.allocPrint(self.arena, "cabi_post_{s}", .{item.ext.name}));
        }
        if (func_imports) self.imports = try self.claim("imports");

        var used: std.AutoHashMapUnmanaged(*const wit.Interface, void) = .empty;
        for (flat.used) |lookup| try used.put(self.arena, lookup.iface, {});
        for (root.interfaces) |*i| {
            if (used.contains(i)) try self.addInterface(root, i);
        }
        for (root.deps) |*dep| {
            for (dep.interfaces) |*i| {
                if (used.contains(i)) try self.addInterface(dep, i);
            }
        }

        // Imports go first, so they keep the plain name when an export has the same one.
        for ([_]wit.ExternKind{ .import, .@"export" }) |kind| {
            for (flat.externs) |*item| {
                if (item.ext.kind != kind) continue;
                switch (item.ext.body) {
                    .plain => {
                        const lookup = item.iface.?;
                        item.namespace = if (item.ext.named and kind == .import) try self.claim(item.ext.name) else self.iface(lookup.iface);
                        item.wasm_name = if (item.ext.named) item.ext.name else try fullInterfaceName(self.arena, lookup.pkg.*, lookup.iface.name);
                    },
                    .inline_interface => {
                        item.namespace = try self.claim(item.ext.name);
                        item.wasm_name = item.ext.name;
                    },
                    .func, .value => {},
                }
            }
        }

        // Exported interfaces use their short name, unless two of them share it.
        // Then both use their full id.
        for (flat.externs) |*item| {
            if (item.ext.kind != .@"export") continue;
            const wanted = switch (item.ext.body) {
                .plain => if (item.ext.named)
                    item.ext.name
                else if (sharesInterfaceName(flat.externs, item.iface.?.iface))
                    item.namespace
                else
                    item.iface.?.iface.name,
                else => item.ext.name,
            };
            item.local = try self.exports.claim(self.arena, try snakeNameAlloc(self.arena, wanted));
        }

        for (flat.scope) |item| try self.world_types.put(self.arena, item.name(), try self.claim(item.name()));
    }

    fn alias(self: *Names, fn_prefix: []const u8, part: AliasPart) Error![]const u8 {
        const key = switch (part) {
            .result => try std.fmt.allocPrint(self.arena, "{s}\x00", .{fn_prefix}),
            .param => |p| try std.fmt.allocPrint(self.arena, "{s}\x00{s}", .{ fn_prefix, p }),
        };
        const slot = try self.aliases.getOrPut(self.arena, key);
        if (!slot.found_existing) {
            var natural: std.Io.Writer.Allocating = .init(self.arena);
            try zigSanitizeIdent(&natural.writer, fn_prefix);
            switch (part) {
                .result => try natural.writer.writeAll("_result"),
                .param => |p| {
                    try natural.writer.writeAll("_");
                    try zigSanitizeIdent(&natural.writer, p);
                },
            }
            slot.value_ptr.* = try self.file.claim(self.arena, try natural.toOwnedSlice());
        }
        return slot.value_ptr.*;
    }
};

const AliasPart = union(enum) { result, param: []const u8 };

fn sharesInterfaceName(externs: []const WorldExtern, i: *const wit.Interface) bool {
    for (externs) |item| {
        if (item.ext.kind != .@"export" or item.ext.body != .plain or item.ext.named) continue;
        const other = item.iface.?.iface;
        if (other != i and std.mem.eql(u8, other.name, i.name)) return true;
    }
    return false;
}

/// `wasi:http/types@0.2.0` becomes `wasi_http_types`, `my-type` becomes `my_type`.
fn snakeNameAlloc(allocator: Allocator, wit_name: []const u8) Allocator.Error![]u8 {
    const end = std.mem.indexOfScalar(u8, wit_name, '@') orelse wit_name.len;
    const name = try allocator.dupe(u8, wit_name[0..end]);
    for (name) |*c| switch (c.*) {
        '-', ':', '/' => c.* = '_',
        else => {},
    };
    return name;
}

/// Write the name of a `_result` or parameter alias of an exported function.
/// `fn_prefix` is the function's `wit_exports` path, like `run` or `handler.handle`.
fn emitAliasName(w: *std.Io.Writer, r: *Resolver, fn_prefix: []const u8, part: AliasPart) Error!void {
    try zigIdent(w, try r.names.alias(fn_prefix, part));
}

/// Emit the per-resource exports the canonical ABI expects:
///
///   * `<iface>#[constructor]<res>`  → returns an i32 rep
///   * `<iface>#[method]<res>.<m>`   → takes rep as first param
///   * `<iface>#[static]<res>.<m>`   → no implicit rep
///   * `<iface>#[dtor]<res>`         → called when an owned handle is dropped
///
/// The user implements each as `wit_exports.<iface>.<res>.<m>(...)`.
/// The rep is whatever the constructor returns (commonly a `*T`),
/// reinterpreted as an i32 on the way out.
fn emitResourceExports(w: *std.Io.Writer, r: *Resolver, iface_zig_name: []const u8, wasm_iface: []const u8, res_name: []const u8, members: []const wit.ResourceMember) Error!void {
    const iface_name = iface_zig_name;
    const gpa_top = std.heap.page_allocator;

    // Declare the canonical-ABI handle-table helpers as imports from
    // the matching `[export]<iface>` module. The constructor calls
    // `[resource-new]<T>(rep)` to register a new handle; the dtor is
    // wired by wit-component from the `[dtor]<res>` export emitted
    // below and so does not need an `@extern` import here.
    {
        const lib = try std.fmt.allocPrint(gpa_top, "[export]{s}", .{wasm_iface});
        defer gpa_top.free(lib);
        const new_name = try std.fmt.allocPrint(gpa_top, "[resource-new]{s}", .{res_name});
        defer gpa_top.free(new_name);
        try w.print("const @\"_resource_new_{s}#{s}\"", .{ wasm_iface, res_name });
        try w.writeAll(" = @extern(*const fn (i32) callconv(.c) i32, .{");
        try w.print(" .name = \"{s}\", .library_name = \"{s}\" ", .{ new_name, lib });
        try w.writeAll("});\n");
    }

    const gpa = std.heap.page_allocator;
    for (members) |m| {
        const f = m.func;
        if (f.results.len > 1) return Error.Unsupported;
        var flat_params: std.ArrayList(CoreType) = .empty;
        defer flat_params.deinit(gpa);
        if (m.kind == .method) try flat_params.append(gpa, .i32); // self rep
        for (f.params) |p| try flattenType(&flat_params, gpa, r, p.ty);

        var flat_results: std.ArrayList(CoreType) = .empty;
        defer flat_results.deinit(gpa);
        if (m.kind == .constructor) {
            try flat_results.append(gpa, .i32);
        } else if (f.results.len == 1) {
            try flattenType(&flat_results, gpa, r, f.results[0].ty);
        }

        const tag = switch (m.kind) {
            .constructor => "[constructor]",
            .method => "[method]",
            .static => "[static]",
        };

        // Build the canonical export name.
        var name_buf: std.ArrayList(u8) = .empty;
        defer name_buf.deinit(gpa);
        try name_buf.appendSlice(gpa, wasm_iface);
        try name_buf.append(gpa, '#');
        try name_buf.appendSlice(gpa, tag);
        try name_buf.appendSlice(gpa, res_name);
        if (m.kind != .constructor) {
            try name_buf.append(gpa, '.');
            try name_buf.appendSlice(gpa, f.name);
        }
        const wasm_name = name_buf.items;

        try w.writeAll("export fn ");
        try zigExportIdent(w, wasm_name);
        try w.writeAll("(");
        const indirect_results = flat_results.items.len > 1;
        const indirect_params = flat_params.items.len > 16;
        if (indirect_params) {
            try w.writeAll("_args_ptr: i32");
        } else {
            for (flat_params.items, 0..) |t, i| {
                if (i != 0) try w.writeAll(", ");
                try w.print("_f{d}: {s}", .{ i, t.zigName() });
            }
        }
        try w.writeAll(") ");
        if (indirect_results) {
            try w.writeAll("i32");
        } else if (flat_results.items.len == 0) {
            try w.writeAll("void");
        } else {
            try w.writeAll(flat_results.items[0].zigName());
        }
        try w.writeAll(" {\n");
        try w.writeAll("    _realloc_state.enterTask();\n");

        if (indirect_params) {
            try w.writeAll("    const _args_base: usize = @intCast(@as(u32, @bitCast(_args_ptr)));\n");
            var offset: u32 = 0;
            if (m.kind == .method) {
                try w.writeAll("    const _self: *_exports.");
                try zigIdent(w, iface_name);
                try w.writeAll(".");
                try zigIdent(w, res_name);
                try w.writeAll(".State = @ptrFromInt(@as(usize, @intCast(@as(u32, @bitCast(@as(*const i32, @ptrFromInt(_args_base + 0)).*)))));\n");
                offset = 4;
            }
            for (f.params) |p| {
                const pl = try layoutOf(r, p.ty);
                offset = alignTo(offset, pl.@"align");
                try emitLiftedParam(w, r, null, p, .{ .memory = .{ .base = "_args_base", .offset = offset } });
                offset += pl.size;
            }
        } else {
            var arg_start: usize = 0;
            if (m.kind == .method) {
                try w.writeAll("    const _self: *_exports.");
                try zigIdent(w, iface_name);
                try w.writeAll(".");
                try zigIdent(w, res_name);
                try w.writeAll(".State = @ptrFromInt(@as(usize, @intCast(@as(u32, @bitCast(_f0)))));\n");
                arg_start = 1;
            }
            var slot: usize = arg_start;
            for (f.params) |p| {
                try emitLiftedParam(w, r, null, p, .{ .flat = .{ .slots = flat_params.items, .slot = &slot } });
            }
        }

        if (m.kind == .constructor) {
            try w.writeAll("    const _result = _exports.");
            try zigIdent(w, iface_name);
            try w.writeAll(".");
            try zigIdent(w, res_name);
            try w.writeAll(".constructor(");
            for (f.params, 0..) |p, i| {
                if (i != 0) try w.writeAll(", ");
                try emitParamName(w, p.name);
            }
            try w.writeAll(");\n");
            try emitParamBorrowDrops(w, r, f.params);
            // Constructors have no post-return hook and retain no arena data,
            // so release the task here.
            try w.writeAll("    const _rep: i32 = @bitCast(@as(u32, @intCast(@intFromPtr(_result))));\n");
            try w.print("    const _handle = @\"_resource_new_{s}#{s}\"", .{ wasm_iface, res_name });
            try w.writeAll(".*(_rep);\n");
            try w.writeAll("    _realloc_state.exitTask();\n");
            try w.writeAll("    return _handle;\n");
        } else {
            try w.writeAll("    ");
            if (f.results.len != 0) try w.writeAll("const _result = ");
            try w.writeAll("_exports.");
            try zigIdent(w, iface_name);
            try w.writeAll(".");
            try zigIdent(w, res_name);
            try w.writeAll(".");
            try zigIdent(w, f.name);
            try w.writeAll("(");
            if (m.kind == .method) {
                try w.writeAll("_self");
                if (f.params.len != 0) try w.writeAll(", ");
            }
            for (f.params, 0..) |p, i| {
                if (i != 0) try w.writeAll(", ");
                try emitParamName(w, p.name);
            }
            try w.writeAll(");\n");
            try emitParamBorrowDrops(w, r, f.params);
            if (f.results.len != 0) {
                if (flat_results.items.len == 0) {
                    try w.writeAll("    _ = _result;\n");
                } else if (!indirect_results) {
                    try w.writeAll("    return ");
                    try emitLowerDirect(w, r, f.results[0].ty, "_result");
                    try w.writeAll(";\n");
                } else {
                    const ret_buf = try retareaNameAlloc(gpa, wasm_name);
                    defer gpa.free(ret_buf);
                    try emitStoreMem(w, r, f.results[0].ty, "_result", ret_buf, 0);
                    try w.writeAll("    return @bitCast(@as(u32, @intCast(");
                    try w.writeAll(ret_buf);
                    try w.writeAll(")));\n");
                }
            }
        }
        try w.writeAll("}\n\n");

        if (m.kind != .constructor) {
            try emitRetareaAndPostReturn(w, r, wasm_name, f.results, indirect_results, flat_results.items);
        }
    }

    // The runtime passes the resource's rep to this destructor.
    try w.writeAll("export fn ");
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try buf.appendSlice(gpa, wasm_iface);
        try buf.append(gpa, '#');
        try buf.appendSlice(gpa, "[dtor]");
        try buf.appendSlice(gpa, res_name);
        try zigExportIdent(w, buf.items);
    }
    try w.writeAll("(_f0: i32) void {\n");
    try w.writeAll("    const _Impl = _exports.");
    try zigIdent(w, iface_name);
    try w.writeAll(".");
    try zigIdent(w, res_name);
    try w.writeAll(";\n");
    try w.writeAll("    if (@hasDecl(_Impl, \"destructor\")) {\n");
    try w.writeAll("        _Impl.destructor(@as(*_Impl.State, @ptrFromInt(@as(usize, @intCast(@as(u32, @bitCast(_f0)))))));\n");
    try w.writeAll("    }\n");
    try w.writeAll("}\n\n");
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

test "codegen smoke" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:adder@0.1.0;
        \\world adder {
        \\  export add: func(a: u32, b: u32) -> u32;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "export fn add(_f0: i32, _f1: i32) i32") != null);
    try testing.expect(std.mem.indexOf(u8, src, "cabi_realloc") != null);
}

test "codegen record + variant + option + result" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  record point { x: s32, y: s32 }
        \\  variant outcome { good, bad(string) }
        \\  export move: func(p: point) -> point;
        \\  export classify: func(n: s32) -> outcome;
        \\  export find: func(id: u32) -> option<string>;
        \\  export try-it: func(n: u32) -> result<string, u32>;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "pub const point = struct {") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub const outcome = union(enum)") != null);
    try testing.expect(std.mem.indexOf(u8, src, "export fn move(_f0: i32, _f1: i32) i32") != null);
    try testing.expect(std.mem.indexOf(u8, src, "export fn classify(_f0: i32) i32") != null);
}

test "import lowers option<string> and result<u32, u32> params" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  import set-name: func(value: option<string>);
        \\  import classify: func(r: result<u32, u32>);
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "if (_a_value == null) 0 else 1") != null);
    try testing.expect(std.mem.indexOf(u8, src, "if (_a_value) |_v") != null);
    try testing.expect(std.mem.indexOf(u8, src, "@intFromEnum(_a_r)") != null);
    try testing.expect(std.mem.indexOf(u8, src, "switch (_a_r)") != null);
}

test "import of an interface with a resource generates wrappers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface counters {
        \\  resource counter {
        \\    constructor(initial: u32);
        \\    increment: func();
        \\    get: func() -> u32;
        \\  }
        \\}
        \\world w {
        \\  import counters;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "pub const demo_x_counters = struct {") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub const counter = struct {") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub fn new(_a_initial: u32) _types.counter") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub fn increment(_self: _types.counter)") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub fn get(_self: _types.counter) u32") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub fn drop(_self: _types.counter) void") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".name = \"[constructor]counter\"") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".name = \"[method]counter.increment\"") != null);
}

test "multi-package WIT: block-form deps are parsed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:main@0.1.0;
        \\world w {
        \\  import wasi:io/streams@0.2.6;
        \\}
        \\package wasi:io@0.2.6 {
        \\  interface streams {
        \\    resource input-stream {
        \\      read: func(n: u64) -> list<u8>;
        \\    }
        \\  }
        \\  interface poll {
        \\    resource pollable {
        \\      block: func();
        \\    }
        \\  }
        \\}
    );
    try testing.expectEqualStrings("demo", pkg.namespace);
    try testing.expectEqualStrings("main", pkg.name);
    try testing.expectEqual(@as(usize, 1), pkg.deps.len);
    try testing.expectEqualStrings("wasi", pkg.deps[0].namespace);
    try testing.expectEqualStrings("io", pkg.deps[0].name);
    try testing.expectEqual(@as(usize, 2), pkg.deps[0].interfaces.len);
}

test "import variant param lowers via switch expression" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  variant scheme { HTTP, HTTPS, other(string) }
        \\  import set-scheme: func(s: option<scheme>);
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "if (_a_s == null) 0 else 1") != null);
    try testing.expect(std.mem.indexOf(u8, src, "switch (_v") != null);
}

test "import with >16 flat params uses indirect-param area" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  import sum-many: func(
        \\    a0: u32, a1: u32, a2: u32, a3: u32, a4: u32, a5: u32, a6: u32,
        \\    a7: u32, a8: u32, a9: u32, a10: u32, a11: u32, a12: u32,
        \\    a13: u32, a14: u32, a15: u32, a16: u32,
        \\  ) -> u32;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // The extern signature collapses to a single i32 (args ptr) when
    // >16 flat params, with one trailing i32 result slot.
    try testing.expect(std.mem.indexOf(u8, src, "_argsarea") != null);
    try testing.expect(std.mem.indexOf(u8, src, "@extern(*const fn (i32) callconv(.c) i32") != null);
}

test "doc comments propagate to generated bindings" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface counters {
        \\  /// A monotonic counter resource.
        \\  resource counter {
        \\    /// Construct a fresh counter at zero.
        \\    constructor();
        \\    /// Increment by one.
        \\    increment: func();
        \\  }
        \\}
        \\world w {
        \\  import counters;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "/// A monotonic counter resource.") != null);
    try testing.expect(std.mem.indexOf(u8, src, "/// Increment by one.") != null);
}

test "exported resource method with composite return emits retarea + post-return" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface cache {
        \\  resource entry {
        \\    constructor();
        \\    fetch: func() -> result<string, u32>;
        \\  }
        \\}
        \\world w {
        \\  export cache;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // The fetch method returns result<string, u32> which flattens to
    // 3 flat slots (disc + ptr + len) so it goes through the indirect
    // path with a static retarea and a post-return hook.
    try testing.expect(std.mem.indexOf(u8, src, "_retarea_demo") != null);
    try testing.expect(std.mem.indexOf(u8, src, "cabi_post_demo") != null);
    try testing.expect(std.mem.indexOf(u8, src, "realloc_state.enterTask()") != null);
    try testing.expect(std.mem.indexOf(u8, src, "realloc_state.exitTask()") != null);
}

test "fixed-length list (list<T, N>) lifts to [N]T and round-trips memory" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface i {
        \\  bag: func(xs: list<u32, 4>) -> list<u32, 4>;
        \\  by-record: func(r: rec) -> rec;
        \\  record rec { tag: u8, xs: list<u16, 3> }
        \\}
        \\world w {
        \\  import i;
        \\  export i;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "[4]u32") != null);
    try testing.expect(std.mem.indexOf(u8, src, "[3]u16") != null);
    try testing.expect(std.mem.indexOf(u8, src, "Error.Unsupported") == null);
}

test "resource method with >16 flat params uses indirect-param area on both sides" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface big {
        \\  resource thing {
        \\    constructor();
        \\    take: func(
        \\      a0: u32, a1: u32, a2: u32, a3: u32, a4: u32, a5: u32, a6: u32,
        \\      a7: u32, a8: u32, a9: u32, a10: u32, a11: u32, a12: u32,
        \\      a13: u32, a14: u32, a15: u32, a16: u32,
        \\    );
        \\  }
        \\}
        \\world w {
        \\  import big;
        \\  export big;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "@extern(*const fn (i32) callconv(.c) void") != null);
    try testing.expect(std.mem.indexOf(u8, src, "_argsarea") != null);
    try testing.expect(std.mem.indexOf(u8, src, "_args_ptr: i32") != null);
    try testing.expect(std.mem.indexOf(u8, src, "_args_base") != null);
}

test "async export emits [async-lift]/[callback]/[task-return] trio" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface kit {
        \\  delay: async func(value: u32) -> u32;
        \\}
        \\world w {
        \\  export kit;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "@\"[async-lift]demo:x/kit@0.1.0#delay\"") != null);
    try testing.expect(std.mem.indexOf(u8, src, "@\"[callback][async-lift]demo:x/kit@0.1.0#delay\"") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".name = \"[task-return]delay\", .library_name = \"[export]demo:x/kit@0.1.0\"") != null);
    // The callback chains back through async_cleanup so multi-step
    // producers can re-schedule themselves from inside the cleanup,
    // and the task's arena share is only released on EXIT.
    try testing.expect(std.mem.indexOf(u8, src, "_ = _abi.async_cleanup.run();") != null);
    try testing.expect(std.mem.indexOf(u8, src, "const _outcome = _abi.async_cleanup.lift_outcome();") != null);
    try testing.expect(std.mem.indexOf(u8, src, "if (_outcome == 0) _realloc_state.exitTask();") != null);
}

test "async export emits typed state-machine dispatch and taskReturn thunk" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface kit {
        \\  greet: async func(name: string) -> u32;
        \\}
        \\world w {
        \\  export kit;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // Typed taskReturn thunk emitted as a free function so the user
    // can hand its address to a `*const fn(R) void` parameter.
    try testing.expect(std.mem.indexOf(u8, src, "fn _task_return_helper_demo_x_kit_0_1_0_greet(_value: u32) void") != null);
    // The [async-lift] dispatches on the user's export shape at comptime.
    try testing.expect(std.mem.indexOf(u8, src, "if (comptime @typeInfo(@TypeOf(_exports.kit.greet)) == .type)") != null);
    try testing.expect(std.mem.indexOf(u8, src, "_Sm.start(_state, &_task_return_helper_demo_x_kit_0_1_0_greet, _a_name)") != null);
    // Step dispatch: .exit frees + EXIT, .yield -> 1, .wait -> WAIT(set).
    try testing.expect(std.mem.indexOf(u8, src, ".exit => {") != null);
    try testing.expect(std.mem.indexOf(u8, src, "_Slots.free();") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".yield => return 1,") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".wait => |_set| return @as(i32, @bitCast(@as(u32, 2) | (_set << 4))),") != null);
    // The [callback] dispatches via Sm.step with the lifted event triple.
    try testing.expect(std.mem.indexOf(u8, src, "_Sm.step(_state, @as(_abi.Event, @enumFromInt") != null);
}

test "async export with void result emits zero-param taskReturn thunk" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  export tick: async func();
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "fn _task_return_helper_tick() void {") != null);
    try testing.expect(std.mem.indexOf(u8, src, "_task_return_tick.*();") != null);
}

test "async import emits [async-lower] extern and SubtaskResult drive" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  import fetch: async func(url: string) -> u32;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, ".name = \"[async-lower]fetch\"") != null);
    try testing.expect(std.mem.indexOf(u8, src, "abi.SubtaskResult.unpack") != null);
    try testing.expect(std.mem.indexOf(u8, src, "abi.WaitableSet.init()") != null);
}

test "sync import with stream/future signature emits per-function intrinsics" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface io {
        \\  pipe: func() -> tuple<stream<u8>, future<result<_, string>>>;
        \\}
        \\world w {
        \\  import io;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // WASI 0.3 returns stream/future handles from *sync* functions
    // (`read-via-stream` and friends), so the per-function canon
    // intrinsics cannot be gated on `async func`.
    try testing.expect(std.mem.indexOf(u8, src, "pub const intrinsics_pipe = struct {") != null);
    try testing.expect(std.mem.indexOf(u8, src, "extern \"demo:x/io@0.1.0\" fn @\"[stream-new-0]pipe\"()") != null);
    try testing.expect(std.mem.indexOf(u8, src, "extern \"demo:x/io@0.1.0\" fn @\"[future-read-1]pipe\"(") != null);
    // Compound payloads expose the canonical element layout plus
    // lift/lower so callers can use readRaw/writeRaw buffers.
    try testing.expect(std.mem.indexOf(u8, src, "pub fn readRaw(_handle: _abi.Future, _ptr: usize) _abi.CopyOutcome {") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub fn lift(_base: usize) T {") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub fn lower(_value: T, _base: usize) void {") != null);
}

test "resource method with stream result emits member intrinsics" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface fsx {
        \\  resource node {
        \\    tap: func() -> stream<u8>;
        \\  }
        \\}
        \\world w {
        \\  import fsx;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // The canon intrinsic link name suffixes the full member name.
    try testing.expect(std.mem.indexOf(u8, src, "pub const intrinsics_tap = struct {") != null);
    try testing.expect(std.mem.indexOf(u8, src, "extern \"demo:x/fsx@0.1.0\" fn @\"[stream-new-0][method]node.tap\"()") != null);
    try testing.expect(std.mem.indexOf(u8, src, "extern \"demo:x/fsx@0.1.0\" fn @\"[stream-drop-writable-0][method]node.tap\"(") != null);
}

test "async export with void result has zero-param task.return" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  export ping: async func();
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "@\"[async-lift]ping\"") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".name = \"[task-return]ping\", .library_name = \"[export]$root\"") != null);
}

test "async export with compound result lowers task.return as flat params" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface deps {
        \\  variant fault { none, detail(string) }
        \\  resource thing;
        \\}
        \\interface kit {
        \\  use deps.{fault, thing};
        \\  poke: async func(t: thing) -> result<thing, fault>;
        \\}
        \\world w {
        \\  import deps;
        \\  export kit;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // task.return lowers the result like call *parameters*
    // (flatten_functype(result as params, [])): up to MAX_FLAT_PARAMS=16
    // flat values, not the 1-flat-then-retarea rule used for sync
    // results. result<thing, fault> flattens to 4 core values.
    try testing.expect(std.mem.indexOf(u8, src, "const _task_return_demo_x_kit_0_1_0_poke = @extern(*const fn (i32, i32, i32, i32) callconv(.c) void") != null);
    try testing.expect(std.mem.indexOf(u8, src, "_task_return_demo_x_kit_0_1_0_poke.*(_p0, _p1, _p2, _p3);") != null);
    // The typed taskReturn thunk takes the emitted `<prefix>_result`
    // alias, not a synthesized `<prefix>__value` that nothing defines.
    try testing.expect(std.mem.indexOf(u8, src, "fn _task_return_helper_demo_x_kit_0_1_0_poke(_value: kit_poke_result) void") != null);
    try testing.expect(std.mem.indexOf(u8, src, "__value") == null);
    // File-scope cabi glue must reference `use`d cross-interface types
    // through the source interface's struct — the exporting interface
    // has no struct of its own at file scope.
    try testing.expect(std.mem.indexOf(u8, src, "const _T_a_t = _root.demo_x_deps.types.thing;") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub const kit_poke_result = union(enum) { ok: _root.demo_x_deps.types.thing, err: _root.demo_x_deps.types.fault };") != null);
}

test "nested variant store lowering uses unique captures" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface kit {
        \\  variant fault { none, detail(string) }
        \\  grab: func() -> result<string, fault>;
        \\}
        \\world w {
        \\  export kit;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // The sync export spills result<string, fault> to a retarea via
    // emitStoreMem. The nested `.err` arm switches on the variant
    // inside the result capture — both captures must be distinct
    // `_vN` names or Zig rejects the shadowing.
    try testing.expect(std.mem.indexOf(u8, src, "|_pl|") == null);
}

test "list<T,N> projected to single flat slot in variant case lowers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // variant has a 1-slot case with a u32 payload and a multi-slot
    // case with list<u32,2>. The join produces 2 slots; lowering the
    // .quad arm needs to project a `[2]u32` value into slots {disc, 0, 1}.
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  variant pair { single(u32), quad(list<u32, 2>) }
        \\  import emit: func(p: pair);
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // The projection of the [2]u32 payload into slot 1 should index [1] —
    // the second element of the fixed list.
    try testing.expect(std.mem.indexOf(u8, src, "Error.Unsupported") == null);
    // Sanity: a switch over the variant must reference both cases.
    try testing.expect(std.mem.indexOf(u8, src, ".single") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".quad") != null);
}

test "export returning flags / enum / alias-of-primitive lowers correctly" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface i {
        \\  flags perms { read, write, exec }
        \\  enum color { red, green, blue }
        \\  type status-code = u16;
        \\  make-perms: func() -> perms;
        \\  pick-color: func() -> color;
        \\  status: func() -> status-code;
        \\}
        \\world w {
        \\  export i;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // Flags lowered through packed-struct bitCast, NOT intFromEnum.
    try testing.expect(std.mem.indexOf(u8, src, "@as(u8, @bitCast(_result))") != null);
    // Enum lowered with intFromEnum cast through u32.
    try testing.expect(std.mem.indexOf(u8, src, "@as(u32, @intFromEnum(_result))") != null);
    // Alias-of-u16 follows the alias chain; lowers like a u16 (intCast via u32).
    try testing.expect(std.mem.indexOf(u8, src, "@as(u32, _result)") != null);
    try testing.expect(std.mem.indexOf(u8, src, "Error.Unsupported") == null);
}

test "f32/u32 variant joins to i32 with bit-level reinterpret on both sides" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  variant mix { flt(f32), num(u32) }
        \\  import send: func(m: mix);
        \\  export make: func(m: mix) -> mix;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // Spec join(f32, i32) == i32, so the lowered import takes (i32, i32).
    try testing.expect(std.mem.indexOf(u8, src, "@extern(*const fn (i32, i32) callconv(.c) void") != null);
    // Lowering the f32 case reinterprets its bits into the i32 slot.
    try testing.expect(std.mem.indexOf(u8, src, ".flt => |_v0| @as(i32, @bitCast(_v0))") != null);
    // The export lifts with the matching (i32, i32) core signature and
    // decodes the f32 case from the joined i32 slot.
    try testing.expect(std.mem.indexOf(u8, src, "export fn make(_f0: i32, _f1: i32) i32") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".{ .flt = @as(f32, @bitCast(_f1)) }") != null);
}

test "u32/u64 and f64/u64 variant joins coerce through i64" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  variant widths { small(u32), big(u64) }
        \\  variant mix64 { dbl(f64), num(u64) }
        \\  export pick: func(m: widths);
        \\  export echo64: func(m: mix64) -> mix64;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // Lifting the u32 case out of the joined i64 slot wraps to the low
    // 32 bits per the spec's CoerceValueIter.
    try testing.expect(std.mem.indexOf(u8, src, "export fn pick(_f0: i32, _f1: i64) void") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".small = @as(u32, @bitCast(@as(i32, @truncate(_f1))))") != null);
    // f64 in an i64 slot round-trips via bit reinterpretation.
    try testing.expect(std.mem.indexOf(u8, src, ".dbl = @as(f64, @bitCast(_f1))") != null);
}

test "list of records lifts and lowers element-wise through the canonical layout" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  record rec { a: u8, b: u32 }
        \\  import give: func(xs: list<rec>);
        \\  export take: func(xs: list<rec>, ns: list<u32>) -> u32;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // The aggregate element must never be pointer-punned — Zig's
    // automatic struct layout differs from the canonical layout.
    try testing.expect(std.mem.indexOf(u8, src, "@as([*]const @typeInfo(_T_a_xs).pointer.child, @ptrFromInt") == null);
    // Lift copies into a Zig array allocated from the realloc arena.
    try testing.expect(std.mem.indexOf(u8, src, "@ptrCast(@alignCast(cabi_realloc(null, 0, @alignOf(_LT_") != null);
    // Lower stores each element into a canonical buffer.
    try testing.expect(std.mem.indexOf(u8, src, "blk_ls_") != null);
    // Scalar elements keep the zero-copy pun.
    try testing.expect(std.mem.indexOf(u8, src, "@as([*]const @typeInfo(_T_a_ns).pointer.child, @ptrFromInt") != null);
}

test "exported resource emits the [dtor] destructor export" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface cache {
        \\  resource entry {
        \\    constructor();
        \\  }
        \\}
        \\world w {
        \\  export cache;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // wit-component only wires `[dtor]<res>` as the resource
    // destructor; `[resource-drop]` is the import for dropping
    // handles, never an export name.
    try testing.expect(std.mem.indexOf(u8, src, "export fn @\"demo:x/cache@0.1.0#[dtor]entry\"") != null);
    try testing.expect(std.mem.indexOf(u8, src, "#[resource-drop]entry") == null);
    // The constructor retires its task share inline (no post-return).
    try testing.expect(std.mem.indexOf(u8, src, "realloc_state.exitTask();\n    return _handle;") != null);
}

test "import wrappers lift single-flat small ints, char, and named types" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  record wrapper { x: u32 }
        \\  variant plain { a, b }
        \\  import geta: func() -> u8;
        \\  import getb: func() -> s8;
        \\  import getc: func() -> char;
        \\  import loadw: func() -> wrapper;
        \\  import loadp: func() -> plain;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "return @as(u8, @truncate(@as(u32, @bitCast(_f0))));") != null);
    try testing.expect(std.mem.indexOf(u8, src, "return @as(i8, @truncate(_f0));") != null);
    try testing.expect(std.mem.indexOf(u8, src, "return _abi.liftChar(@as(u32, @bitCast(_f0)));") != null);
    // Single-flat record: field-wise lift, not @enumFromInt garbage.
    try testing.expect(std.mem.indexOf(u8, src, "return .{ .x = @as(u32, @bitCast(_f0)) };") != null);
    // Payload-less variant: discriminant switch with a trap arm.
    try testing.expect(std.mem.indexOf(u8, src, "0 => .{ .a = {} }, 1 => .{ .b = {} }, else => _abi.trap()") != null);
}

test "single-flat record and payload-less variant export results lower directly" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  record wrapper { x: u32 }
        \\  variant plain { a, b }
        \\  export getw: func() -> wrapper;
        \\  export getp: func() -> plain;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "return @as(i32, @bitCast(@as(u32, _result.x)));") != null);
    try testing.expect(std.mem.indexOf(u8, src, "return @as(i32, switch (_result) { .a => 0, .b => 1, });") != null);
}

test "zero-flat empty-record results are constructed/discarded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  record empty {}
        \\  import loade: func() -> empty;
        \\  export gete: func() -> empty;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // The extern returns void; the wrapper constructs the empty value.
    try testing.expect(std.mem.indexOf(u8, src, "return .{  };") != null);
    // The export discards the result — nothing to lower.
    try testing.expect(std.mem.indexOf(u8, src, "_ = _result;") != null);
    try testing.expect(std.mem.indexOf(u8, src, "export fn gete() void") != null);
}

test "char and enum lifts validate through abi helpers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  enum color { red, green, blue }
        \\  export shift: func(c: char) -> color;
        \\  import back: func(c: char) -> color;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // Export param: char validated on the flat lift path.
    try testing.expect(std.mem.indexOf(u8, src, "const _a_c: _T_a_c = _abi.liftChar(@as(u32, @bitCast(_f0)));") != null);
    // Import result: enum discriminant validated against the case count.
    try testing.expect(std.mem.indexOf(u8, src, "return _abi.liftEnum(color, @as(u32, @bitCast(_f0)));") != null);
}

test "sync exports pair enterTask with the post-return exitTask" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  export greet: func(name: string) -> string;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "export fn greet(_f0: i32, _f1: i32) i32 {\n    _realloc_state.enterTask();") != null);
    try testing.expect(std.mem.indexOf(u8, src, "realloc_state.exitTask();\n}") != null);
    try testing.expect(std.mem.indexOf(u8, src, "realloc_state.reset()") == null);
}

test "map codegen despecializes to list<tuple<K, V>>" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  import feed: func(votes: map<string, u32>);
        \\  export tally: func(votes: map<string, u32>) -> map<string, u32>;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "votes: []const struct { []const u8, u32 }") != null);
    // Pairs are not punnable, so both directions go element-wise with
    // the canonical 12-byte stride of tuple<string, u32>.
    try testing.expect(std.mem.indexOf(u8, src, "* 12") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".@\"0\".ptr") != null);
    // The import lowers ptr+len like any list.
    try testing.expect(std.mem.indexOf(u8, src, "@extern(*const fn (i32, i32) callconv(.c) void") != null);

    // The map layout is the list layout.
    var names: Names = .{ .arena = testing.allocator };
    var resolver: Resolver = .{ .gpa = testing.allocator, .names = &names };
    defer resolver.deinit();
    const pair = pkg.worlds[0].externs[1].body.func.params[0].ty.kind.map;
    const l = try layoutOf(&resolver, .{ .kind = .{ .map = pair } });
    try testing.expectEqual(@as(u32, 8), l.size);
    try testing.expectEqual(@as(u32, 4), l.@"align");
}

test "plain-named interface imports bind under the plain name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface store {
        \\  get: func(key: string) -> option<string>;
        \\}
        \\world w {
        \\  @external-id("user-db-prod:region-a")
        \\  import users: store;
        \\  import catalog: store;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // Each import gets its own namespace, and the core import module
    // is the plain name, not the full interface id.
    try testing.expect(std.mem.indexOf(u8, src, "pub const users = struct {") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub const catalog = struct {") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".library_name = \"users\"") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".library_name = \"catalog\"") != null);
    try testing.expect(std.mem.indexOf(u8, src, "demo:x/store") == null);
}

test "plain-named interface exports bind under the plain name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface store {
        \\  get: func(key: string) -> option<string>;
        \\}
        \\world w {
        \\  export handler: store;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // Export names and the user-facing dispatch both use the plain name.
    try testing.expect(std.mem.indexOf(u8, src, "export fn @\"handler#get\"") != null);
    try testing.expect(std.mem.indexOf(u8, src, "exports.handler.get") != null);
    try testing.expect(std.mem.indexOf(u8, src, "demo:x/store") == null);
}

test "export-only interfaces get a types struct and qualified refs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface geo {
        \\  record point { x: s32, y: s32 }
        \\  dist: func(p: point) -> u32;
        \\}
        \\world w1 { export geo; }
        \\world w2 { export mapper: geo; }
    );
    for (pkg.worlds) |wld| {
        const src = try generateWorld(testing.allocator, pkg, wld, .{});
        defer testing.allocator.free(src);
        // The interface is not imported, so the thunks need a
        // types-only struct and fully qualified refs.
        try testing.expect(std.mem.indexOf(u8, src, "pub const demo_x_geo = struct {") != null);
        try testing.expect(std.mem.indexOf(u8, src, "demo_x_geo.types.point") != null);
        try testing.expect(std.mem.indexOf(u8, src, " types.point") == null);
    }
}

test "use sources of emitted structs are emitted transitively" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\interface deps {
        \\  record item { x: u32 }
        \\}
        \\interface api {
        \\  use deps.{item};
        \\  get: func() -> item;
        \\}
        \\world w1 { export api; }
        \\world w2 { import client: api; }
    );
    for (pkg.worlds) |wld| {
        const src = try generateWorld(testing.allocator, pkg, wld, .{});
        defer testing.allocator.free(src);
        // The alias references `demo_x_deps`, so that struct must
        // exist even though `deps` is neither imported nor exported.
        try testing.expect(std.mem.indexOf(u8, src, "= _root.demo_x_deps.types.item;") != null);
        try testing.expect(std.mem.indexOf(u8, src, "pub const demo_x_deps = struct {") != null);
    }
}

test "use chains resolve fields in their defining interface" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:scope;
        \\interface source {
        \\  type word = u64;
        \\  record value { tag: u8, number: word }
        \\}
        \\interface middle { use source.{value as renamed}; }
        \\interface target {
        \\  use middle.{renamed as payload};
        \\  type word = u8;
        \\}
    );
    var names: Names = .{ .arena = arena.allocator() };
    var resolver: Resolver = .{ .gpa = testing.allocator, .names = &names };
    defer resolver.deinit();
    for (pkg.interfaces) |*iface| {
        try names.addInterface(&pkg, iface);
        for (iface.types) |td| try resolver.addWithPrefix(names.iface(iface), td);
    }
    try registerUseAliases(&resolver, &pkg);
    resolver.type_scope = "demo_scope_target";
    const ty: wit.TypeRef = .{ .kind = .{ .named = "payload" } };
    try testing.expectEqual(Layout{ .size = 16, .@"align" = 8 }, try layoutOf(&resolver, ty));
    var flat: std.ArrayList(CoreType) = .empty;
    defer flat.deinit(testing.allocator);
    try flattenType(&flat, testing.allocator, &resolver, ty);
    try testing.expectEqualSlices(CoreType, &.{ .i32, .i64 }, flat.items);
    try testing.expectEqualStrings("demo_scope_target", resolver.type_scope);
    try testing.expectEqual(Layout{ .size = 1, .@"align" = 1 }, try layoutNamed(&resolver, "word"));
    // A missing local type must not bind to an unrelated interface.
    try testing.expectError(Error.UnknownType, layoutNamed(&resolver, "value"));
}

test "stream and future indices preserve nested and repeated occurrences" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:indices;
        \\world w {
        \\  type nested = stream<future<u64>>;
        \\  export f: async func(a: nested, b: nested) -> stream<u32>;
        \\}
    );
    var names: Names = .{ .arena = testing.allocator };
    var resolver: Resolver = .{ .gpa = testing.allocator, .names = &names };
    defer resolver.deinit();
    for (pkg.worlds[0].types) |td| try resolver.add(td);
    var occurrences = try findStreamFutureOccurrences(testing.allocator, &resolver, pkg.worlds[0].externs[0].body.func);
    defer occurrences.deinit(testing.allocator);
    try testing.expectEqual(5, occurrences.items.len);
    for (occurrences.items, 0..) |occurrence, i| try testing.expectEqual(i, occurrence.index);
    try testing.expectEqual(.future, occurrences.items[0].kind);
    try testing.expectEqual(.stream, occurrences.items[1].kind);
    try testing.expectEqual(.future, occurrences.items[2].kind);
    try testing.expectEqual(.stream, occurrences.items[3].kind);
    try testing.expectEqual(.u32, occurrences.items[4].payload.?.kind);
}

test "canonical memory layout matches spec" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:x@0.1.0;
        \\world w {
        \\  record r1 { a: u8, b: u32 }
        \\  variant v1 { none, some(u32) }
        \\}
    );
    var names: Names = .{ .arena = testing.allocator };
    var resolver: Resolver = .{ .gpa = testing.allocator, .names = &names };
    defer resolver.deinit();
    for (pkg.worlds[0].types) |t| try resolver.add(t);
    // r1: u8(off 0, sz 1) + 3-byte pad + u32(off 4, sz 4) => size 8, align 4.
    const r1_layout = try layoutOf(&resolver, .{ .kind = .{ .named = "r1" } });
    try testing.expectEqual(@as(u32, 8), r1_layout.size);
    try testing.expectEqual(@as(u32, 4), r1_layout.@"align");
    // v1: disc(u8, off 0) + 3-byte pad + payload(u32, off 4) => size 8, align 4.
    const v1_layout = try layoutOf(&resolver, .{ .kind = .{ .named = "v1" } });
    try testing.expectEqual(@as(u32, 8), v1_layout.size);
    try testing.expectEqual(@as(u32, 4), v1_layout.@"align");
}

test "kebab names that become C-ABI primitives stay escaped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package demo:prim;
        \\interface k {
        \\  record c-int { c-long: u32, %opaque: u8 }
        \\  c-char: func(v: c-int) -> c-int;
        \\}
        \\world w { export k; }
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    // Both the declaration and every reference need the escape, or Zig
    // rejects the file with "name shadows primitive".
    try testing.expect(std.mem.indexOf(u8, src, "pub const @\"c_int\" = struct {") != null);
    try testing.expect(std.mem.indexOf(u8, src, "@\"c_long\": u32") != null);
    try testing.expect(std.mem.indexOf(u8, src, "@\"opaque\": u8") != null);
    try testing.expect(std.mem.indexOf(u8, src, "demo_prim_k.types.@\"c_int\"") != null);
    try testing.expect(std.mem.indexOf(u8, src, "exports.k.@\"c_char\"(") != null);
    // Names that need no escape must not gain one.
    try testing.expect(std.mem.indexOf(u8, src, "@\"demo_prim_k\"") == null);
}

test "own-resource borrows resolve to the export that receives them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package test:two;
        \\interface i {
        \\  resource r { constructor(v: u32); }
        \\  look: func(x: borrow<r>) -> u32;
        \\}
        \\world w {
        \\  export first: i;
        \\  export second: i;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    const second = std.mem.indexOf(u8, src, "export fn @\"second#look\"").?;
    try testing.expect(std.mem.indexOf(u8, src[second..], "const _T_a_x = *_exports.second.r.State;") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub const resources_first = struct {") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub const resources_second = struct {") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".library_name = \"[export]second\"") != null);
}

test "a resource named types keeps its helpers unambiguous" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package test:tys;
        \\interface i {
        \\  resource types { constructor(); get: func() -> u32; }
        \\}
        \\world w {
        \\  import i;
        \\  export i;
        \\}
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    try testing.expect(std.mem.indexOf(u8, src, "pub fn drop(_self: _types.types)") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub fn get(_self: _types.types)") != null);
    try testing.expect(std.mem.indexOf(u8, src, "self: types.types") == null);
}

test "intrinsics namespaces follow WIT names and never meet escaped members" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(),
        \\package test:intr;
        \\interface i {
        \\  resource r {
        \\    constructor(s: stream<u8>);
        \\    new: static func() -> stream<u8>;
        \\    drop: func() -> stream<u8>;
        \\    intrinsics-drop: func();
        \\  }
        \\}
        \\world w { import i; }
    );
    const src = try generateWorld(testing.allocator, pkg, pkg.worlds[0], .{});
    defer testing.allocator.free(src);
    for ([_][]const u8{
        "pub const intrinsics_constructor = struct {",
        "pub const intrinsics_new = struct {",
        "pub const intrinsics_drop = struct {",
        "pub fn new_() _abi.Stream {",
        "pub fn drop_(_self: _types.r) _abi.Stream {",
        "pub fn intrinsics_drop_(_self: _types.r) void {",
    }) |needle| try testing.expect(std.mem.indexOf(u8, src, needle) != null);
}

/// Run the checks `zig ast-check` does, which catch duplicate and shadowed names.
fn expectAstCheckClean(src: []const u8) !void {
    const source = try testing.allocator.dupeSentinel(u8, src, 0);
    defer testing.allocator.free(source);
    var tree = try std.zig.Ast.parse(testing.allocator, source, .{});
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(0, tree.errors.len);
    var zir = try std.zig.AstGen.generate(testing.allocator, tree);
    defer zir.deinit(testing.allocator);
    try testing.expect(!zir.hasCompileErrors());
}

/// Generate bindings for the world called `demo`, and check that they would compile.
fn generateDemo(wit_src: []const u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pkg = try wit.parse(arena.allocator(), wit_src);
    const world = for (pkg.worlds) |world| {
        if (std.mem.eql(u8, world.name, "demo")) break world;
    } else return error.TestUnexpectedResult;
    const src = try generateWorld(testing.allocator, pkg, world, .{});
    errdefer testing.allocator.free(src);
    try expectAstCheckClean(src);
    return src;
}

const BindingsCase = struct { wit: []const u8, has: []const []const u8, lacks: []const []const u8 = &.{} };

fn expectBindings(cases: []const BindingsCase) !void {
    for (cases) |case| {
        const src = try generateDemo(case.wit);
        defer testing.allocator.free(src);
        for (case.has) |needle| try testing.expect(std.mem.indexOf(u8, src, needle) != null);
        for (case.lacks) |needle| try testing.expect(std.mem.indexOf(u8, src, needle) == null);
    }
}

test "world flattening" {
    try expectBindings(&.{
        // Renamed copies of one world, sharing an interface import.
        .{
            .wit =
            \\package t:root;
            \\interface settings { get: func() -> u32; }
            \\world base { import settings; export value: func() -> u32; }
            \\world left { include base with { value as left-value } }
            \\world right { include base with { value as right-value } }
            \\world demo { include left; include right; }
            ,
            .has = &.{ "export fn @\"left-value\"", "export fn @\"right-value\"", "pub const t_root_settings = struct" },
        },
        // Includes that reach through dependency packages.
        .{
            .wit =
            \\package t:root;
            \\world demo { include t:middle/common; include t:base/inline; }
            \\package t:middle { world common { include t:base/common; } }
            \\package t:base {
            \\  interface logger { write: func(); }
            \\  interface types { type num = u32; }
            \\  world common { type count = u32; export value: func() -> count; export logger; }
            \\  world inline { import cfg: interface { use types.{num}; get: func() -> num; } }
            \\}
            ,
            .has = &.{ "pub const count = u32;", "export fn value() i32", "export fn @\"t:base/logger#write\"", "pub fn get() _root.t_base_types.types.num" },
        },
        // The version an include names wins over other versions in the file.
        .{
            .wit =
            \\package t:root;
            \\world demo { include t:lib/base@2.0.0; }
            \\package t:lib@1.0.0 { interface log { type level = u32; write: func(level: level); } world base { import log; } }
            \\package t:lib@2.0.0 { interface log { type level = u8; write: func(level: level); } world base { import log; } }
            ,
            .has = &.{ "\"t:lib/log@2.0.0\"", "pub const level = u8;" },
            .lacks = &.{ "@1.0.0", "pub const level = u32;" },
        },
        // An empty `use` of another version doesn't pull that version in.
        .{
            .wit =
            \\package t:root;
            \\world demo { use t:lib/data@1.0.0.{}; import t:lib/data@2.0.0; }
            \\package t:lib@1.0.0 { interface data { type num = u32; } }
            \\package t:lib@2.0.0 { interface data { type num = u64; get: func() -> num; } }
            ,
            .has = &.{"pub const num = u64;"},
            .lacks = &.{"pub const num = u32;"},
        },
        .{
            .wit =
            \\package t:main;
            \\use t:lib/log@2.0.0 as l;
            \\use data as local;
            \\use base as base-alias;
            \\interface data { get: func() -> u32; }
            \\world base { export answer: func() -> u32; }
            \\world demo { import l; import local; include base-alias; }
            \\package t:lib@2.0.0 { interface log { write: func(msg: string, level: u8); } }
            ,
            .has = &.{ "pub const t_lib_log = struct", "\"t:lib/log@2.0.0\"", "pub const t_main_data = struct", "export fn answer() i32" },
        },
        .{
            .wit =
            \\package t:root;
            \\interface types { type count = u64; }
            \\world base { type number = u64; use types.{count}; export get: func() -> number; export total: func() -> count; }
            \\world demo { type number = u32; include base with { number as big-number, count as big-count } }
            ,
            .has = &.{ "pub const number = u32;", "pub const big_number = u64;", "pub const big_count = _root.t_root_types.types.count;", "export fn get() i64", "export fn total() i64" },
        },
        .{
            .wit =
            \\package t:root;
            \\use t:lib/data as d;
            \\interface api { use d.{num}; get: func() -> num; }
            \\world demo {
            \\  import api;
            \\  import cfg: interface { use d.{num}; put: func(n: num); }
            \\  use d.{num};
            \\  export run: func(n: num);
            \\}
            \\package t:lib { interface data { type num = u64; } }
            ,
            .has = &.{ "pub const num = _root.t_lib_data.types.num;", "export fn run(_f0: i64) void" },
        },
    });
}

test "repeated includes are merged at every level" {
    var wit_src: std.Io.Writer.Allocating = .init(testing.allocator);
    defer wit_src.deinit();
    const w = &wit_src.writer;
    try w.writeAll("package t:root;\ninterface api { get: func(); }\nworld w0 { import api; }\n");
    for (1..40) |i| try w.print("world w{d} {{ include w{d}; include w{d}; }}\n", .{ i, i - 1, i - 1 });
    try w.writeAll("world demo { include w39; include w39; }\n");
    testing.allocator.free(try generateDemo(wit_src.written()));
}

test "worlds that cannot be flattened are rejected" {
    for ([_]struct { Error, []const u8 }{
        .{ Error.UnknownWorld, "package t:a; world demo { include t:absent/common; }" },
        .{ Error.UnknownInterface, "package t:a; world demo { import absent; }" },
        .{
            Error.UnknownInterface,
            \\package t:a;
            \\world demo { import api: interface { use t:lib/data@2.0.0.{num}; get: func() -> num; } }
            \\package t:lib@1.0.0 { interface data { type num = u32; } }
        },
        .{ Error.IncludeCycle, "package t:a; world demo { include demo; }" },
        .{
            Error.DuplicateName,
            \\package t:a;
            \\world base { export value: func() -> u32; }
            \\world left { include base; }
            \\world right { include base; }
            \\world demo { include left; include right; }
        },
        .{ Error.DuplicateName, "package t:a; world base { type number = u64; } world demo { type number = u32; include base; }" },
        .{
            Error.VersionConflict,
            \\package t:a;
            \\world demo { import t:lib/log@1.0.0; include t:lib/base@2.0.0; }
            \\package t:lib@1.0.0 { interface log { write: func(); } }
            \\package t:lib@2.0.0 { interface log { write: func(); } world base { import log; } }
        },
        .{
            Error.VersionConflict,
            \\package t:a;
            \\world demo {
            \\  import new: interface { use t:lib/data@2.0.0.{num}; get: func() -> num; }
            \\  import old: interface { use t:lib/data@1.0.0.{num}; get: func() -> num; }
            \\}
            \\package t:lib@1.0.0 { interface data { type num = u32; } }
            \\package t:lib@2.0.0 { interface data { type num = u64; } }
        },
        .{ Error.ReservedExportName, "package t:a; world demo { export memory: func() -> u32; }" },
    }) |case| {
        try testing.expectError(case[0], generateDemo(case[1]));
    }
}

test "generated names never collide or shadow each other" {
    try expectBindings(&.{
        // Interface ids, kebab names and `imports` that all want the same Zig name.
        .{
            .wit =
            \\package t:root;
            \\world demo {
            \\  import t-dep-api: interface { put: func(); }
            \\  import t:dep/api;
            \\  import imports: interface { put: func(); }
            \\  import get: func();
            \\  import a:b-c/d;
            \\  import a:b/c-d;
            \\  import api: interface { type number = u32; get: func() -> number; }
            \\  export api: interface { type number = u64; put: func() -> number; }
            \\}
            \\package t:dep { interface api { get: func(); } }
            \\package a:b-c { interface d { f: func() -> u64; } }
            \\package a:b { interface c-d { g: func() -> u32; } }
            ,
            .has = &.{
                "pub const t_dep_api = struct", "pub const t_dep_api__2 = struct",
                "pub const imports = struct",   "pub const imports__2 = struct",
                "pub const a_b_c_d = struct",   "pub const a_b_c_d__2 = struct",
                "pub const api = struct",       "pub const api__2 = struct",
                "export fn @\"api#put\"() i64", "_exports.api.put()",
            },
        },
        // Exports whose `wit_exports` names, aliases or task-return helpers would clash.
        .{
            .wit =
            \\package t:root;
            \\world demo {
            \\  export t:a/api;
            \\  export t:b/api;
            \\  export foo-bar: func(x: option<u32>);
            \\  export foo: interface { bar: func(x: option<u64>); }
            \\  export baz-qux: async func();
            \\  export baz: interface { qux: async func(); }
            \\  export c: func(int: option<u32>);
            \\}
            \\package t:a { interface api { get: func() -> option<u32>; } }
            \\package t:b { interface api { get: func() -> option<u64>; } }
            ,
            .has = &.{
                "pub const t_a_api_get_result = ?u32;", "pub const t_b_api_get_result = ?u64;",
                "_exports.t_a_api.get()",               "_exports.t_b_api.get()",
                "pub const foo_bar_x = ?u32;",          "pub const foo_bar_x__2 = ?u64;",
                "fn _task_return_helper_baz_qux(",      "fn _task_return_helper_baz_qux__2(",
                "pub const @\"c_int\" = ?u32;",
            },
        },
        // World types named like the generator's own parameters, locals, symbols and aliases.
        .{
            .wit =
            \\package t:root;
            \\interface api {
            \\  resource handle { value: func() -> u32; }
            \\  resource thing { f0: func() -> u32; handle: func() -> stream<u32>; packed: func() -> stream<u32>; }
            \\  buf: func() -> stream<u8>;
            \\  dst: func() -> future<u32>;
            \\}
            \\world demo {
            \\  import api;
            \\  type p0 = u64;
            \\  type alignment = u32;
            \\  type self = u8;
            \\  type state = u8;
            \\  type value = u8;
            \\  type n = u8;
            \\  type ptr = u8;
            \\  type ends = u8;
            \\  type packed-val = u8;
            \\  type go = u64;
            \\  type cabi-post-go = u32;
            \\  type get-result = u8;
            \\  type intrinsics-numbers = u32;
            \\  export run: func(x: p0) -> alignment;
            \\  export go: func() -> go;
            \\  export get: func(%result: option<u32>) -> option<get-result>;
            \\  export numbers: async func() -> stream<u32>;
            \\}
            ,
            .has = &.{
                "pub const p0 = u64;",                    "export fn run(_f0: i64) i32",
                "pub const go__2 = u64;",                 "pub const cabi_post_go__2 = u32;",
                "export fn go() i64",                     "pub const get_result = u8;",
                "pub const get_result__2 = ?get_result;", "pub const get_result__3 = ?u32;",
                "pub const intrinsics_numbers = u32;",    "pub const intrinsics_numbers__2 = struct",
            },
        },
    });
}
