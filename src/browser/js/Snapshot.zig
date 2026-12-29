// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("js.zig");
const Temporal = @import("Temporal.zig");
const WasmStreaming = @import("WasmStreaming.zig");
const bridge = @import("bridge.zig");
const reflect = @import("../reflect.zig");

// Not ideal, but its children have special constructor rules (can be extended
// can't be instantiated). And rather than coming up with a generic definition
// for this one case, we just hardcode it.
const HtmlElement = @import("../webapi/element/Html.zig");

const v8 = js.v8;
const log = lp.log;
const JsApis = bridge.JsApis;
const PageJsApis = bridge.PageJsApis;
const SharedWorkerJsApis = bridge.SharedWorkerJsApis;
const ServiceWorkerJsApis = bridge.ServiceWorkerJsApis;
const DedicatedWorkerJsApis = bridge.DedicatedWorkerJsApis;

const Snapshot = @This();

const Caller = @import("Caller.zig");
const TaggedOpaque = @import("TaggedOpaque.zig");
const TrustedScript = @import("../webapi/TrustedTypes.zig").TrustedScript;

const Realm = enum {
    window,
    worker,

    fn asExposed(comptime self: Realm) Caller.Function.Opts.Exposed {
        return switch (self) {
            .window => .window,
            .worker => .worker,
        };
    }
};

const embedded_snapshot_blob = if (lp.build_config.snapshot_path) |path| @embedFile(path) else "";

// When creating our Snapshot, we use local function templates for every Zig type.
// You cannot, from what I can tell, create persisted FunctionTemplates at
// snapshot creation time. But you can embed those templates (or any other v8
// Data) so that it's available to contexts created from the snapshot. This is
// the starting index of those function templates, which we can extract. At
// creation time, in debug, we assert that this is actually a consecutive integer
// sequence
data_start: usize,

// The snapshot data (v8.StartupData is a ptr to the data and len).
startup_data: v8.StartupData,

// V8 doesn't know how to serialize external references, and pretty much any hook
// into Zig is an external reference (e.g. every accessor and function callback).
// When we create the snapshot, we give it an array with the address of every
// external reference. When we load the snapshot, we need to give it the same
// array with the exact same number of entries in the same order (but, of course
// cross-process, the value (address) might be different).
external_references: *const ExternalReferences,

// Track whether this snapshot owns its data (was created in-process)
// If false, the data points into embedded_snapshot_blob and will not be freed
owns_data: bool = false,

pub fn load() !Snapshot {
    if (comptime embedded_snapshot_blob.len > 0) {
        return loadEmbedded();
    }
    return create();
}

fn loadEmbedded() !Snapshot {
    // Binary format: [data_start: usize][blob data]
    const min_size = @sizeOf(usize) + 1000;
    if (embedded_snapshot_blob.len < min_size) {
        // our blob should be in the MB, this is just a quick sanity check
        return error.InvalidSnapshot;
    }

    const data_start = std.mem.readInt(usize, embedded_snapshot_blob[0..@sizeOf(usize)], .little);
    const blob = embedded_snapshot_blob[@sizeOf(usize)..];

    const startup_data = v8.StartupData{ .data = blob.ptr, .raw_size = @intCast(blob.len) };
    if (!v8.v8__StartupData__IsValid(startup_data)) {
        return error.InvalidSnapshot;
    }

    return .{
        .owns_data = false,
        .data_start = data_start,
        .startup_data = startup_data,
        .external_references = collectExternalReferences(),
    };
}

pub fn deinit(self: Snapshot) void {
    // Only free if we own the data (was created in-process)
    if (self.owns_data) {
        // V8 allocated this with `new char[]`, so we need to use the C++ delete[] operator
        v8.v8__StartupData__DELETE(self.startup_data.data);
    }
}

pub fn write(self: Snapshot, writer: *std.Io.Writer) !void {
    if (!self.isValid()) {
        return error.InvalidSnapshot;
    }

    try writer.writeInt(usize, self.data_start, .little);
    try writer.writeAll(self.startup_data.data[0..@intCast(self.startup_data.raw_size)]);
}

pub fn fromEmbedded(self: Snapshot) bool {
    // if the snapshot comes from the embedFile, then it'll be flagged as not
    // owning (aka, not needing to free) the data.
    return self.owns_data == false;
}

fn isValid(self: Snapshot) bool {
    return v8.v8__StartupData__IsValid(self.startup_data);
}

pub fn create() !Snapshot {
    const external_references = collectExternalReferences();

    var params: v8.CreateParams = undefined;
    v8.v8__Isolate__CreateParams__CONSTRUCT(&params);
    params.array_buffer_allocator = v8.v8__ArrayBuffer__Allocator__NewDefaultAllocator(4 * 1024 * 1024 * 1024);
    defer v8.v8__ArrayBuffer__Allocator__DELETE(params.array_buffer_allocator.?);
    params.external_references = external_references;

    const snapshot_creator = v8.v8__SnapshotCreator__CREATE(&params);
    defer v8.v8__SnapshotCreator__DESTRUCT(snapshot_creator);

    var data_start: usize = 0;
    const isolate = v8.v8__SnapshotCreator__getIsolate(snapshot_creator).?;
    defer v8.v8__Isolate__LowMemoryNotification(isolate);

    // WebAssembly.compileStreaming/instantiateStreaming are installed at
    // context genesis, and only if the isolate has a streaming callback. The
    // pointer is not serialized; the runtime isolate registers its own.
    v8.v8__Isolate__SetWasmStreamingCallback(isolate, WasmStreaming.callback);

    {
        // CreateBlob, which we'll call once everything is setup, MUST NOT
        // be called from an active HandleScope. Hence we have this scope to
        // clean it up before we call CreateBlob
        var handle_scope: v8.HandleScope = undefined;
        v8.v8__HandleScope__CONSTRUCT(&handle_scope, isolate);
        defer v8.v8__HandleScope__DESTRUCT(&handle_scope);

        // Create templates for ALL types (JsApis)
        var templates: [JsApis.len]*const v8.FunctionTemplate = undefined;
        inline for (JsApis, 0..) |JsApi, i| {
            @setEvalBranchQuota(10_000);
            templates[i] = generateConstructor(JsApi, isolate);
            attachClass(JsApi, isolate, templates[i]);
        }

        // Window's named properties object (HTML 7.2.2.3): what sits between
        // Window.prototype and EventTarget.prototype. Named access itself is
        // served by the global's interceptor (see createSnapshotContext).
        const window_properties = windowPropertiesTemplate(isolate);

        // Set up prototype chains BEFORE attaching properties
        inline for (JsApis, 0..) |JsApi, i| {
            if (comptime protoIndexLookup(JsApi)) |proto_index| {
                if (comptime JsApi == WindowJsApi) {
                    v8.v8__FunctionTemplate__Inherit(window_properties, templates[proto_index]);
                    v8.v8__FunctionTemplate__Inherit(templates[i], window_properties);
                } else {
                    v8.v8__FunctionTemplate__Inherit(templates[i], templates[proto_index]);
                }
            }
        }

        // Add ALL templates to snapshot (done once, in any context)
        // We need a context to call AddData, so create a temporary one
        {
            const temp_context = v8.v8__Context__New(isolate, null, null);
            v8.v8__Context__Enter(temp_context);
            defer v8.v8__Context__Exit(temp_context);

            var last_data_index: usize = 0;
            inline for (JsApis, 0..) |_, i| {
                @setEvalBranchQuota(10_000);
                const data_index = v8.v8__SnapshotCreator__AddData(snapshot_creator, @ptrCast(templates[i]));
                if (i == 0) {
                    data_start = data_index;
                    last_data_index = data_index;
                } else {
                    if (data_index != last_data_index + 1) {
                        return error.InvalidDataIndex;
                    }
                    last_data_index = data_index;
                }
            }

            // V8 requires a default context. We could probably make this our
            // Page context, but having both the Page and Worker context be
            // added via addContext makes things a little more consistent.
            v8.v8__SnapshotCreator__setDefaultContext(snapshot_creator, temp_context);
        }

        {
            const Window = @import("../webapi/Window.zig");
            const index = try createSnapshotContext(.window, &PageJsApis, Window.JsApi, isolate, snapshot_creator.?, &templates);
            std.debug.assert(index == 0);
        }

        {
            const DedicatedWorkerGlobalScope = @import("../webapi/DedicatedWorkerGlobalScope.zig");
            const index = try createSnapshotContext(.worker, &DedicatedWorkerJsApis, DedicatedWorkerGlobalScope.JsApi, isolate, snapshot_creator.?, &templates);
            std.debug.assert(index == 1);
        }

        {
            const SharedWorkerGlobalScope = @import("../webapi/SharedWorkerGlobalScope.zig");
            const index = try createSnapshotContext(.worker, &SharedWorkerJsApis, SharedWorkerGlobalScope.JsApi, isolate, snapshot_creator.?, &templates);
            std.debug.assert(index == 2);
        }

        {
            const ServiceWorkerGlobalScope = @import("../webapi/ServiceWorkerGlobalScope.zig");
            const index = try createSnapshotContext(.worker, &ServiceWorkerJsApis, ServiceWorkerGlobalScope.JsApi, isolate, snapshot_creator.?, &templates);
            std.debug.assert(index == 3);
        }
    }

    const blob = v8.v8__SnapshotCreator__createBlob(snapshot_creator, v8.kKeep);

    return .{
        .owns_data = true,
        .data_start = data_start,
        .startup_data = blob,
        .external_references = external_references,
    };
}

fn createSnapshotContext(
    comptime realm: Realm,
    comptime ContextApis: []const type,
    comptime GlobalScopeApi: type,
    isolate: *v8.Isolate,
    snapshot_creator: *v8.SnapshotCreator,
    templates: []*const v8.FunctionTemplate,
) !usize {
    // The global object is an instance of the [Global] interface itself, so
    // its [[Prototype]] is that interface's prototype object (window.constructor
    // is Window). attachClass put the interface's regular members on this
    // instance template rather than on the prototype, as Web IDL places them.
    const global_scope_index = comptime bridge.JsApiLookup.getId(GlobalScopeApi);
    const global_template = v8.v8__FunctionTemplate__InstanceTemplate(templates[global_scope_index]).?;
    v8.v8__ObjectTemplate__SetInternalFieldCount(global_template, comptime countInternalFields(GlobalScopeApi));

    // Set up named/indexed handlers for Window's global object (for named element access like window.myDiv)
    if (comptime std.mem.eql(u8, GlobalScopeApi.Meta.name, "Window")) {
        v8.v8__ObjectTemplate__SetNamedHandler(global_template, &.{
            .getter = bridge.unknownWindowPropertyCallback,
            .setter = null,
            .query = null,
            .deleter = null,
            .enumerator = null,
            .definer = null,
            .descriptor = null,
            .data = null,
            .flags = v8.kOnlyInterceptStrings | v8.kNonMasking,
        });
        const window_index = @import("../webapi/Window.zig").JsApi.index;
        v8.v8__ObjectTemplate__SetIndexedHandler(global_template, &.{
            .getter = window_index.getter,
            .setter = null,
            .query = window_index.query,
            .deleter = null,
            .enumerator = null,
            .definer = null,
            .descriptor = null,
            .data = null,
            .flags = 0,
        });
    }

    const context = v8.v8__Context__New(isolate, global_template, null);
    v8.v8__Context__Enter(context);
    defer v8.v8__Context__Exit(context);

    // Initialize embedder data to null so callbacks can detect snapshot creation
    v8.v8__Context__SetAlignedPointerInEmbedderData(context, 1, null);

    const global_obj = v8.v8__Context__Global(context);

    // Attach constructors for this context's APIs to the global, and for any
    // type with members tagged [Exposed=Window]/[Exposed=Worker], prune the
    // ones that don't match this realm from the per-context Func.prototype.
    const prototype_key = v8.v8__String__NewFromUtf8(isolate, "prototype", v8.kNormal, 9);
    const constructor_key = v8.v8__String__NewFromUtf8(isolate, "constructor", v8.kNormal, 11);

    inline for (ContextApis) |JsApi| {
        @setEvalBranchQuota(10_000);
        const template_index = comptime bridge.JsApiLookup.getId(JsApi);
        const func = v8.v8__FunctionTemplate__GetFunction(templates[template_index], context);
        if (comptime isNamespace(JsApi) == false and hasInterfaceObject(JsApi) == false) {
            // Web IDL: a [LegacyNoInterfaceObject] interface's prototype
            // object has no constructor property.
            if (v8.v8__Object__Get(@ptrCast(func), context, prototype_key)) |proto| {
                var deleted: v8.MaybeBool = undefined;
                v8.v8__Object__Delete(@ptrCast(proto), context, constructor_key, &deleted);
            }
        }
        if (@hasDecl(JsApi.Meta, "name") and comptime isNamespace(JsApi) == false and hasInterfaceObject(JsApi)) {
            const name = JsApi.Meta.name;
            const v8_class_name = v8.v8__String__NewFromUtf8(isolate, name.ptr, v8.kNormal, @intCast(name.len));
            var maybe_result: v8.MaybeBool = undefined;
            // Web IDL: interface objects on the global are non-enumerable.
            v8.v8__Object__DefineOwnProperty(global_obj, context, v8_class_name, func, v8.DontEnum, &maybe_result);

            if (@hasDecl(JsApi.Meta, "constructor_alias")) {
                const alias = JsApi.Meta.constructor_alias;
                const alias_func = generateLegacyFactoryFunction(JsApi, isolate, templates[template_index], func.?, context.?);
                const v8_alias_name = v8.v8__String__NewFromUtf8(isolate, alias.ptr, v8.kNormal, @intCast(alias.len));
                var maybe_alias_result: v8.MaybeBool = undefined;
                v8.v8__Object__DefineOwnProperty(global_obj, context, v8_alias_name, @ptrCast(alias_func), v8.DontEnum, &maybe_alias_result);
            }

            // Another name for the same interface object, as FeaturePolicy is
            // for PermissionsPolicy. Web IDL [LegacyWindowAlias]: Window only.
            if (comptime realm == .window and @hasDecl(JsApi.Meta, "global_alias")) {
                const alias = JsApi.Meta.global_alias;
                const v8_alias_name = v8.v8__String__NewFromUtf8(isolate, alias.ptr, v8.kNormal, @intCast(alias.len));
                var maybe_alias_result: v8.MaybeBool = undefined;
                v8.v8__Object__DefineOwnProperty(global_obj, context, v8_alias_name, func, v8.DontEnum, &maybe_alias_result);
            }
        }

        // WebIDL [Exposed=...] gating. Members are installed on the shared
        // FunctionTemplate by attachClass; here we delete the ones that don't
        // match this realm from the per-context Func.prototype.
        if (comptime hasGatedMember(JsApi)) {
            const func_obj: *const v8.Object = @ptrCast(func);
            if (v8.v8__Object__Get(func_obj, context, prototype_key)) |proto_handle| {
                const proto_obj: *const v8.Object = @ptrCast(proto_handle);
                inline for (@typeInfo(JsApi).@"struct".decl_names) |decl_name| {
                    const exposed = comptime memberExposed(@field(JsApi, decl_name));
                    if (comptime exposed != .both and exposed != realm.asExposed()) {
                        const name: [:0]const u8 = decl_name;
                        const name_v8 = v8.v8__String__NewFromUtf8(isolate, name.ptr, v8.kNormal, @intCast(name.len));
                        var maybe_deleted: v8.MaybeBool = undefined;
                        v8.v8__Object__Delete(proto_obj, context, name_v8, &maybe_deleted);
                    }
                }
            }
        }
    }

    try relinkIterators(isolate, context, templates);

    // V8's built-in console stays, holding its place among the global's keys:
    // Context.installConsole replaces its value with ours.

    // Set prototype chains on function objects
    // https://groups.google.com/g/v8-users/c/qAQQBmbi--8
    inline for (JsApis, 0..) |JsApi, i| {
        if (comptime protoIndexLookup(JsApi)) |proto_index| {
            const proto_func = v8.v8__FunctionTemplate__GetFunction(templates[proto_index], context);
            const proto_obj: *const v8.Object = @ptrCast(proto_func);

            const self_func = v8.v8__FunctionTemplate__GetFunction(templates[i], context);
            const self_obj: *const v8.Object = @ptrCast(self_func);

            var maybe_result: v8.MaybeBool = undefined;
            v8.v8__Object__SetPrototype(self_obj, context, proto_obj, &maybe_result);
        }
    }

    if (comptime GlobalScopeApi == WindowJsApi) {
        // The named properties object has no own string-keyed properties.
        const code_str = "delete Object.getPrototypeOf(Window.prototype).constructor";
        const code = v8.v8__String__NewFromUtf8(isolate, code_str.ptr, v8.kNormal, @intCast(code_str.len));
        const script = v8.v8__Script__Compile(context, code, null) orelse return error.ScriptCompileFailed;
        _ = v8.v8__Script__Run(script, context) orelse return error.ScriptRunFailed;
    }

    {
        // DOMException prototype setup
        const code_str = "DOMException.prototype.__proto__ = Error.prototype";
        const code = v8.v8__String__NewFromUtf8(isolate, code_str.ptr, v8.kNormal, @intCast(code_str.len));
        const script = v8.v8__Script__Compile(context, code, null) orelse return error.ScriptCompileFailed;
        _ = v8.v8__Script__Run(script, context) orelse return error.ScriptRunFailed;
    }

    inline for (JsApis) |JsApi| {
        if (comptime @hasDecl(JsApi.Meta, "constructor_after")) {
            const code_str = comptime lateMembersScript(JsApi);
            const code = v8.v8__String__NewFromUtf8(isolate, code_str.ptr, v8.kNormal, @intCast(code_str.len));
            const script = v8.v8__Script__Compile(context, code, null) orelse return error.ScriptCompileFailed;
            _ = v8.v8__Script__Run(script, context) orelse return error.ScriptRunFailed;
        }
    }

    {
        // Web IDL [Unscopable] members, as Blink lists them (sorted, on a
        // null-prototype object, its property read-only and non-enumerable).
        const code_str = "(function (g) { const add = (n, keys) => { const f = g[n]; if (typeof f !== 'function') return; " ++
            "const o = Object.create(null); for (const k of keys) o[k] = true; " ++
            "Object.defineProperty(f.prototype, Symbol.unscopables, { value: o, writable: false, enumerable: false, configurable: true }); }; " ++
            "const child = ['after', 'before', 'remove', 'replaceWith']; " ++
            "add('Element', ['after', 'append', 'before', 'prepend', 'remove', 'replaceChildren', 'replaceWith', 'slot']); " ++
            "add('CharacterData', child); add('DocumentType', child); " ++
            "add('Document', ['append', 'fullscreen', 'prepend', 'replaceChildren']); " ++
            "add('DocumentFragment', ['append', 'prepend', 'replaceChildren']); })(globalThis)";
        const code = v8.v8__String__NewFromUtf8(isolate, code_str.ptr, v8.kNormal, @intCast(code_str.len));
        const script = v8.v8__Script__Compile(context, code, null) orelse return error.ScriptCompileFailed;
        _ = v8.v8__Script__Run(script, context) orelse return error.ScriptRunFailed;
    }

    {
        const code_str = comptime iteratorScript();
        const code = v8.v8__String__NewFromUtf8(isolate, code_str.ptr, v8.kNormal, @intCast(code_str.len));
        const script = v8.v8__Script__Compile(context, code, null) orelse return error.ScriptCompileFailed;
        _ = v8.v8__Script__Run(script, context) orelse return error.ScriptRunFailed;
    }

    if (comptime GlobalScopeApi == WindowJsApi) {
        const code_str = comptime windowOrderScript();
        const code = v8.v8__String__NewFromUtf8(isolate, code_str.ptr, v8.kNormal, @intCast(code_str.len));
        const script = v8.v8__Script__Compile(context, code, null) orelse return error.ScriptCompileFailed;
        _ = v8.v8__Script__Run(script, context) orelse return error.ScriptRunFailed;
    }

    // Last, so that it is the global's last property: V8 adds WebAssembly
    // after the snapshot's ones to each new context, and Chrome's Temporal
    // sits just before it.
    try Temporal.install(isolate, context.?);

    return v8.v8__SnapshotCreator__AddContext(snapshot_creator, context);
}

fn iteratorTag(comptime JsApi: type) ?[]const u8 {
    return if (@hasDecl(JsApi.Meta, "iterator_tag")) JsApi.Meta.iterator_tag else null;
}

// Web IDL 3.7.10.1: an iterator prototype object inherits %IteratorPrototype%
// (%AsyncIteratorPrototype% for an async one), where for-of finds its
// @@iterator, and has no constructor.
fn relinkIterators(isolate: *v8.Isolate, context: anytype, templates: anytype) !void {
    const code_str = "[Object.getPrototypeOf(Object.getPrototypeOf([][Symbol.iterator]())), " ++
        "Object.getPrototypeOf(Object.getPrototypeOf(Object.getPrototypeOf((async function* () {})()))), " ++
        "Object.getPrototypeOf(new Set().values()), Object.getPrototypeOf(new Map().entries())]";
    const code = v8.v8__String__NewFromUtf8(isolate, code_str.ptr, v8.kNormal, @intCast(code_str.len));
    const script = v8.v8__Script__Compile(context, code, null) orelse return error.ScriptCompileFailed;
    const parents: *const v8.Object = @ptrCast(v8.v8__Script__Run(script, context) orelse return error.ScriptRunFailed);
    const prototype_key = v8.v8__String__NewFromUtf8(isolate, "prototype", v8.kNormal, 9);
    const constructor_key = v8.v8__String__NewFromUtf8(isolate, "constructor", v8.kNormal, 11);

    inline for (JsApis, 0..) |JsApi, i| {
        if (comptime @hasDecl(JsApi.Meta, "iterator_prototype")) {
            const parent = v8.v8__Object__GetIndex(parents, context, @backingInt(JsApi.Meta.iterator_prototype)) orelse return error.ScriptRunFailed;
            const func: *const v8.Object = @ptrCast(v8.v8__FunctionTemplate__GetFunction(templates[i], context));
            const proto: *const v8.Object = @ptrCast(v8.v8__Object__Get(func, context, prototype_key) orelse return error.ScriptRunFailed);
            var maybe_result: v8.MaybeBool = undefined;
            v8.v8__Object__SetPrototype(proto, context, parent, &maybe_result);
            v8.v8__Object__Delete(proto, context, constructor_key, &maybe_result);
        }
    }
}

// Makes each interface's iterators the functions Chrome's are (see
// iterator_aliases.zig): Array.prototype's for indexed collections, the
// prototype's own entries or values for pair iterators and setlikes. A member
// that exists keeps its attributes and its place among the keys; a missing
// @@iterator is added as Web IDL defines it. Interfaces this global lacks, or
// whose aliased member is missing, are skipped.
fn iteratorScript() [:0]const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        const aliases = @import("iterator_aliases.zig");
        const list = struct {
            fn of(names: []const []const u8) []const u8 {
                var out: []const u8 = "[";
                for (names, 0..) |name, i| {
                    out = out ++ (if (i == 0) "" else ",") ++ "\"" ++ name ++ "\"";
                }
                return out ++ "]";
            }
        }.of;
        const script = "(function (av, all, entries, values, asyncValues, asyncEntries) { const g = globalThis; const A = Array.prototype; " ++
            "const proto = (n) => { const d = Object.getOwnPropertyDescriptor(g, n); return d && typeof d.value === 'function' ? d.value.prototype : undefined; }; " ++
            "const own = (p, k) => { const d = Object.getOwnPropertyDescriptor(p, k); return d && d.value; }; " ++
            "const set = (p, k, v) => { if (typeof v !== 'function') return; if (Object.getOwnPropertyDescriptor(p, k)) Object.defineProperty(p, k, { value: v }); " ++
            "else Object.defineProperty(p, k, { value: v, writable: true, enumerable: false, configurable: true }); }; " ++
            "for (const n of av) { const p = proto(n); if (p) set(p, Symbol.iterator, A.values); } " ++
            "for (const n of all) { const p = proto(n); if (!p) continue; for (const k of ['entries', 'keys', 'values', 'forEach']) if (own(p, k)) set(p, k, A[k]); set(p, Symbol.iterator, A.values); } " ++
            "for (const n of entries) { const p = proto(n); if (p) set(p, Symbol.iterator, own(p, 'entries')); } " ++
            "for (const n of values) { const p = proto(n); if (p) set(p, Symbol.iterator, own(p, 'values')); } " ++
            "for (const n of asyncValues) { const p = proto(n); if (p) set(p, Symbol.asyncIterator, own(p, 'values')); } " ++
            "for (const n of asyncEntries) { const p = proto(n); if (p) set(p, Symbol.asyncIterator, own(p, 'entries')); } })" ++
            "(" ++ list(&aliases.array_values) ++ ", " ++ list(&aliases.array_all) ++ ", " ++ list(&aliases.entries) ++ ", " ++
            list(&aliases.values) ++ ", " ++ list(&aliases.async_values) ++ ", " ++ list(&aliases.async_entries) ++ ")";
        return script ++ "";
    }
}

// Lays the window global's own properties out in Chrome's order. V8's own
// globals (Object ... isNaN) come first in both; every later one is deleted and
// redefined in Chrome's order, which moves it to the end. CSS gets a
// placeholder for Context.installConsole to fill in place. Lightpanda's own
// extras follow Chrome's. Window's non-configurable attributes (window,
// document, location, top) were left configurable so they could move; they
// are sealed here.
fn windowOrderScript() [:0]const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        const order = @import("../webapi/generated_interfaces.zig").window_globals;
        var names: []const u8 = "";
        for (order) |name| {
            names = names ++ (if (names.len == 0) "" else ",") ++ "\"" ++ name ++ "\"";
        }
        var sealed: []const u8 = "";
        for (@typeInfo(WindowJsApi).@"struct".decl_names) |decl_name| {
            const value = @field(WindowJsApi, decl_name);
            if (@TypeOf(value) == bridge.Accessor and value.deletable == false) {
                sealed = sealed ++ (if (sealed.len == 0) "" else ",") ++ "\"" ++ decl_name ++ "\"";
            }
        }
        // A namespace of constants is a plain object: read-only, enumerable,
        // non-configurable members and its own toStringTag.
        var namespaces: []const u8 = "";
        for (@import("../webapi/generated_interfaces.zig").constant_namespaces) |ns| {
            var constants: []const u8 = "";
            for (ns.constants) |c| {
                constants = constants ++ std.fmt.comptimePrint("{s}[\"{s}\",{d}]", .{ if (constants.len == 0) "" else ",", c[0], c[1] });
            }
            namespaces = namespaces ++ (if (namespaces.len == 0) "" else ",") ++ "[\"" ++ ns.name ++ "\",[" ++ constants ++ "]]";
        }
        const script = "(function (order, sealed, namespaces) { const g = globalThis; " ++
            "Object.defineProperty(g, 'CSS', { value: undefined, writable: true, enumerable: false, configurable: true }); " ++
            "for (const [name, constants] of namespaces) { const o = {}; " ++
            "for (const [k, v] of constants) Object.defineProperty(o, k, { value: v, enumerable: true }); " ++
            "Object.defineProperty(o, Symbol.toStringTag, { value: name, configurable: true }); " ++
            "Object.defineProperty(g, name, { value: o, writable: true, configurable: true }); } " ++
            "const own = Object.getOwnPropertyNames(g); const known = new Set(order); " ++
            "const extra = own.slice(own.indexOf(order[0])).filter((k) => !known.has(k)); " ++
            "for (const k of order.concat(extra)) { const d = Object.getOwnPropertyDescriptor(g, k); " ++
            "if (d === undefined || !d.configurable) continue; delete g[k]; " ++
            "if (sealed.includes(k)) d.configurable = false; Object.defineProperty(g, k, d); } })" ++
            "([" ++ names ++ "], [" ++ sealed ++ "], [" ++ namespaces ++ "])";
        return script ++ "";
    }
}

// Blink installs a prototype's runtime-enabled members once the interface
// object exists, so they follow its `constructor` among the prototype's
// own keys. Meta.constructor_after names the member constructor follows;
// those declared after it are re-added in order, which moves them past it.
fn lateMembersScript(comptime JsApi: type) [:0]const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var names: []const u8 = "";
        var seen = false;
        for (@typeInfo(JsApi).@"struct".decl_names) |decl_name| {
            if (std.mem.eql(u8, decl_name, JsApi.Meta.constructor_after)) {
                seen = true;
                continue;
            }
            if (!seen) continue;
            const value = @field(JsApi, decl_name);
            const T = @TypeOf(value);
            const js_name: []const u8 = switch (T) {
                bridge.Accessor => if (value.static) continue else decl_name,
                bridge.Function => if (value.static) continue else (value.js_name orelse decl_name),
                else => continue,
            };
            names = names ++ (if (names.len == 0) "" else ",") ++ "\"" ++ js_name ++ "\"";
        }
        if (!seen) @compileError(JsApi.Meta.name ++ ": no member named " ++ JsApi.Meta.constructor_after);
        const script = "(function (P, names) { if (!P) return; for (const k of names) { " ++
            "const d = Object.getOwnPropertyDescriptor(P, k); if (d) { delete P[k]; Object.defineProperty(P, k, d); } } })" ++
            "(globalThis." ++ JsApi.Meta.name ++ " && globalThis." ++ JsApi.Meta.name ++ ".prototype, [" ++ names ++ "])";
        return script ++ "";
    }
}

fn hasGatedMember(comptime JsApi: type) bool {
    comptime {
        for (@typeInfo(JsApi).@"struct".decl_names) |decl_name| {
            if (memberExposed(@field(JsApi, decl_name)) != .both) {
                return true;
            }
        }
        return false;
    }
}

fn memberExposed(value: anytype) Caller.Function.Opts.Exposed {
    const T = @TypeOf(value);
    if (T == bridge.Accessor or T == bridge.Function) {
        return value.exposed;
    }
    return .both;
}

fn countExternalReferences() comptime_int {
    @setEvalBranchQuota(100_000);

    var count: comptime_int = 0;

    // +1 for the illegal constructor callback shared by various types
    count += 1;

    // +1 for the upgrade constructor shared by built-in element interfaces
    count += 1;

    // +1 for the noop function shared by various types
    count += 1;

    // +1 for unknownWindowPropertyCallback used on Window's global template
    count += 1;

    count += Temporal.callbacks.len;

    const wpt_extensions_enabled = lp.build_config.wpt_extensions;

    inline for (JsApis) |JsApi| {
        if (@hasDecl(JsApi, "constructor")) {
            count += 1;
        }

        if (@hasDecl(JsApi, "callable")) {
            count += 1;
        }

        const decl_names = @typeInfo(JsApi).@"struct".decl_names;
        inline for (decl_names) |decl_name| {
            const value = @field(JsApi, decl_name);
            const T = @TypeOf(value);
            if (T == bridge.Accessor) {
                if (value.wpt_only and wpt_extensions_enabled == false) {
                    continue;
                }
                count += 1;
                if (value.setter != null) {
                    count += 1;
                }
            } else if (T == bridge.Function) {
                if (value.wpt_only and wpt_extensions_enabled == false) {
                    continue;
                }
                count += 1;
            } else if (T == bridge.Iterator) {
                count += 1;
            } else if (T == bridge.Indexed) {
                count += 1;
                if (value.enumerator != null) {
                    count += 1;
                }
                if (value.setter != null) count += 1;
                if (value.deleter != null) count += 1;
                if (value.query != null) count += 1;
                if (value.definer != null) count += 1;
            } else if (T == bridge.NamedIndexed) {
                count += 1;
                if (value.setter != null) count += 1;
                if (value.deleter != null) count += 1;
                if (value.query != null) count += 1;
                if (value.definer != null) count += 1;
                if (value.descriptor != null) count += 1;
                if (value.enumerator != null) count += 1;
            }
        }
    }

    if (comptime lp.IS_DEBUG) {
        inline for (JsApis) |JsApi| {
            if (!hasNamedIndexedGetter(JsApi)) {
                count += 1;
            }
        }
    }

    return count + 1; // +1 for null terminator
}

const ExternalReferences = [countExternalReferences()]isize;

// Static rather than carried by value: in debug builds every frame the
// Snapshot passed through (create, load, App.init) kept its own copy, which
// was enough to exhaust V8's stack limit before the snapshot's first script.
var external_references_storage: ExternalReferences = undefined;

fn collectExternalReferences() *const ExternalReferences {
    @setEvalBranchQuota(100_000);
    var idx: usize = 0;
    const references = &external_references_storage;
    @memset(references, 0);

    references[idx] = @bitCast(@intFromPtr(&illegalConstructorCallback));
    idx += 1;

    references[idx] = @bitCast(@intFromPtr(HtmlElement.JsApi.upgrade_constructor.func));
    idx += 1;

    references[idx] = @bitCast(@intFromPtr(&bridge.Function.noopFunction));
    idx += 1;

    references[idx] = @bitCast(@intFromPtr(&bridge.unknownWindowPropertyCallback));
    idx += 1;

    for (Temporal.callbacks) |callback| {
        references[idx] = @bitCast(@intFromPtr(callback));
        idx += 1;
    }

    const wpt_extensions_enabled = lp.build_config.wpt_extensions;

    inline for (JsApis) |JsApi| {
        if (@hasDecl(JsApi, "constructor")) {
            references[idx] = @bitCast(@intFromPtr(JsApi.constructor.func));
            idx += 1;
        }

        if (@hasDecl(JsApi, "callable")) {
            references[idx] = @bitCast(@intFromPtr(JsApi.callable.func));
            idx += 1;
        }

        const decl_names = @typeInfo(JsApi).@"struct".decl_names;
        inline for (decl_names) |decl_name| {
            const value = @field(JsApi, decl_name);
            const T = @TypeOf(value);
            if (T == bridge.Accessor) {
                if (value.wpt_only and wpt_extensions_enabled == false) {
                    continue;
                }

                references[idx] = @bitCast(@intFromPtr(value.getter));
                idx += 1;
                if (value.setter) |setter| {
                    references[idx] = @bitCast(@intFromPtr(setter));
                    idx += 1;
                }
            } else if (T == bridge.Function) {
                if (value.wpt_only and wpt_extensions_enabled == false) {
                    continue;
                }
                references[idx] = @bitCast(@intFromPtr(value.func));
                idx += 1;
            } else if (T == bridge.Iterator) {
                references[idx] = @bitCast(@intFromPtr(value.func));
                idx += 1;
            } else if (T == bridge.Indexed) {
                references[idx] = @bitCast(@intFromPtr(value.getter));
                idx += 1;
                if (value.enumerator) |enumerator| {
                    references[idx] = @bitCast(@intFromPtr(enumerator));
                    idx += 1;
                }
                if (value.setter) |setter| {
                    references[idx] = @bitCast(@intFromPtr(setter));
                    idx += 1;
                }
                if (value.deleter) |deleter| {
                    references[idx] = @bitCast(@intFromPtr(deleter));
                    idx += 1;
                }
                if (value.query) |query| {
                    references[idx] = @bitCast(@intFromPtr(query));
                    idx += 1;
                }
                if (value.definer) |definer| {
                    references[idx] = @bitCast(@intFromPtr(definer));
                    idx += 1;
                }
            } else if (T == bridge.NamedIndexed) {
                references[idx] = @bitCast(@intFromPtr(value.getter));
                idx += 1;
                if (value.setter) |setter| {
                    references[idx] = @bitCast(@intFromPtr(setter));
                    idx += 1;
                }
                if (value.deleter) |deleter| {
                    references[idx] = @bitCast(@intFromPtr(deleter));
                    idx += 1;
                }
                if (value.query) |query| {
                    references[idx] = @bitCast(@intFromPtr(query));
                    idx += 1;
                }
                if (value.definer) |definer| {
                    references[idx] = @bitCast(@intFromPtr(definer));
                    idx += 1;
                }
                if (value.descriptor) |descriptor| {
                    references[idx] = @bitCast(@intFromPtr(descriptor));
                    idx += 1;
                }
                if (value.enumerator) |enumerator| {
                    references[idx] = @bitCast(@intFromPtr(enumerator));
                    idx += 1;
                }
            }
        }
    }

    // @LOG-UNKNOWN-PROPERTY
    // if (comptime lp.IS_DEBUG) {
    //     inline for (JsApis) |JsApi| {
    //         if (!hasNamedIndexedGetter(JsApi)) {
    //             references[idx] = @bitCast(@intFromPtr(bridge.unknownObjectPropertyCallback(JsApi)));
    //             idx += 1;
    //         }
    //     }
    // }

    return references;
}

fn countInternalFields(comptime JsApi: type) u8 {
    var last_used_id = 0;
    var cache_count: u8 = 0;

    inline for (@typeInfo(JsApi).@"struct".decl_names) |decl_name| {
        const name: [:0]const u8 = decl_name;
        const value = @field(JsApi, name);
        const definition = @TypeOf(value);

        switch (definition) {
            inline bridge.Accessor, bridge.Function => {
                const cache = value.cache orelse continue;
                if (cache != .internal) {
                    continue;
                }
                // We assert that they are declared in-order. This isn't necessary
                // but I don't want to do anything fancy to look for gaps or
                // duplicates.
                const internal_id = cache.internal;
                if (internal_id != last_used_id + 1) {
                    @compileError(@typeName(JsApi) ++ "." ++ name ++ " has a non-monotonic cache index");
                }
                last_used_id = internal_id;
                cache_count += 1; // this is just last_used, but it's more explicit this way
            },
            else => {},
        }
    }

    if (@hasDecl(JsApi.Meta, "empty_with_no_proto")) {
        return cache_count;
    }

    // we need cache_count internal fields, + 1 for the TAO pointer (the v8 -> Zig)
    // mapping) itself.
    return cache_count + 1;
}

// Shared illegal constructor callback for types without explicit constructors
fn illegalConstructorCallback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const isolate = v8.v8__FunctionCallbackInfo__GetIsolate(raw_info);

    // Recover the constructor's name via NewTarget, whose .name property was
    // set via SetClassName when the FunctionTemplate was built. Lets us tell
    // `new DOMException()` apart from `new MutationRecord()` in the warning.
    var name_buf: [128]u8 = undefined;
    var name: []const u8 = "<unknown>";
    // Called without `new`: Chrome says only "Illegal constructor".
    var constructing = false;
    if (v8.v8__FunctionCallbackInfo__NewTarget(raw_info)) |new_target| {
        constructing = !v8.v8__Value__IsUndefined(new_target);
        if (v8.v8__Value__IsFunction(new_target)) {
            const func: *const v8.Function = @ptrCast(new_target);
            if (v8.v8__Function__GetName(func)) |name_value| {
                if (v8.v8__Value__IsString(name_value)) {
                    const str: *const v8.String = @ptrCast(name_value);
                    const n = v8.v8__String__WriteUtf8(str, isolate, &name_buf, name_buf.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
                    name = name_buf[0..@intCast(n)];
                }
            }
        }
    }
    log.info(.js, "Illegal constructor call", .{ .name = name });

    // Chrome's wording.
    var message_buf: [300]u8 = undefined;
    const text = if (!constructing) "Illegal constructor" else std.fmt.bufPrint(&message_buf, "Failed to construct '{s}': Illegal constructor", .{name}) catch "Illegal constructor";
    const message = v8.v8__String__NewFromUtf8(isolate, text.ptr, v8.kNormal, @intCast(text.len));
    const js_exception = v8.v8__Exception__TypeError(message);

    _ = v8.v8__Isolate__ThrowException(isolate, js_exception);
    var return_value: v8.ReturnValue = undefined;
    v8.v8__FunctionCallbackInfo__GetReturnValue(raw_info, &return_value);
    v8.v8__ReturnValue__Set(return_value, js_exception);
}

// Helper to check if a JsApi has a NamedIndexed handler (public for reuse)
fn hasNamedIndexedGetter(comptime JsApi: type) bool {
    const decl_names = @typeInfo(JsApi).@"struct".decl_names;
    inline for (decl_names) |decl_name| {
        const value = @field(JsApi, decl_name);
        const T = @TypeOf(value);
        if (T == bridge.NamedIndexed) {
            return true;
        }
    }
    return false;
}

// Generic prototype index lookup for a given API list
fn protoIndexLookup(comptime JsApi: type) ?u16 {
    @setEvalBranchQuota(100_000);
    comptime {
        const T = JsApi.bridge.type;
        const F = reflect.Proto(T) orelse {
            // A parent only JS sees (WebGLObject): no member casts to it
            if (@hasDecl(JsApi.Meta, "js_proto")) {
                return bridge.JsApiLookup.getId(JsApi.Meta.js_proto);
            }
            return null;
        };
        if (!bridge.JsApiLookup.has(F.JsApi)) {
            @compileError("Prototype " ++ @typeName(F.JsApi) ++ " not found in API list");
        }
        return bridge.JsApiLookup.getId(F.JsApi);
    }
}

// Generate a constructor template for a JsApi type (public for reuse)
fn generateConstructor(comptime JsApi: type, isolate: *v8.Isolate) *const v8.FunctionTemplate {
    const callback, const arity = comptime blk: {
        // The constructor belongs to the legacy factory function (`Image`),
        // see generateLegacyFactoryFunction.
        if (@hasDecl(JsApi, "constructor") and !@hasDecl(JsApi.Meta, "constructor_alias")) {
            break :blk .{ JsApi.constructor.func, JsApi.constructor.arity };
        }
        if (inheritsFromHtmlElement(JsApi)) {
            break :blk .{ HtmlElement.JsApi.upgrade_constructor.func, @as(c_int, HtmlElement.JsApi.upgrade_constructor.arity) };
        }
        break :blk .{ &illegalConstructorCallback, @as(c_int, 0) };
    };
    // A Web IDL callback interface with constants (NodeFilter) is a plain
    // function: no `prototype`, and `new` throws "is not a constructor".
    const callback_interface = comptime @hasDecl(JsApi.Meta, "callback_interface") and JsApi.Meta.callback_interface;
    const template = v8.v8__FunctionTemplate__New__Config(isolate, &.{
        .length = arity,
        .callback = callback,
        .data = memberLabel(isolate, traceClass(JsApi)),
        .behavior = if (callback_interface) v8.kConstructorBehavior_Throw else v8.kConstructorBehavior_Allow,
    }).?;
    {
        const internal_field_count = comptime countInternalFields(JsApi);
        if (internal_field_count > 0) {
            const instance_template = v8.v8__FunctionTemplate__InstanceTemplate(template);
            v8.v8__ObjectTemplate__SetInternalFieldCount(instance_template, internal_field_count);
        }
    }
    const name_str = if (@hasDecl(JsApi.Meta, "name")) JsApi.Meta.name else @typeName(JsApi);
    const class_name = v8.v8__String__NewFromUtf8(isolate, name_str.ptr, v8.kNormal, @intCast(name_str.len));
    v8.v8__FunctionTemplate__SetClassName(template, class_name);
    // Web IDL: interface object's `prototype` property is non-writable/non-configurable.
    if (!callback_interface) {
        v8.v8__FunctionTemplate__ReadOnlyPrototype(template);
    }
    return template;
}

// https://webidl.spec.whatwg.org/#legacy-factory-functions
// `Image`, `Audio`, `Option`: a function distinct from the interface object
// (so `new HTMLImageElement()` stays illegal and `Image.name` is "Image"),
// whose `prototype` is the interface's prototype object.
fn generateLegacyFactoryFunction(comptime JsApi: type, isolate: *v8.Isolate, interface_template: *const v8.FunctionTemplate, interface_func: *const v8.Function, context: *const v8.Context) *const v8.Function {
    const alias = JsApi.Meta.constructor_alias;
    const template = v8.v8__FunctionTemplate__New__Config(isolate, &.{
        .length = JsApi.constructor.arity,
        .callback = JsApi.constructor.func,
        .data = memberLabel(isolate, alias),
        .behavior = v8.kConstructorBehavior_Allow,
    }).?;
    // Inherit so that the objects we construct pass the interface's
    // accessor and method signature checks.
    v8.v8__FunctionTemplate__Inherit(template, interface_template);
    {
        const internal_field_count = comptime countInternalFields(JsApi);
        if (internal_field_count > 0) {
            const instance_template = v8.v8__FunctionTemplate__InstanceTemplate(template);
            v8.v8__ObjectTemplate__SetInternalFieldCount(instance_template, internal_field_count);
        }
    }
    const class_name = v8.v8__String__NewFromUtf8(isolate, alias.ptr, v8.kNormal, @intCast(alias.len));
    v8.v8__FunctionTemplate__SetClassName(template, class_name);

    const func = v8.v8__FunctionTemplate__GetFunction(template, context).?;
    const prototype_key = v8.v8__String__NewFromUtf8(isolate, "prototype", v8.kNormal, 9);
    const interface_prototype = v8.v8__Object__Get(@ptrCast(interface_func), context, prototype_key).?;
    var maybe_result: v8.MaybeBool = undefined;
    v8.v8__Object__DefineOwnProperty(@ptrCast(func), context, prototype_key, interface_prototype, v8.ReadOnly + v8.DontEnum + v8.DontDelete, &maybe_result);
    return func;
}

// hard-coded special case for HtmlElement which can be extended but not
// instantiated.
fn inheritsFromHtmlElement(comptime JsApi: type) bool {
    if (JsApi.bridge.type == HtmlElement) {
        return false;
    }
    return bridge.inheritsOrIs(JsApi, HtmlElement.JsApi);
}

// Web IDL [LegacyNoInterfaceObject] (e.g. WebGL extension objects): the
// interface exists, but no constructor is exposed on the global.
fn hasInterfaceObject(comptime JsApi: type) bool {
    return !(@hasDecl(JsApi.Meta, "no_interface_object") and JsApi.Meta.no_interface_object);
}

// Web IDL namespace (CSS, console)
fn isNamespace(comptime JsApi: type) bool {
    return @hasDecl(JsApi.Meta, "namespace") and JsApi.Meta.namespace;
}

const Unforgeable = struct {
    Owner: type,
    name: [:0]const u8,
    member: union(enum) {
        accessor: bridge.Accessor,
        function: bridge.Function,
    },
};

// The C++ V8 API the C binding doesn't wrap, called by its mangled name. A
// method's `this` is the pointer the binding hands out (see ptr_to_local in
// binding.cpp), so it's a C function of that pointer and its arguments. The
// archive always has them. The prebuilt shared V8 exports them only once
// relinked (`make relink-v8`), so a shared build looks them up when it runs,
// and does without where they're missing.
fn cppApi(comptime T: type, comptime name: [:0]const u8) ?T {
    if (comptime !lp.build_config.shared_v8) {
        return @extern(T, .{ .name = name });
    }
    // RTLD_DEFAULT: the exe and the libraries it loaded. A few lookups per
    // isolate, from whichever thread makes it: no cache to guard.
    const sym = std.c.dlsym(null, name) orelse return null;
    return @ptrCast(@alignCast(sym));
}

// void v8::ObjectTemplate::SetCodeLike()
fn setCodeLike() ?*const fn (*const v8.ObjectTemplate) callconv(.c) void {
    return cppApi(*const fn (*const v8.ObjectTemplate) callconv(.c) void, "_ZN2v814ObjectTemplate11SetCodeLikeEv");
}

// v8::ModifyCodeGenerationFromStringsResult: a bool and a MaybeLocal<String>,
// returned in registers.
const CodegenResult = extern struct {
    codegen_allowed: bool,
    modified_source: ?*const v8.String,
};
const CodegenCallback = *const fn (?*const v8.Context, ?*const v8.Value, bool) callconv(.c) CodegenResult;

// void v8::Isolate::SetModifyCodeGenerationFromStringsCallback(callback)
fn setModifyCodegen() ?*const fn (*v8.Isolate, CodegenCallback) callconv(.c) void {
    return cppApi(
        *const fn (*v8.Isolate, CodegenCallback) callconv(.c) void,
        "_ZN2v87Isolate42SetModifyCodeGenerationFromStringsCallbackEPFNS_37ModifyCodeGenerationFromStringsResultENS_5LocalINS_7ContextEEENS2_INS_5ValueEEEbE",
    );
}

const HasInstance = *const fn (*const v8.FunctionTemplate, *const v8.Value) callconv(.c) bool;

// 0: not looked up yet, 1: missing, else the function. Every thread finds the
// same answer, so racing to store it is harmless.
var has_instance_fn: std.atomic.Value(usize) = .init(0);

/// bool v8::FunctionTemplate::HasInstance(Local<Value>): whether an object
/// was made from the template, or one inheriting from it. Null where the
/// linked V8 doesn't export it.
pub fn templateHasInstance() ?HasInstance {
    switch (has_instance_fn.load(.monotonic)) {
        0 => {},
        1 => return null,
        else => |addr| return @ptrFromInt(addr),
    }
    const found = cppApi(HasInstance, "_ZN2v816FunctionTemplate11HasInstanceENS_5LocalINS_5ValueEEE");
    has_instance_fn.store(if (found) |f| @intFromPtr(f) else 1, .monotonic);
    return found;
}

/// Whether the linked V8 lets eval() compile a TrustedScript, as Chrome's
/// does: its class is "code-like", and installCodegenCallback gives its
/// string.
pub fn codeLikeSupported() bool {
    return setCodeLike() != null and setModifyCodegen() != null;
}

/// V8 asks the callback about each non-string given to eval() (with
/// is_code_like false there: it's for Function(), which V8 15.5 doesn't
/// consult). Blink's compiles a TrustedScript's own string, whatever the page
/// made its toString; anything else goes through unchanged, and eval()
/// returns it.
pub fn installCodegenCallback(isolate: *v8.Isolate) void {
    if (!codeLikeSupported()) return;
    setModifyCodegen().?(isolate, codegenFromObject);
}

fn codegenFromObject(_: ?*const v8.Context, source: ?*const v8.Value, _: bool) callconv(.c) CodegenResult {
    const pass: CodegenResult = .{ .codegen_allowed = true, .modified_source = null };
    const value = source orelse return pass;
    if (!v8.v8__Value__IsObject(value)) return pass;
    const tao = TaggedOpaque.fromObject(@ptrCast(value)) orelse return pass;
    const script = tao.as(TrustedScript) orelse return pass;
    const isolate = v8.v8__Isolate__GetCurrent() orelse return pass;
    const text = script._value;
    const str = v8.v8__String__NewFromUtf8(isolate, text.ptr, v8.kNormal, @intCast(text.len)) orelse return pass;
    return .{ .codegen_allowed = true, .modified_source = str };
}

// Attach JsApi members to its templates: the prototype's, or for a namespace
// or a [Global] interface the instance's.
fn attachClass(comptime JsApi: type, isolate: *v8.Isolate, template: *const v8.FunctionTemplate) void {
    const instance = v8.v8__FunctionTemplate__InstanceTemplate(template);
    if (comptime @hasDecl(JsApi.Meta, "code_like") and JsApi.Meta.code_like) {
        if (setCodeLike()) |set| set(instance.?);
    }
    const prototype = v8.v8__FunctionTemplate__PrototypeTemplate(template);
    const signature = v8.v8__Signature__New(isolate, template);

    // Namespace objects (e.g. console) expose their members as own properties
    // of each instance rather than via the prototype, so Object.entries(...)
    // returns them. See https://console.spec.whatwg.org/#console-namespace.
    const own_properties = isNamespace(JsApi);
    // Web IDL: a [Global] interface's regular attributes and operations are
    // properties of the global object itself; its prototype object keeps only
    // the constants (Window.prototype has TEMPORARY, PERSISTENT, constructor).
    const member_template = if (own_properties or comptime isGlobalInterface(JsApi)) instance else prototype;
    const tag_template = if (own_properties) instance else prototype;

    // Set before the members: Chrome's prototypes list @@toStringTag ahead of
    // @@iterator.
    if (@hasDecl(JsApi.Meta, "name") or comptime iteratorTag(JsApi) != null) {
        const js_name = v8.v8__Symbol__GetToStringTag(isolate);
        // Namespace objects override the class string (e.g. console's is
        // "console", not "Console").
        const tag = comptime if (iteratorTag(JsApi)) |t| t else if (@hasDecl(JsApi.Meta, "class_string")) JsApi.Meta.class_string else JsApi.Meta.name;
        const js_value = v8.v8__String__NewFromUtf8(isolate, tag.ptr, v8.kNormal, @intCast(tag.len));
        // Interfaces inherit tags from prototypes; namespaces keep own tags.
        v8.v8__Template__Set(@ptrCast(tag_template), js_name, js_value, v8.ReadOnly + v8.DontEnum);
    }

    const decl_names = @typeInfo(JsApi).@"struct".decl_names;
    var has_named_index_getter = false;

    const wpt_extensions_enabled = lp.build_config.wpt_extensions;

    inline for (decl_names) |name| {
        const value = @field(JsApi, name);
        const definition = @TypeOf(value);

        switch (definition) {
            bridge.Accessor => {
                if (value.wpt_only and wpt_extensions_enabled == false) {
                    continue;
                }
                if (comptime value.unforgeable) {
                    // this accessor will be handled in the unforgeables loop
                    // later in this function.
                    continue;
                }
                // Window's non-configurable attributes start out configurable
                // so that windowOrderScript can move them; it seals them.
                var accessor = value;
                if (comptime JsApi == WindowJsApi) {
                    accessor.deletable = true;
                }
                // Namespaces keep accessors as own properties too, as they
                // do functions (e.g. Object.keys(window.chrome) lists `app`).
                // An inline loop can't `continue` on a runtime condition.
                if (if (value.when) |when| when() else true) {
                    attachAccessorProperty(traceClass(JsApi), name, accessor, isolate, template, signature, member_template);
                }
            },
            bridge.Function => {
                if (value.wpt_only and wpt_extensions_enabled == false) {
                    continue;
                }
                if (comptime value.unforgeable) {
                    // attached in the unforgeables loop, with the accessors
                    continue;
                }

                // For non-static functions, use the signature to validate the
                // receiver, unless the operation has to reject rather than throw.
                const func_signature = if (value.static or value.rejects_bad_receiver) null else signature;
                // A member may override its JS-visible name (see Response.json_static)
                const fn_name = value.js_name orelse name;
                const function_template = v8.v8__FunctionTemplate__New__Config(isolate, &.{
                    .callback = value.func,
                    .data = memberLabel(isolate, traceClass(JsApi) ++ "." ++ fn_name),
                    .length = value.arity,
                    .signature = func_signature,
                }).?;
                const js_name = v8.v8__String__NewFromUtf8(isolate, fn_name.ptr, v8.kNormal, @intCast(fn_name.len));
                v8.v8__FunctionTemplate__SetClassName(function_template, js_name);
                if (value.static and !own_properties) {
                    v8.v8__Template__Set(@ptrCast(template), js_name, @ptrCast(function_template), v8.None);
                } else {
                    // Web IDL: operations on the interface prototype object
                    // (and mirrored onto [Global] instances) are enumerable.
                    v8.v8__Template__Set(@ptrCast(member_template), js_name, @ptrCast(function_template), v8.None);
                }
            },
            bridge.Indexed => {
                var configuration: v8.IndexedPropertyHandlerConfiguration = .{
                    .getter = value.getter,
                    .enumerator = value.enumerator,
                    .setter = value.setter,
                    .query = value.query,
                    .deleter = value.deleter,
                    .definer = if (value.definer) |definer| @ptrCast(definer) else null,
                    .descriptor = null,
                    .index_of = null,
                    .iterable_to_list = null,
                    .data = null,
                    .flags = 0,
                };
                v8.v8__ObjectTemplate__SetIndexedHandler(instance, &configuration);
            },
            bridge.NamedIndexed => {
                var configuration: v8.NamedPropertyHandlerConfiguration = .{
                    .getter = value.getter,
                    .setter = value.setter,
                    .query = value.query,
                    .deleter = value.deleter,
                    .enumerator = value.enumerator,
                    .definer = if (value.definer) |definer| @ptrCast(definer) else null,
                    .descriptor = if (value.descriptor) |descriptor| @ptrCast(descriptor) else null,
                    .data = null,
                    .flags = v8.kOnlyInterceptStrings | v8.kNonMasking,
                };
                v8.v8__ObjectTemplate__SetNamedHandler(instance, &configuration);
                has_named_index_getter = true;
            },
            bridge.Iterator => {
                const function_template = v8.v8__FunctionTemplate__New__Config(isolate, &.{ .callback = value.func }).?;
                const js_name = if (value.async)
                    v8.v8__Symbol__GetAsyncIterator(isolate)
                else
                    v8.v8__Symbol__GetIterator(isolate);
                // Web IDL: @@iterator is { writable, enumerable: false, configurable }.
                v8.v8__Template__Set(@ptrCast(prototype), js_name, @ptrCast(function_template), v8.DontEnum);
            },
            bridge.Property => {
                // Comptime-known property values: never an over-long string.
                const js_value = switch (value.value) {
                    .null => js.simpleZigValueToJs(.{ .handle = isolate }, null, true, false),
                    inline .bool, .int, .float, .string => |v| js.simpleZigValueToJs(.{ .handle = isolate }, v, true, false),
                } catch unreachable;
                const js_name = v8.v8__String__NewFromUtf8(isolate, name.ptr, v8.kNormal, @intCast(name.len));

                {
                    const flags = if (value.readonly) v8.ReadOnly + v8.DontDelete else 0;
                    v8.v8__Template__Set(@ptrCast(prototype), js_name, js_value, flags);
                }

                if (value.template) {
                    v8.v8__Template__Set(@ptrCast(template), js_name, js_value, v8.ReadOnly + v8.DontDelete);
                }
            },
            bridge.Constructor => {},
            else => {},
        }
    }

    inline for (unforgeables) |u| {
        if (comptime bridge.inheritsOrIs(JsApi, u.Owner)) {
            // unforgeables attributes aren't only applied directly on the
            // instance, they're also applied directly on every child instance
            switch (u.member) {
                .accessor => |accessor| attachAccessorProperty(traceClass(JsApi), u.name, accessor, isolate, template, signature, instance),
                // Web IDL: an unforgeable operation is read-only and
                // non-configurable.
                .function => |function| {
                    const function_template = v8.v8__FunctionTemplate__New__Config(isolate, &.{
                        .callback = function.func,
                        .data = memberLabel(isolate, traceClass(u.Owner) ++ "." ++ u.name),
                        .length = function.arity,
                        .signature = signature,
                    }).?;
                    const js_name = v8.v8__String__NewFromUtf8(isolate, u.name.ptr, v8.kNormal, @intCast(u.name.len));
                    v8.v8__FunctionTemplate__SetClassName(function_template, js_name);
                    v8.v8__Template__Set(@ptrCast(instance), js_name, @ptrCast(function_template), v8.ReadOnly + v8.DontDelete);
                },
            }
        }
    }

    if (@hasDecl(JsApi.Meta, "htmldda")) {
        v8.v8__ObjectTemplate__MarkAsUndetectable(instance);
        v8.v8__ObjectTemplate__SetCallAsFunctionHandler(instance, JsApi.Meta.callable.func);
    }

    // @LOG-UNKNOWN-PROPERTY
    // if (comptime lp.IS_DEBUG) {
    //     if (!has_named_index_getter) {
    //         var configuration: v8.NamedPropertyHandlerConfiguration = .{
    //             .getter = bridge.unknownObjectPropertyCallback(JsApi),
    //             .setter = null,
    //             .query = null,
    //             .deleter = null,
    //             .enumerator = null,
    //             .definer = null,
    //             .descriptor = null,
    //             .data = null,
    //             .flags = v8.kOnlyInterceptStrings | v8.kNonMasking,
    //         };
    //         v8.v8__ObjectTemplate__SetNamedHandler(instance, &configuration);
    //     }
    // }
}

// The chain of interface types reachable from a [Global] interface via WebIDL
// inheritance, e.g. Window -> [Window.JsApi, EventTarget.JsApi].
const WindowJsApi = @import("../webapi/Window.zig").JsApi;

/// The interfaces whose single instance is a realm's global object. Only the
/// most-derived one counts: like Chrome, WorkerGlobalScope keeps its members
/// on WorkerGlobalScope.prototype, and EventTarget is never flattened.
fn isGlobalInterface(comptime JsApi: type) bool {
    return JsApi == WindowJsApi or
        JsApi == @import("../webapi/DedicatedWorkerGlobalScope.zig").JsApi or
        JsApi == @import("../webapi/SharedWorkerGlobalScope.zig").JsApi or
        JsApi == @import("../webapi/ServiceWorkerGlobalScope.zig").JsApi;
}

fn windowPropertiesTemplate(isolate: *v8.Isolate) *const v8.FunctionTemplate {
    const template = v8.v8__FunctionTemplate__New__DEFAULT(isolate).?;
    const name = "WindowProperties";
    const js_name = v8.v8__String__NewFromUtf8(isolate, name.ptr, v8.kNormal, name.len);
    v8.v8__FunctionTemplate__SetClassName(template, js_name);
    const prototype = v8.v8__FunctionTemplate__PrototypeTemplate(template);
    v8.v8__Template__Set(@ptrCast(prototype), v8.v8__Symbol__GetToStringTag(isolate), js_name, v8.ReadOnly + v8.DontEnum);
    return template;
}

// Every [LegacyUnforgeable] accessor. We collect this once so we don't need to
// keep scanning for this in attachClass
const unforgeables: []const Unforgeable = blk: {
    @setEvalBranchQuota(100_000);
    var list: []const Unforgeable = &.{};
    for (JsApis) |Api| {
        for (@typeInfo(Api).@"struct".decl_names) |decl_name| {
            const value = @field(Api, decl_name);
            if (@TypeOf(value) == bridge.Accessor and value.unforgeable and !value.static) {
                list = list ++ &[_]Unforgeable{.{ .Owner = Api, .name = decl_name, .member = .{ .accessor = value } }};
            } else if (@TypeOf(value) == bridge.Function and value.unforgeable and !value.static) {
                list = list ++ &[_]Unforgeable{.{ .Owner = Api, .name = decl_name, .member = .{ .function = value } }};
            }
        }
    }
    break :blk list;
};

/// An operation's callback carries its "Interface.member" label (a
/// constructor's, "Interface") as its data: Caller names it in a missing
/// argument's TypeError, and -Dapi_trace prints it the first time it runs.
fn memberLabel(isolate: *v8.Isolate, comptime label: []const u8) ?*const v8.Value {
    return @ptrCast(v8.v8__String__NewFromUtf8(isolate, label.ptr, v8.kNormal, @intCast(label.len)));
}

fn traceClass(comptime JsApi: type) []const u8 {
    // A namespace's JS name (CSS, console) can differ from its Meta.name.
    if (@hasDecl(JsApi.Meta, "namespace") and @hasDecl(JsApi.Meta, "class_string")) return JsApi.Meta.class_string;
    return if (@hasDecl(JsApi.Meta, "name")) JsApi.Meta.name else @typeName(JsApi);
}

fn attachAccessorProperty(comptime class: []const u8, comptime name: [:0]const u8, value: bridge.Accessor, isolate: *v8.Isolate, template: *const v8.FunctionTemplate, signature: anytype, target: anytype) void {
    const js_name = v8.v8__String__NewFromUtf8(isolate, name.ptr, v8.kNormal, @intCast(name.len));
    const getter_signature = if (value.static) null else signature;
    const getter_callback = v8.v8__FunctionTemplate__New__Config(isolate, &.{
        .callback = value.getter,
        // "?" marks a getter, as "=" does a setter.
        .data = memberLabel(isolate, class ++ "." ++ name ++ "?"),
        .signature = getter_signature,
    }).?;
    // WebIDL: getter function's .name should be "get X"
    const getter_name_str = "get " ++ name;
    const getter_name_v8 = v8.v8__String__NewFromUtf8(isolate, getter_name_str.ptr, v8.kNormal, @intCast(getter_name_str.len));
    v8.v8__FunctionTemplate__SetClassName(getter_callback, getter_name_v8);

    const setter_callback = if (value.setter) |setter| blk: {
        const cb = v8.v8__FunctionTemplate__New__Config(isolate, &.{
            .callback = setter,
            .data = memberLabel(isolate, class ++ "." ++ name ++ "="),
            .signature = getter_signature,
            .length = 1,
        }).?;
        const setter_name_str = "set " ++ name;
        const setter_name_v8 = v8.v8__String__NewFromUtf8(isolate, setter_name_str.ptr, v8.kNormal, @intCast(setter_name_str.len));
        v8.v8__FunctionTemplate__SetClassName(cb, setter_name_v8);
        break :blk cb;
    } else null;

    var attribute: v8.PropertyAttribute = 0;
    if (value.setter == null) {
        attribute |= v8.ReadOnly;
    }
    if (value.deletable == false) {
        attribute |= v8.DontDelete;
    }
    if (value.enumerable == false) {
        attribute |= v8.DontEnum;
    }

    if (value.static) {
        v8.v8__Template__SetAccessorProperty(@ptrCast(template), js_name, getter_callback, setter_callback, attribute);
    } else {
        // Web IDL: attributes on the interface prototype object
        // (and mirrored onto [Global] instances) are enumerable.
        v8.v8__ObjectTemplate__SetAccessorProperty__Config(target, &.{
            .key = js_name,
            .getter = getter_callback,
            .setter = setter_callback,
            .attribute = attribute,
        });
    }
}
