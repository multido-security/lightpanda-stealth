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

const string = @import("../../string.zig");
const ArenaAllocator = @import("../../ArenaAllocator.zig");

const Page = @import("../Page.zig");
const Frame = @import("../Frame.zig");
const Factory = @import("../Factory.zig");
const reflect = @import("../reflect.zig");

const js = @import("js.zig");
const Local = @import("Local.zig");
const Context = @import("Context.zig");
const TaggedOpaque = @import("TaggedOpaque.zig");

const v8 = js.v8;
const log = lp.log;
const CALL_ARENA_RETAIN = 1024 * 16;
const LOCAL_ARENA_RETAIN = 1024 * 16;

const Caller = @This();

local: Local,
prev_local: ?*const js.Local,
prev_context: *Context,
// -Dapi_trace: when init() started, for api_prof, and what the call was.
prof_start: if (lp.build_config.api_trace) ?i96 else void = if (lp.build_config.api_trace) null else {},
prof_label: if (lp.build_config.api_trace) []const u8 else void = if (lp.build_config.api_trace) "(host callback)" else {},

// Takes the raw v8 isolate and extracts the context from it.
// Returns false if the context has been destroyed (e.g., navigated-away iframe),
// in which case a JS exception has been thrown and the caller should return immediately.
pub fn init(self: *Caller, v8_isolate: *v8.Isolate) bool {
    const ctx, const v8_context = Context.fromIsolate(.{ .handle = v8_isolate }) orelse {
        throwDetachedError(v8_isolate);
        return false;
    };
    if (refuseIfTerminating(ctx, v8_isolate)) {
        return false;
    }
    initWithContext(self, ctx, v8_context);
    if (comptime lp.build_config.api_trace) self.prof_start = api_prof.beginOptional();
    return true;
}

fn throwDetachedError(isolate: *v8.Isolate) void {
    throwError(isolate, "Cannot execute in detached context (e.g., navigated-away iframe)");
}
// Terminate only triggers on a v8 stack check. A script that spends it's time
// in a few huge native calls (e.g. el.innerHTML += el.innerHTML (yes, we've
// seen that)) never triggers it. So we refuse new native work if we have a
// pending terminate.
fn refuseIfTerminating(ctx: *const Context, isolate: *v8.Isolate) bool {
    const env = ctx.env;
    if (env.terminatePending() == false) {
        return false;
    }
    env.logPendingReports();
    throwError(isolate, "Execution is terminating");
    return true;
}

fn throwError(isolate: *v8.Isolate, message: []const u8) void {
    const v8_message = v8.v8__String__NewFromUtf8(isolate, message.ptr, v8.kNormal, @intCast(message.len));
    const js_exception = v8.v8__Exception__Error(v8_message);
    _ = v8.v8__Isolate__ThrowException(isolate, js_exception);
}

pub fn initWithContext(self: *Caller, ctx: *Context, v8_context: *const v8.Context) void {
    ctx.call_depth += 1;
    self.* = Caller{
        .local = .{
            .ctx = ctx,
            .handle = v8_context,
            .call_arena = ctx.call_arena,
            .isolate = ctx.isolate,
        },
        .prev_local = ctx.local,
        .prev_context = ctx.global.getJs(),
    };
    ctx.global.setJs(ctx);
    ctx.local = &self.local;
}

pub fn initFromHandle(self: *Caller, handle: ?*const v8.FunctionCallbackInfo) bool {
    const isolate = v8.v8__FunctionCallbackInfo__GetIsolate(handle).?;
    return self.init(isolate);
}

pub fn deinit(self: *Caller) void {
    if (comptime lp.build_config.api_trace) {
        if (self.prof_start) |start| api_prof.endLabel(self.prof_label, start);
    }
    const ctx = self.local.ctx;
    const call_depth = ctx.call_depth - 1;
    ctx.call_depth = call_depth;

    // Because of callbacks, calls can be nested. Because of this, we
    // can't clear the call_arena after _every_ call. Imagine we have
    //    arr.forEach((i) => { console.log(i); }
    //
    // First we call forEach. Inside of our forEach call,
    // we call console.log. If we reset the call_arena after this call,
    // it'll reset it for the `forEach` call after, which might still
    // need the data.
    //
    // Therefore, we keep a call_depth, and only reset the call_arena
    // when a top-level (call_depth == 0) function ends.
    //
    // Another context of the same global (an isolated world) can be mid-call
    // underneath us, e.g. a DOM change made by the world delivers main-world
    // MutationObservers. That Zig code allocates from frame.call_arena, which
    // is this (the main) context's call_arena, but only the world's
    // call_depth was raised.
    if (call_depth == 0 and self.prev_context.call_depth == 0) {
        // A reason (Context.fail) that no error carried out lives in the
        // call_arena too.
        ctx.env.error_message = null;
        ctx.env.error_message_is_reason = false;
        const arena: *ArenaAllocator = @ptrCast(@alignCast(ctx.call_arena.ptr));
        _ = arena.reset(.{ .retain_with_limit = CALL_ARENA_RETAIN });
    }

    // Unlike call_arena, local_arena is reset on _every_ return, since its
    // users promise not to hold data across a nested call. In debug, free
    // back to the backing allocator so a stale pointer trips the
    // SafeAllocator's use-after-free detection; in release, retain a buffer
    // to avoid realloc churn.
    {
        const local_arena: *ArenaAllocator = @ptrCast(@alignCast(ctx.local_arena.ptr));
        _ = local_arena.reset(if (comptime lp.IS_DEBUG) .free_all else .{ .retain_with_limit = LOCAL_ARENA_RETAIN });
    }

    ctx.local = self.prev_local;
    ctx.global.setJs(self.prev_context);
}

pub const CallOpts = struct {
    null_as_undefined: bool = false,
    as_typed_array: bool = false,
    // Constructor-only. When true, `new.target` is pulled from the
    // FunctionCallbackInfo and passed as the first argument to the Zig
    // function (as a js.Function). See bridge.Constructor.Opts.
    new_target: bool = false,
};

pub fn constructor(self: *Caller, comptime T: type, func: anytype, handle: *const v8.FunctionCallbackInfo, comptime opts: CallOpts) void {
    const local = &self.local;

    const info = FunctionCallbackInfo{ .handle = handle };

    if (comptime lp.build_config.api_trace) {
        api_trace.note(v8.v8__FunctionCallbackInfo__GetIsolate(handle).?, handle);
        // init() started the clock; deinit() stops it.
        self.prof_label = comptime api_prof.typeLabel(T, "constructor");
    }

    if (!info.isConstructCall()) {
        var buf: [256]u8 = undefined;
        const err = if (operationLabel(local, info, &buf)) |label| blk: {
            const message = std.fmt.allocPrint(local.call_arena, "Failed to construct '{s}': Please use the 'new' operator, this DOM object constructor cannot be called as a function.", .{label}) catch break :blk error.InvalidArgument;
            break :blk local.typeError(message);
        } else error.InvalidArgument;
        handleError(T, @TypeOf(func), local, err, info);
        return;
    }

    self._constructor(func, info, opts) catch |err| {
        handleError(T, @TypeOf(func), local, err, info);
    };
}

fn _constructor(self: *Caller, func: anytype, info: FunctionCallbackInfo, comptime opts: CallOpts) !void {
    const F = @TypeOf(func);
    const local = &self.local;
    const offset: comptime_int = if (opts.new_target) 1 else 0;
    var args = try getArgs(F, offset, local, info);
    if (comptime opts.new_target) {
        const new_target_handle = v8.v8__FunctionCallbackInfo__NewTarget(info.handle).?;
        @field(args, "0") = js.Function{ .local = local, .handle = @ptrCast(new_target_handle) };
    }
    const res = @call(.auto, func, args);

    const ReturnType = @typeInfo(F).@"fn".return_type orelse {
        @compileError(@typeName(F) ++ " has a constructor without a return type");
    };

    const new_this_handle = info.getThis();
    var this = js.Object{ .local = local, .handle = new_this_handle };
    if (@typeInfo(ReturnType) == .error_union) {
        const non_error_res = try res;
        this = try local.mapZigInstanceToJs(new_this_handle, non_error_res);
    } else {
        this = try local.mapZigInstanceToJs(new_this_handle, res);
    }

    // If we got back a different object (existing wrapper), copy the prototype
    // from new object. (this happens when we're upgrading an CustomElement)
    if (this.handle != new_this_handle) {
        const prototype_handle = v8.v8__Object__GetPrototype(new_this_handle).?;
        var out: v8.MaybeBool = undefined;
        v8.v8__Object__SetPrototype(this.handle, self.local.handle, prototype_handle, &out);
        if (comptime lp.IS_DEBUG) {
            std.debug.assert(out.has_value and out.value);
        }
    }

    info.getReturnValue().set(this.handle);
}

pub fn getIndex(self: *Caller, comptime T: type, func: anytype, idx: u32, handle: *const v8.PropertyCallbackInfo, comptime opts: CallOpts) u32 {
    if (comptime lp.build_config.api_trace) self.prof_label = comptime api_prof.typeLabel(T, "index get");
    const local = &self.local;

    const info = PropertyCallbackInfo{ .handle = handle };
    return _getIndex(T, local, func, idx, info, opts) catch |err| {
        handleError(T, @TypeOf(func), local, err, info);
        return js.Intercepted.no;
    };
}

fn _getIndex(comptime T: type, local: *const Local, func: anytype, idx: u32, info: PropertyCallbackInfo, comptime opts: CallOpts) !u32 {
    const F = @TypeOf(func);
    var args: ParameterTypes(F) = undefined;
    @field(args, "0") = try TaggedOpaque.fromJS(*T, info.getThis());
    @field(args, "1") = idx;
    if (@typeInfo(F).@"fn".param_types.len == 3) {
        @field(args, "2") = getGlobalArg(@TypeOf(args.@"2"), local.ctx);
    }
    const ret = @call(.auto, func, args);
    return handleIndexedReturn(T, F, true, local, ret, info, opts);
}

pub fn getNamedIndex(self: *Caller, comptime T: type, func: anytype, name: *const v8.Name, handle: *const v8.PropertyCallbackInfo, comptime opts: CallOpts) u32 {
    if (comptime lp.build_config.api_trace) self.prof_label = comptime api_prof.typeLabel(T, "named get");
    const local = &self.local;

    const info = PropertyCallbackInfo{ .handle = handle };
    return _getNamedIndex(T, local, func, name, info, opts) catch |err| {
        handleError(T, @TypeOf(func), local, err, info);
        return js.Intercepted.no;
    };
}

fn _getNamedIndex(comptime T: type, local: *const Local, func: anytype, name: *const v8.Name, info: PropertyCallbackInfo, comptime opts: CallOpts) !u32 {
    const F = @TypeOf(func);
    var args: ParameterTypes(F) = undefined;
    @field(args, "0") = try TaggedOpaque.fromJS(*T, info.getThis());
    @field(args, "1") = try nameToString(local, @TypeOf(args.@"1"), name);
    if (@typeInfo(F).@"fn".param_types.len == 3) {
        @field(args, "2") = getGlobalArg(@TypeOf(args.@"2"), local.ctx);
    }
    const ret = @call(.auto, func, args);
    return handleIndexedReturn(T, F, true, local, ret, info, opts);
}

pub fn setIndex(self: *Caller, comptime T: type, func: anytype, idx: u32, js_value: *const v8.Value, handle: *const v8.PropertyCallbackInfo, comptime opts: CallOpts) u32 {
    if (comptime lp.build_config.api_trace) self.prof_label = comptime api_prof.typeLabel(T, "index set");
    const local = &self.local;

    const info = PropertyCallbackInfo{ .handle = handle };
    return _setIndex(T, local, func, idx, .{ .local = &self.local, .handle = js_value }, info, opts) catch |err| {
        handleError(T, @TypeOf(func), local, err, info);
        return js.Intercepted.no;
    };
}

fn _setIndex(comptime T: type, local: *const Local, func: anytype, idx: u32, js_value: js.Value, info: PropertyCallbackInfo, comptime opts: CallOpts) !u32 {
    const F = @TypeOf(func);
    var args: ParameterTypes(F) = undefined;
    @field(args, "0") = try TaggedOpaque.fromJS(*T, info.getThis());
    @field(args, "1") = idx;
    @field(args, "2") = try local.jsValueToZig(@TypeOf(@field(args, "2")), js_value);
    if (@typeInfo(F).@"fn".param_types.len == 4) {
        @field(args, "3") = getGlobalArg(@TypeOf(args.@"3"), local.ctx);
    }
    const ret = @call(.auto, func, args);
    return handleIndexedReturn(T, F, comptime returnsBool(F), local, ret, info, opts);
}

pub fn deleteOrDefineIndex(self: *Caller, comptime T: type, func: anytype, idx: u32, handle: *const v8.PropertyCallbackInfo, comptime opts: CallOpts) u32 {
    if (comptime lp.build_config.api_trace) self.prof_label = comptime api_prof.typeLabel(T, "index delete/define");
    const local = &self.local;

    const info = PropertyCallbackInfo{ .handle = handle };
    return _deleteOrDefineIndex(T, local, func, idx, info, opts) catch |err| {
        handleError(T, @TypeOf(func), local, err, info);
        return js.Intercepted.no;
    };
}

fn _deleteOrDefineIndex(comptime T: type, local: *const Local, func: anytype, idx: u32, info: PropertyCallbackInfo, comptime opts: CallOpts) !u32 {
    const F = @TypeOf(func);
    var args: ParameterTypes(F) = undefined;
    @field(args, "0") = try TaggedOpaque.fromJS(*T, info.getThis());
    @field(args, "1") = idx;
    if (@typeInfo(F).@"fn".param_types.len == 3) {
        @field(args, "2") = getGlobalArg(@TypeOf(args.@"2"), local.ctx);
    }
    const ret = @call(.auto, func, args);
    return handleIndexedReturn(T, F, comptime returnsBool(F), local, ret, info, opts);
}

pub fn setNamedIndex(self: *Caller, comptime T: type, func: anytype, name: *const v8.Name, js_value: *const v8.Value, handle: *const v8.PropertyCallbackInfo, comptime opts: CallOpts) u32 {
    if (comptime lp.build_config.api_trace) self.prof_label = comptime api_prof.typeLabel(T, "named set");
    const local = &self.local;

    const info = PropertyCallbackInfo{ .handle = handle };
    return _setNamedIndex(T, local, func, name, .{ .local = &self.local, .handle = js_value }, info, opts) catch |err| {
        handleError(T, @TypeOf(func), local, err, info);
        return js.Intercepted.no;
    };
}

fn _setNamedIndex(comptime T: type, local: *const Local, func: anytype, name: *const v8.Name, js_value: js.Value, info: PropertyCallbackInfo, comptime opts: CallOpts) !u32 {
    const F = @TypeOf(func);
    var args: ParameterTypes(F) = undefined;
    @field(args, "0") = try TaggedOpaque.fromJS(*T, info.getThis());
    @field(args, "1") = try nameToString(local, @TypeOf(args.@"1"), name);
    @field(args, "2") = try local.jsValueToZig(@TypeOf(@field(args, "2")), js_value);
    if (@typeInfo(F).@"fn".param_types.len == 4) {
        @field(args, "3") = getGlobalArg(@TypeOf(args.@"3"), local.ctx);
    }
    const ret = @call(.auto, func, args);
    return handleIndexedReturn(T, F, comptime returnsBool(F), local, ret, info, opts);
}

pub fn deleteOrDefineNamedIndex(self: *Caller, comptime T: type, func: anytype, name: *const v8.Name, handle: *const v8.PropertyCallbackInfo, comptime opts: CallOpts) u32 {
    if (comptime lp.build_config.api_trace) self.prof_label = comptime api_prof.typeLabel(T, "named delete/define");
    const local = &self.local;

    const info = PropertyCallbackInfo{ .handle = handle };
    return _deleteOrDefineNamedIndex(T, local, func, name, info, opts) catch |err| {
        handleError(T, @TypeOf(func), local, err, info);
        return js.Intercepted.no;
    };
}

fn _deleteOrDefineNamedIndex(comptime T: type, local: *const Local, func: anytype, name: *const v8.Name, info: PropertyCallbackInfo, comptime opts: CallOpts) !u32 {
    const F = @TypeOf(func);
    var args: ParameterTypes(F) = undefined;
    @field(args, "0") = try TaggedOpaque.fromJS(*T, info.getThis());
    @field(args, "1") = try nameToString(local, @TypeOf(args.@"1"), name);
    if (@typeInfo(F).@"fn".param_types.len == 3) {
        @field(args, "2") = getGlobalArg(@TypeOf(args.@"2"), local.ctx);
    }
    const ret = @call(.auto, func, args);
    return handleIndexedReturn(T, F, comptime returnsBool(F), local, ret, info, opts);
}

pub fn getEnumerator(self: *Caller, comptime T: type, func: anytype, handle: *const v8.PropertyCallbackInfo, comptime opts: CallOpts) u32 {
    if (comptime lp.build_config.api_trace) self.prof_label = comptime api_prof.typeLabel(T, "enumerate");
    const local = &self.local;

    const info = PropertyCallbackInfo{ .handle = handle };
    return _getEnumerator(T, local, func, info, opts) catch |err| {
        handleError(T, @TypeOf(func), local, err, info);
        return js.Intercepted.no;
    };
}

fn _getEnumerator(comptime T: type, local: *const Local, func: anytype, info: PropertyCallbackInfo, comptime opts: CallOpts) !u32 {
    const F = @TypeOf(func);
    var args: ParameterTypes(F) = undefined;
    @field(args, "0") = try TaggedOpaque.fromJS(*T, info.getThis());
    if (@typeInfo(F).@"fn".param_types.len == 2) {
        @field(args, "1") = getGlobalArg(@TypeOf(args.@"1"), local.ctx);
    }
    const ret = @call(.auto, func, args);
    return handleIndexedReturn(T, F, true, local, ret, info, opts);
}

pub fn getIndexQuery(self: *Caller, comptime T: type, func: anytype, idx: u32, handle: *const v8.PropertyCallbackInfo) u32 {
    if (comptime lp.build_config.api_trace) self.prof_label = comptime api_prof.typeLabel(T, "index query");
    const local = &self.local;

    const info = PropertyCallbackInfo{ .handle = handle };
    return _getIndexQuery(T, local, func, idx, info) catch |err| {
        handleError(T, @TypeOf(func), local, err, info);
        return js.Intercepted.no;
    };
}

fn _getIndexQuery(comptime T: type, local: *const Local, func: anytype, idx: u32, info: PropertyCallbackInfo) !u32 {
    const F = @TypeOf(func);
    var args: ParameterTypes(F) = undefined;
    @field(args, "0") = try TaggedOpaque.fromJS(*T, info.getThis());
    @field(args, "1") = idx;
    if (@typeInfo(F).@"fn".param_types.len == 3) {
        @field(args, "2") = getGlobalArg(@TypeOf(args.@"2"), local.ctx);
    }
    return queryReturn(local, @call(.auto, func, args), info);
}

pub fn getNamedQuery(self: *Caller, comptime T: type, func: anytype, name: *const v8.Name, handle: *const v8.PropertyCallbackInfo) u32 {
    if (comptime lp.build_config.api_trace) self.prof_label = comptime api_prof.typeLabel(T, "named query");
    const local = &self.local;

    const info = PropertyCallbackInfo{ .handle = handle };
    return _getNamedQuery(T, local, func, name, info) catch |err| {
        handleError(T, @TypeOf(func), local, err, info);
        return js.Intercepted.no;
    };
}

fn _getNamedQuery(comptime T: type, local: *const Local, func: anytype, name: *const v8.Name, info: PropertyCallbackInfo) !u32 {
    const F = @TypeOf(func);
    var args: ParameterTypes(F) = undefined;
    @field(args, "0") = try TaggedOpaque.fromJS(*T, info.getThis());
    @field(args, "1") = try nameToString(local, @TypeOf(args.@"1"), name);
    if (@typeInfo(F).@"fn".param_types.len == 3) {
        @field(args, "2") = getGlobalArg(@TypeOf(args.@"2"), local.ctx);
    }
    return queryReturn(local, @call(.auto, func, args), info);
}

// A query callback either returns a bool (true -> the property exists as an
// enumerable, writable, configurable data property, PropertyAttribute.None)
// or the v8.PropertyAttribute bits directly (e.g. v8.ReadOnly).
// error.NotHandled falls through to the ordinary property lookup.
fn queryReturn(local: *const Local, ret: anytype, info: PropertyCallbackInfo) !u32 {
    const val = switch (@typeInfo(@TypeOf(ret))) {
        .error_union => |eu| ret catch |err| {
            if (comptime isInErrorSet(error.NotHandled, eu.error_set)) {
                if (err == error.NotHandled) {
                    return js.Intercepted.no;
                }
            }
            return err;
        },
        else => ret,
    };
    if (@TypeOf(val) == bool) {
        if (val == false) {
            return js.Intercepted.no;
        }
        info.getReturnValue().set(try local.zigValueToJs(@as(u32, v8.None), .{}));
    } else {
        info.getReturnValue().set(try local.zigValueToJs(@as(u32, val), .{}));
    }
    return js.Intercepted.yes;
}

fn handleIndexedReturn(comptime T: type, comptime F: type, comptime with_value: bool, local: *const Local, ret: anytype, info: PropertyCallbackInfo, comptime opts: CallOpts) !u32 {
    // need to unwrap this error immediately for when opts.null_as_undefined == true
    // and we need to compare it to null;
    const non_error_ret = switch (@typeInfo(@TypeOf(ret))) {
        .error_union => |eu| blk: {
            break :blk ret catch |err| {
                // We can't compare err == error.NotHandled if error.NotHandled
                // isn't part of the possible error set. So we first need to check
                // if error.NotHandled is part of the error set.
                if (isInErrorSet(error.NotHandled, eu.error_set)) {
                    if (err == error.NotHandled) {
                        return js.Intercepted.no;
                    }
                }
                handleError(T, F, local, err, info);
                return js.Intercepted.no;
            };
        },
        else => ret,
    };

    if (comptime with_value) {
        info.getReturnValue().set(try local.zigValueToJs(non_error_ret, opts));
    }
    return js.Intercepted.yes;
}

// Setter/deleter interceptors normally return void: intercepting is enough
// to mark the operation successful. When they return a bool instead, it is
// forwarded as the v8 return value; false marks the operation as failed,
// which makes v8 throw a TypeError in strict mode.
fn returnsBool(comptime F: type) bool {
    const RT = @typeInfo(F).@"fn".return_type.?;
    return switch (@typeInfo(RT)) {
        .error_union => |eu| eu.payload == bool,
        else => RT == bool,
    };
}

fn isInErrorSet(err: anyerror, comptime T: type) bool {
    inline for (@typeInfo(T).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return true;
    }
    return false;
}

fn nameToString(local: *const Local, comptime T: type, name: *const v8.Name) !T {
    const handle = @as(*const v8.String, @ptrCast(name));
    if (T == string.String) {
        return js.String.toSSO(.{ .local = local, .handle = handle }, false);
    }
    if (T == string.Global) {
        return js.String.toSSO(.{ .local = local, .handle = handle }, true);
    }
    return try js.String.toSlice(.{ .local = local, .handle = handle });
}

// Per Web IDL, exceptions belong to the operation's relevant realm — the
// receiver's — which differs from the calling realm for cross-realm calls
// (v8 API callbacks run in the caller's context, and our JS wrappers are
// shared across the page's contexts). For DOM nodes, the relevant realm is
// the node document's frame; otherwise fall back to the calling realm.
fn errorLocal(comptime T: type, local: *const Local, info: anytype) Local {
    if (@TypeOf(info) != FunctionCallbackInfo) {
        return local.*;
    }

    const frame = switch (local.ctx.global) {
        .frame => |f| f,
        .worker => return local.*,
    };

    const Node = @import("../webapi/Node.zig");
    const Document = @import("../webapi/Document.zig");

    const is_node_type = comptime blk: {
        if (@typeInfo(T) != .@"struct" or !@hasDecl(T, "JsApi")) break :blk false;
        break :blk @import("bridge.zig").inheritsOrIs(T.JsApi, Node.JsApi);
    };
    if (comptime !is_node_type) {
        return local.*;
    }

    const instance = TaggedOpaque.fromJS(*T, info.getThis()) catch return local.*;
    const node = protoNode(T, instance);

    const doc: *Document = node.ownerDocument(frame) orelse switch (node._type) {
        .document => node.subtype(Document),
        else => return local.*,
    };
    const doc_frame = doc._frame orelse return local.*;
    if (doc_frame == frame) {
        return local.*;
    }

    const ctx = doc_frame.js;
    const local_v8_context: *const v8.Context = @ptrCast(v8.v8__Global__Get(&ctx.handle, ctx.isolate.handle) orelse return local.*);
    return .{
        .ctx = ctx,
        .handle = local_v8_context,
        .call_arena = ctx.call_arena,
        .isolate = ctx.isolate,
    };
}

// Upcast a Node-descendant instance to *Node by walking the Proto chain.
// Not every node type defines an asNode() helper (e.g. Comment, Text), but
// inheritsOrIs guarantees Node is in the chain
fn protoNode(comptime T: type, instance: *T) *@import("../webapi/Node.zig") {
    if (T == @import("../webapi/Node.zig")) {
        return instance;
    }
    return protoNode(reflect.Proto(T).?, Factory.protoOf(instance));
}

fn handleError(comptime T: type, comptime F: type, local: *const Local, err: anyerror, info: anytype) void {
    const isolate = local.isolate;

    if (comptime lp.IS_DEBUG and @TypeOf(info) == FunctionCallbackInfo) {
        if (log.enabled(.js, .debug)) {
            const DOMException = @import("../webapi/DOMException.zig");
            if (DOMException.fromError(err) == null) {
                // This isn't a DOMException, let's log it
                logFunctionCallError(local, @typeName(T), @typeName(F), err, info);
            }
        }
    }

    // early exit
    switch (err) {
        error.TryCatchRethrow => return,
        // A JS exception is already pending in the isolate (e.g. a value's
        // toString threw during argument conversion); throwing anything here
        // would replace the original exception the script expects to see.
        error.JsException => return,
        // The termination exception is pending; throwing here would replace
        // it with a catchable Error, letting the killed script keep running.
        error.ExecutionTerminated => return,
        else => {},
    }

    const err_local = errorLocal(T, local, info);
    const env = local.ctx.env;
    const raw_message = env.error_message orelse "";
    env.error_message = null;
    // Only a reason given through Context.fail gets the operation's prefix.
    const message = if (env.error_message_is_reason) withOperation(local, info, raw_message) else raw_message;
    env.error_message_is_reason = false;

    if (comptime lp.build_config.api_trace) {
        var label_buf: [256]u8 = undefined;
        const label = if (@TypeOf(info) == FunctionCallbackInfo) operationLabel(local, info, &label_buf) orelse "?" else "?";
        std.debug.print("API-THROW {s}: {s} \"{s}\"\n", .{ label, @errorName(err), raw_message });
    }

    const js_err: *const v8.Value = blk: {
        // Error constructors use the isolate's current context: enter the
        // receiver's realm so the exception gets its prototypes.
        const entered = err_local.ctx != local.ctx;
        if (entered) v8.v8__Context__Enter(err_local.handle);
        defer if (entered) v8.v8__Context__Exit(err_local.handle);

        break :blk switch (err) {
            error.InvalidArgument => isolate.createTypeError("invalid argument"),
            error.TypeError => isolate.createTypeError(message),
            error.RangeError => isolate.createRangeError(message),
            error.InvalidStringLength => isolate.createRangeError("Invalid string length"),
            error.OutOfMemory => isolate.createError("out of memory"),
            error.IllegalConstructor => isolate.createTypeError(withOperation(local, info, "Illegal constructor")),
            error.IllegalInvocation => isolate.createTypeError(withOperation(local, info, "Illegal invocation")),
            error.TryCatchRethrow, error.JsException => unreachable, // early exited a few lines up
            else => domExceptionWithMessage(&err_local, err, message) orelse
                domExceptionToJs(&err_local, err) orelse isolate.createError(@errorName(err)),
        };
    };

    if (comptime returnsPromise(F) and @TypeOf(info) == FunctionCallbackInfo) {
        rejectOperation(&err_local, .{ .local = &err_local, .handle = js_err }, info);
        return;
    }

    const js_exception = isolate.throwException(js_err);
    info.getReturnValue().setValueHandle(js_exception);
}

// An operation that returns a promise must not throw. It rejects.
fn rejectOperation(err_local: *const Local, value: js.Value, info: FunctionCallbackInfo) void {
    const resolver = js.PromiseResolver.init(err_local);
    resolver.rejectValue(value) catch |err| {
        log.err(.bug, "rejectOperation", .{ .err = err });
    };
    info.getReturnValue().set(resolver.promise().toValue());
}

fn returnsPromise(comptime F: type) bool {
    const R = @typeInfo(F).@"fn".return_type orelse return false;
    const payload = switch (@typeInfo(R)) {
        .error_union => |eu| eu.payload,
        else => R,
    };
    return payload == js.Promise;
}

// Convert a Zig error to a DOMException. If the error is unknown, return null.
// A reason given through Context.fail, prefixed with the operation the way
// Blink words it. A reason that already names it is kept as it is.
fn withOperation(local: *const Local, info: anytype, message: []const u8) []const u8 {
    if (message.len == 0 or namesOperation(message)) return message;
    if (@TypeOf(info) != FunctionCallbackInfo) return message;
    var buf: [256]u8 = undefined;
    const label = operationLabel(local, info, &buf) orelse return message;
    const arena = local.call_arena;
    if (info.isConstructCall()) {
        return std.fmt.allocPrint(arena, "Failed to construct '{s}': {s}", .{ label, message }) catch message;
    }
    const dot = std.mem.findScalarLast(u8, label, '.') orelse return message;
    const iface = label[0..dot];
    const member = label[dot + 1 ..];
    // A dictionary member's reason ("Failed to read the 'x' property from
    // 'SomeOptions': ...") nests in the operation's, as in Blink; only the
    // accessor's own prefix isn't repeated.
    const head = if (std.mem.endsWith(u8, member, "="))
        std.fmt.allocPrint(arena, "Failed to set the '{s}' property on '{s}': ", .{ member[0 .. member.len - 1], iface })
    else if (std.mem.endsWith(u8, member, "?"))
        std.fmt.allocPrint(arena, "Failed to read the '{s}' property from '{s}': ", .{ member[0 .. member.len - 1], iface })
    else
        std.fmt.allocPrint(arena, "Failed to execute '{s}' on '{s}': ", .{ member, iface });
    const prefix = head catch return message;
    if (std.mem.startsWith(u8, message, prefix)) return message;
    return std.mem.concat(arena, u8, &.{ prefix, message }) catch message;
}

fn namesOperation(message: []const u8) bool {
    inline for (.{ "Failed to execute '", "Failed to construct '" }) |prefix| {
        if (std.mem.startsWith(u8, message, prefix)) return true;
    }
    return false;
}

fn domExceptionWithMessage(local: *const Local, err: anyerror, message: []const u8) ?*const v8.Value {
    if (message.len == 0) return null;
    const DOMException = @import("../webapi/DOMException.zig");
    var ex = DOMException.fromError(err) orelse return null;
    // The exception outlives the call.
    ex._custom_message = local.ctx.arena.dupe(u8, message) catch return null;
    const value = local.zigValueToJs(ex, .{}) catch return null;
    return value.handle;
}

fn domExceptionToJs(local: *const Local, err: anyerror) ?*const v8.Value {
    const DOMException = @import("../webapi/DOMException.zig");
    const ex = DOMException.fromError(err) orelse return null;
    const value = local.zigValueToJs(ex, .{}) catch return local.isolate.createError("internal error");
    return value.handle;
}

// This is extracted to speed up compilation. When left inlined in handleError,
// this can add as much as 10 seconds of compilation time.
fn logFunctionCallError(local: *const Local, type_name: []const u8, func: []const u8, err: anyerror, info: FunctionCallbackInfo) void {
    const args_dump = serializeFunctionArgs(local, info) catch "failed to serialize args";
    log.debug(.js, "function call error", .{
        .type = type_name,
        .func = func,
        .err = err,
        .args = args_dump,
        .stack = local.stackTrace() catch |err1| @errorName(err1),
    });
}

fn serializeFunctionArgs(local: *const Local, info: FunctionCallbackInfo) ![]const u8 {
    var buf = std.Io.Writer.Allocating.init(local.call_arena);

    const separator = log.separator();
    for (0..info.length()) |i| {
        try buf.writer.print("{s}{d} - ", .{ separator, i + 1 });
        const js_value = info.getArg(@intCast(i), local);
        try js_value.format(&buf.writer);
    }
    return buf.written();
}

// Takes a function, and returns a tuple for its argument. Used when we
// @call a function
fn ParameterTypes(comptime F: type) type {
    const param_types = @typeInfo(F).@"fn".param_types;
    var types: [param_types.len]type = undefined;

    inline for (param_types, 0..) |param_type, i| {
        types[i] = param_type.?;
    }

    return @Tuple(&types);
}

fn tupleFieldName(comptime i: usize) [:0]const u8 {
    return switch (i) {
        0 => "0",
        1 => "1",
        2 => "2",
        3 => "3",
        4 => "4",
        5 => "5",
        6 => "6",
        7 => "7",
        8 => "8",
        9 => "9",
        else => std.fmt.comptimePrint("{d}", .{i}),
    };
}

fn isFrame(comptime T: type) bool {
    return T == *Frame or T == *const Frame;
}

fn isPage(comptime T: type) bool {
    return T == *Page or T == *const Page;
}

fn isExecution(comptime T: type) bool {
    return T == *js.Execution or T == *const js.Execution;
}

fn getGlobalArg(comptime T: type, ctx: *Context) T {
    if (comptime isFrame(T)) {
        return switch (ctx.global) {
            .frame => |frame| frame,
            .worker => unreachable,
        };
    }

    if (comptime isPage(T)) {
        return ctx.page;
    }

    if (comptime isExecution(T)) {
        return &ctx.execution;
    }

    @compileError("Unsupported global arg type: " ++ @typeName(T));
}

// These wrap the raw v8 C API to provide a cleaner interface.
pub const FunctionCallbackInfo = struct {
    handle: *const v8.FunctionCallbackInfo,

    pub fn length(self: FunctionCallbackInfo) u32 {
        return @intCast(v8.v8__FunctionCallbackInfo__Length(self.handle));
    }

    pub fn getArg(self: FunctionCallbackInfo, index: u32, local: *const js.Local) js.Value {
        return .{ .local = local, .handle = v8.v8__FunctionCallbackInfo__INDEX(self.handle, @intCast(index)).? };
    }

    pub fn getData(self: FunctionCallbackInfo) ?*anyopaque {
        const data = v8.v8__FunctionCallbackInfo__Data(self.handle) orelse return null;
        return v8.v8__External__Value(@ptrCast(data));
    }

    pub fn getThis(self: FunctionCallbackInfo) *const v8.Object {
        return v8.v8__FunctionCallbackInfo__This(self.handle).?;
    }

    pub fn getReturnValue(self: FunctionCallbackInfo) ReturnValue {
        var rv: v8.ReturnValue = undefined;
        v8.v8__FunctionCallbackInfo__GetReturnValue(self.handle, &rv);
        return .{ .handle = rv };
    }

    fn isConstructCall(self: FunctionCallbackInfo) bool {
        return v8.v8__FunctionCallbackInfo__IsConstructCall(self.handle);
    }
};

pub const PropertyCallbackInfo = struct {
    handle: *const v8.PropertyCallbackInfo,

    pub fn getThis(self: PropertyCallbackInfo) *const v8.Object {
        return v8.v8__PropertyCallbackInfo__This(self.handle).?;
    }

    pub fn getReturnValue(self: PropertyCallbackInfo) ReturnValue {
        var rv: v8.ReturnValue = undefined;
        v8.v8__PropertyCallbackInfo__GetReturnValue(self.handle, &rv);
        return .{ .handle = rv };
    }
};

const ReturnValue = struct {
    handle: v8.ReturnValue,

    pub fn set(self: ReturnValue, value: anytype) void {
        const T = @TypeOf(value);
        if (T == *const v8.Object) {
            self.setValueHandle(@ptrCast(value));
        } else if (T == *const v8.Value) {
            self.setValueHandle(value);
        } else if (T == js.Value) {
            self.setValueHandle(value.handle);
        } else {
            @compileError("Unsupported type for ReturnValue.set: " ++ @typeName(T));
        }
    }

    fn setValueHandle(self: ReturnValue, handle: *const v8.Value) void {
        v8.v8__ReturnValue__Set(self.handle, handle);
    }
};

pub const Function = struct {
    pub const Opts = struct {
        noop: bool = false,
        static: bool = false,
        wpt_only: bool = false,
        deletable: bool = true,
        // Accessors only: false for a non-enumerable property.
        enumerable: bool = true,
        as_typed_array: bool = false,
        null_as_undefined: bool = false,
        cache: ?Caching = null,
        embedded_receiver: bool = false,
        exposed: Exposed = .both,
        ce_reactions: bool = false,
        js_name: ?[:0]const u8 = null,
        unforgeable: bool = false,
        // The function's `length` where it isn't what the parameters give,
        // e.g. an optional argument that Chrome counts.
        length: ?usize = null,
        // Accessors only: defined only where this returns true, for what
        // depends on the V8 linked in.
        when: ?*const fn () bool = null,
        // A Web IDL overloaded operation: Blink resolves the overload, which
        // checks the argument count, before it checks the receiver.
        overloaded: bool = false,

        pub const Exposed = enum { both, window, worker };

        // We support two ways to cache a value directly into a v8::Object. The
        // difference between the two is like the difference between a Map
        // and a Struct.
        // 1 - Using the object's internal fields. Think of this as
        //     adding a field to the struct. It's fast, but the space is reserved
        //     upfront for _every_ instance, whether we use it or not.
        //
        // 2 - Using the object's private state with a v8::Private key. Think of
        //     this as a HashMap. It takes no memory if the cache isn't used
        //     but has overhead when used.
        //
        // Consider `window.document`, (1) we have relatively few Window objects,
        // (2) They all have a document and (3) The document is accessed _a lot_.
        // An internal field makes sense.
        //
        // Consider `node.childNodes`, (1) we can have 20K+ node objects, (2)
        // 95% of nodes will never have their .childNodes access by JavaScript.
        // Private map lookup makes sense.
        pub const Caching = union(enum) {
            internal: u8,
            private: []const u8,
        };
    };

    pub fn call(comptime T: type, info_handle: *const v8.FunctionCallbackInfo, func: anytype, comptime opts: Opts) void {
        const v8_isolate = v8.v8__FunctionCallbackInfo__GetIsolate(info_handle).?;
        if (comptime lp.build_config.api_trace) {
            api_trace.note(v8_isolate, info_handle);
        }
        const prof_start = if (comptime lp.build_config.api_trace) api_prof.begin() else {};
        defer if (comptime lp.build_config.api_trace) api_prof.end(v8_isolate, info_handle, prof_start);
        const ctx, const v8_context = Context.fromIsolate(.{ .handle = v8_isolate }) orelse {
            throwDetachedError(v8_isolate);
            return;
        };
        if (refuseIfTerminating(ctx, v8_isolate)) {
            return;
        }
        const info = FunctionCallbackInfo{ .handle = info_handle };

        var cache_state: CacheState = undefined;
        if (comptime opts.cache) |cache| {
            // This API is a bit weird. On
            if (respondFromCache(cache, ctx, v8_context, info, &cache_state)) {
                // Value was fetched from the cache and returned already
                return;
            } else {
                // Cache miss: cache_state will have been populated
            }
        }

        var caller: Caller = undefined;
        caller.initWithContext(ctx, v8_context);
        defer caller.deinit();

        // [CEReactions] entry: open a reactions scope so any custom-element
        // callbacks queued by DOM mutation inside `func` fire after it
        // returns, never mid-algorithm.
        var ce_checkpoint: usize = undefined;
        const ce_frame: ?*Frame = if (comptime opts.ce_reactions) switch (ctx.global) {
            .frame => |frame| frame,
            .worker => null,
        } else null;

        if (comptime opts.ce_reactions) {
            if (ce_frame) |frame| {
                ce_checkpoint = frame._ce_reactions.push();
            }
        }
        defer if (comptime opts.ce_reactions) {
            if (ce_frame) |frame| {
                frame._ce_reactions.popAndInvoke(ce_checkpoint, frame);
            }
        };

        const js_value = if (comptime returnsPromise(@TypeOf(func)))
            callRejecting(T, &caller.local, info, func, opts) orelse return
        else
            _call(T, &caller.local, info, func, opts) catch |err| {
                handleError(T, @TypeOf(func), &caller.local, err, info);
                return;
            };

        if (comptime opts.cache) |cache| {
            cache_state.save(cache, js_value);
        }
    }

    /// `_call` for an operation that returns a promise, which WebIDL says must
    /// never throw: an exception the page's own code throws while it runs (a
    /// getter or toString during argument conversion, say) rejects the promise
    /// it returns instead. A terminating execution still propagates, and so
    /// does an exception left behind by a call that otherwise succeeded, as
    /// before. The returned value on success; null once the call has set its
    /// rejection (or thrown).
    fn callRejecting(comptime T: type, local: *const Local, info: FunctionCallbackInfo, func: anytype, comptime opts: Opts) ?js.Value {
        var try_catch: js.TryCatch = undefined;
        try_catch.init(local);
        defer try_catch.deinit();

        const js_value = _call(T, local, info, func, opts) catch |err| {
            if (try_catch.hasCaught()) {
                if (local.ctx.env.terminatePending() == false) {
                    if (try_catch.exceptionValue()) |exception| {
                        const err_local = errorLocal(T, local, info);
                        rejectOperation(&err_local, exception, info);
                        return null;
                    }
                }
                try_catch.rethrow();
            }
            handleError(T, @TypeOf(func), local, err, info);
            return null;
        };
        if (try_catch.hasCaught()) {
            try_catch.rethrow();
        }
        return js_value;
    }

    fn _call(comptime T: type, local: *const Local, info: FunctionCallbackInfo, func: anytype, comptime opts: Opts) !js.Value {
        const F = @TypeOf(func);
        var args: ParameterTypes(F) = undefined;
        if (comptime opts.static) {
            args = try getArgs(F, 0, local, info);
        } else if (comptime opts.embedded_receiver) {
            args = try getArgs(F, 1, local, info);
            @field(args, "0") = @ptrCast(@alignCast(info.getData() orelse unreachable));
        } else {
            // The receiver first, as Web IDL checks it before the arguments.
            // V8's signature check does it for most operations; a promise-
            // returning one has none, as it must reject rather than throw.
            if (comptime opts.overloaded) {
                args = try getArgs(F, 1, local, info);
                @field(args, "0") = try receiver(T, comptime returnsPromise(F), local, info.getThis());
            } else {
                const this = try receiver(T, comptime returnsPromise(F), local, info.getThis());
                args = try getArgs(F, 1, local, info);
                @field(args, "0") = this;
            }
        }
        const res = @call(.auto, func, args);
        const js_value = try local.zigValueToJs(res, .{
            .as_typed_array = opts.as_typed_array,
            .null_as_undefined = opts.null_as_undefined,
        });
        info.getReturnValue().set(js_value);
        return js_value;
    }

    // We can cache a value directly into the v8::Object so that our callback to fetch a property
    // can be fast. Generally, think of it like this:
    //   fn callback(handle: *const v8.FunctionCallbackInfo) callconv(.c) void {
    //       const js_obj = info.getThis();
    //       const cached_value = js_obj.getFromCache("Nodes.childNodes");
    //       info.returnValue().set(cached_value);
    //   }
    //
    // That above pseudocode snippet is largely what this respondFromCache is doing.
    // But on miss, it's also setting the `cache_state` with all of the data it
    // got checking the cache, so that, once we get the value from our Zig code,
    // it's quick to store in the v8::Object for subsequent calls.
    fn respondFromCache(comptime cache: Opts.Caching, ctx: *Context, v8_context: *const v8.Context, info: FunctionCallbackInfo, cache_state: *CacheState) bool {
        const js_this = info.getThis();
        const return_value = info.getReturnValue();

        switch (cache) {
            .internal => |idx| {
                // Defensive check: verify object has enough internal fields.
                // This guards against edge cases where signature check passes but
                // the receiver doesn't have expected internal fields (e.g., global
                // proxy vs global object, cross-context scenarios).
                if (v8.v8__Object__InternalFieldCount(js_this) <= idx) {
                    if (comptime lp.IS_DEBUG) {
                        std.debug.assert(false);
                    }
                    return false;
                }

                if (v8.v8__Object__GetInternalField(js_this, idx)) |cached| {
                    // means we can't cache undefined, since we can't tell the
                    // difference between "it isn't in the cache" and  "it's
                    // in the cache with a value of undefined"
                    if (!v8.v8__Value__IsUndefined(cached)) {
                        return_value.set(cached);
                        return true;
                    }
                }

                // store this so that we can quickly save the result into the cache
                cache_state.* = .{
                    .js_this = js_this,
                    .v8_context = v8_context,
                    .mode = .{ .internal = idx },
                };
            },
            .private => |private_symbol| {
                const global_handle = &@field(ctx.env.private_symbols, private_symbol).handle;
                const private_key: *const v8.Private = v8.v8__Global__Get(global_handle, ctx.isolate.handle).?;
                if (v8.v8__Object__GetPrivate(js_this, v8_context, private_key)) |cached| {
                    // This means we can't cache "undefined", since we can't tell
                    // the difference between a (a) undefined == not in the cache
                    // and (b) undefined == the cache value.  If this becomes
                    // important, we can check HasPrivate first. But that requires
                    // calling HasPrivate then GetPrivate.
                    if (!v8.v8__Value__IsUndefined(cached)) {
                        return_value.set(cached);
                        return true;
                    }
                }

                // store this so that we can quickly save the result into the cache
                cache_state.* = .{
                    .js_this = js_this,
                    .v8_context = v8_context,
                    .mode = .{ .private = private_key },
                };
            },
        }

        // cache miss
        return false;
    }

    const CacheState = struct {
        js_this: *const v8.Object,
        v8_context: *const v8.Context,
        mode: union(enum) {
            internal: u8,
            private: *const v8.Private,
        },

        pub fn save(self: *const CacheState, comptime cache: Opts.Caching, js_value: js.Value) void {
            if (comptime cache == .internal) {
                v8.v8__Object__SetInternalField(self.js_this, self.mode.internal, js_value.handle);
            } else {
                var out: v8.MaybeBool = undefined;
                v8.v8__Object__SetPrivate(self.js_this, self.v8_context, self.mode.private, js_value.handle, &out);
            }
        }
    };
};

// If we call a method in javascript: cat.lives('nine');
//
// Then we'd expect a Zig function with 2 parameters: a self and the string.
// In this case, offset == 1. Offset is always 1 for setters or methods.
//
// Offset is always 0 for constructors.
//
// For constructors, setters and methods, we can further increase offset + 1
// if the first parameter is an instance of Page/Frame/Execution.

// Only fold errors we don't recognize into InvalidArgument; let
// domain-meaningful ones (e.g. InvalidCharacterError from a String.OneByte
// param) propagate so handleError can map them to the right DOMException.
// Compared by name because the per-type instantiation of jsValueToZig may not
// include such errors in its inferred error set.
fn argToZig(comptime T: type, local: *const Local, js_val: js.Value) !T {
    return local.jsValueToZig(T, js_val) catch |err| {
        if (err == error.JsException or err == error.ExecutionTerminated) {
            // an exception thrown by user code (e.g. a toString getter), or
            // the termination, is pending; propagate it untouched
            return err;
        }
        if (err == error.TypeError and local.ctx.env.error_message_is_reason) {
            // the conversion gave its reason ("Cannot convert a Symbol value
            // to a number"), which gets the operation's prefix
            return error.TypeError;
        }
        const DOMException = @import("../webapi/DOMException.zig");
        if (DOMException.fromError(err) != null) {
            return err;
        }
        return error.InvalidArgument;
    };
}

/// An operation's `this` as its interface's Zig type, or IllegalInvocation,
/// which Chrome reports as "Failed to execute 'op' on 'Iface': Illegal
/// invocation". An empty type's objects hold nothing that says what made
/// them, so when V8 did no signature check (`unchecked`), it asks V8 whether
/// the interface's template did.
fn receiver(comptime T: type, comptime unchecked: bool, local: *const Local, this: *const v8.Object) !*T {
    const JsApi = js.bridge.Struct(T).JsApi;
    if (comptime unchecked and @hasDecl(JsApi.Meta, "empty_with_no_proto")) {
        if (js.Snapshot.templateHasInstance()) |hasInstance| {
            if (!hasInstance(local.ctx.templates[JsApi.Meta.class_id], @ptrCast(this))) {
                return error.IllegalInvocation;
            }
        }
    }
    return TaggedOpaque.fromJS(*T, this) catch error.IllegalInvocation;
}

fn getArgs(comptime F: type, comptime offset: usize, local: *const Local, info: FunctionCallbackInfo) !ParameterTypes(F) {
    var args: ParameterTypes(F) = undefined;

    const params = @typeInfo(F).@"fn".param_types[offset..];
    // Except for the constructor, the first parameter is always `self`
    // This isn't something we'll bind from JS, so skip it.
    const params_to_map = blk: {
        if (params.len == 0) {
            return args;
        }

        // If the last parameter is Frame/Page/Execution, set it from
        // context and exclude it from our params slice, because we don't want
        // to bind it to a JS argument.
        const LastParamType = params[params.len - 1].?;
        if (comptime isFrame(LastParamType) or isPage(LastParamType) or isExecution(LastParamType)) {
            @field(args, tupleFieldName(params.len - 1 + offset)) = getGlobalArg(LastParamType, local.ctx);
            break :blk params[0 .. params.len - 1];
        }

        // we have neither a Frame/Page/Execution nor a JsObject.
        // All params must be bound to a JavaScript value.
        break :blk params;
    };

    if (params_to_map.len == 0) {
        return args;
    }

    const js_parameter_count = info.length();

    // A trailing js.Variadic(T) takes every argument after the fixed ones.
    const LastJsParam = params_to_map[params_to_map.len - 1].?;
    const fixed_params = comptime if (isVariadic(LastJsParam)) params_to_map[0 .. params_to_map.len - 1] else params_to_map;

    inline for (fixed_params, 0..) |param_type, i| {
        const field_index = comptime i + offset;
        if (comptime isFrame(param_type.?)) {
            @compileError("Frame must be the last parameter: " ++ @typeName(F));
        } else if (comptime isPage(param_type.?)) {
            @compileError("Page must be the last parameter: " ++ @typeName(F));
        } else if (comptime isExecution(param_type.?)) {
            @compileError("Execution must be the last parameter: " ++ @typeName(F));
        } else if (comptime isVariadic(param_type.?)) {
            @compileError("Variadic must be the last JS parameter: " ++ @typeName(F));
        } else if (i >= js_parameter_count) {
            if (@typeInfo(param_type.?) != .optional) {
                return notEnoughArguments(local, info, comptime requiredCount(fixed_params), js_parameter_count);
            }
            @field(args, tupleFieldName(field_index)) = null;
        } else {
            @field(args, tupleFieldName(field_index)) = argToZig(param_type.?, local, info.getArg(@intCast(i), local)) catch |err| {
                if (err == error.InvalidArgument) {
                    if (comptime interfaceName(param_type.?)) |iface| {
                        return wrongInterface(local, info, i + 1, iface);
                    }
                }
                return err;
            };
        }
    }

    if (comptime isVariadic(LastJsParam)) {
        const T = LastJsParam.js_variadic;
        const first = fixed_params.len;
        const values = try local.call_arena.alloc(T, js_parameter_count -| first);
        for (values, first..) |*value, i| {
            value.* = try argToZig(T, local, info.getArg(@intCast(i), local));
        }
        @field(args, tupleFieldName(first + offset)) = .{ .values = values };
    }

    return args;
}

// The interface a parameter takes, when it takes a platform object.
fn interfaceName(comptime T: type) ?[]const u8 {
    const P = switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
    if (P == js.Function or P == js.Function.Global) return "Function";
    const ptr = switch (@typeInfo(P)) {
        .pointer => |ptr| ptr,
        else => return null,
    };
    if (ptr.size != .one or @typeInfo(ptr.child) != .@"struct" or !@hasDecl(ptr.child, "JsApi")) return null;
    if (!@hasDecl(ptr.child.JsApi.Meta, "name")) return null;
    return ptr.child.JsApi.Meta.name;
}

// The operation's "Interface.member" label (see notEnoughArguments).
fn operationLabel(local: *const Local, info: FunctionCallbackInfo, buf: []u8) ?[]const u8 {
    const data = v8.v8__FunctionCallbackInfo__Data(info.handle) orelse return null;
    if (!v8.v8__Value__IsString(data)) return null;
    const n = v8.v8__String__WriteUtf8(@ptrCast(data), local.isolate.handle, buf.ptr, buf.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
    return buf[0..n];
}

// Failed to execute 'appendChild' on 'Node': parameter 1 is not of type 'Node'.
fn wrongInterface(local: *const Local, info: FunctionCallbackInfo, position: usize, comptime iface: []const u8) error{ TypeError, InvalidArgument } {
    var buf: [256]u8 = undefined;
    const label = operationLabel(local, info, &buf) orelse return error.InvalidArgument;
    const tail = "parameter {d} is not of type '" ++ iface ++ "'.";
    const message = blk: {
        if (info.isConstructCall()) {
            break :blk std.fmt.allocPrint(local.call_arena, "Failed to construct '{s}': " ++ tail, .{ label, position });
        }
        const dot = std.mem.findScalarLast(u8, label, '.') orelse return error.InvalidArgument;
        break :blk std.fmt.allocPrint(local.call_arena, "Failed to execute '{s}' on '{s}': " ++ tail, .{ label[dot + 1 ..], label[0..dot], position });
    } catch return error.InvalidArgument;
    return local.typeError(message);
}

fn requiredCount(comptime params: anytype) usize {
    var count: usize = 0;
    for (params) |param_type| {
        if (@typeInfo(param_type.?) != .optional) count += 1;
    }
    return count;
}

// Blink's message, built from the "Interface.member" label Snapshot gives each
// operation's callback (a constructor's is just "Interface"):
//   Failed to execute 'member' on 'Interface': 1 argument required, but only 0 present.
fn notEnoughArguments(local: *const Local, info: FunctionCallbackInfo, comptime required: usize, present: usize) error{ TypeError, InvalidArgument } {
    var buf: [256]u8 = undefined;
    const label = operationLabel(local, info, &buf) orelse return error.InvalidArgument;

    const counts = comptime std.fmt.comptimePrint("{d} argument{s} required, but only ", .{ required, if (required == 1) "" else "s" });
    const message = blk: {
        if (info.isConstructCall()) {
            break :blk std.fmt.allocPrint(local.call_arena, "Failed to construct '{s}': " ++ counts ++ "{d} present.", .{ label, present });
        }
        const dot = std.mem.findScalarLast(u8, label, '.') orelse return error.InvalidArgument;
        break :blk std.fmt.allocPrint(local.call_arena, "Failed to execute '{s}' on '{s}': " ++ counts ++ "{d} present.", .{ label[dot + 1 ..], label[0..dot], present });
    } catch return error.InvalidArgument;
    return local.typeError(message);
}

fn isVariadic(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "js_variadic");
}

/// -Dapi_trace: the tag API lines give the document or worker of `context`.
pub fn apiTraceTag(context: *const v8.Context) u32 {
    const global = v8.v8__Context__Global(context) orelse return 0;
    return @bitCast(v8.v8__Object__GetIdentityHash(global));
}

/// -Dapi_trace: how many of the next calls to print even when seen before,
/// as API* lines, so a loop's every step shows.
pub var api_trace_burst: std.atomic.Value(u32) = .init(0);

/// -Dapi_trace with LP_API_TRACE_PROF set: the time each thread spends in Web
/// API callbacks, by callback, so a long task can show where its time went
/// (LongAnimationFrames prints it as API-PROF). Only the outermost callback
/// is timed: one that runs JS (dispatchEvent, a setter that fires an event)
/// counts that JS too.
pub const api_prof = struct {
    const capacity = 1024;
    const label_max = 56;

    const Slot = struct {
        hash: u64 = 0,
        len: u8 = 0,
        label: [label_max]u8 = undefined,
        ns: u64 = 0,
        count: u32 = 0,
    };

    const Table = struct {
        slots: [capacity]Slot = @splat(.{}),
        used: u32 = 0,
        total_ns: u64 = 0,
        calls: u32 = 0,
    };

    threadlocal var table: ?*Table = null;
    threadlocal var depth: u32 = 0;
    var state: std.atomic.Value(enum(u8) { unknown, off, on }) = .init(.unknown);

    fn enabled() bool {
        return switch (state.load(.monotonic)) {
            .on => true,
            .off => false,
            .unknown => {
                const on = std.c.getenv("LP_API_TRACE_PROF") != null;
                state.store(if (on) .on else .off, .monotonic);
                return on;
            },
        };
    }

    fn now() i96 {
        return std.Io.Clock.boot.now(lp.io).toNanoseconds();
    }

    /// Before a callback runs: 0 when it isn't timed.
    fn begin() i96 {
        if (!enabled()) return 0;
        depth += 1;
        if (depth > 1) return 0;
        return now();
    }

    /// begin() for a Caller: null when profiling is off, so deinit knows.
    fn beginOptional() ?i96 {
        if (!enabled()) return null;
        return begin();
    }

    /// "CSSStyleDeclaration [named get]".
    fn typeLabel(comptime T: type, comptime kind: []const u8) []const u8 {
        const name = @typeName(T);
        const dot = comptime std.mem.findScalarLast(u8, name, '.');
        return (if (dot) |d| name[d + 1 ..] else name) ++ " [" ++ kind ++ "]";
    }

    fn end(isolate: *v8.Isolate, info_handle: *const v8.FunctionCallbackInfo, start: i96) void {
        if (!enabled()) return;
        if (start == 0) {
            depth -|= 1;
            return;
        }
        var buf: [label_max]u8 = undefined;
        const data = v8.v8__FunctionCallbackInfo__Data(info_handle) orelse {
            endLabel("?", start);
            return;
        };
        const len: usize = if (v8.v8__Value__IsString(data))
            @intCast(v8.v8__String__WriteUtf8(@ptrCast(data), isolate, &buf, label_max, v8.WRITE_REPLACE_INVALID_UTF8, null))
        else
            0;
        endLabel(buf[0..len], start);
    }

    fn endLabel(label_in: []const u8, start: i96) void {
        if (!enabled()) return;
        depth -|= 1;
        if (start == 0) return;
        const ns: u64 = @intCast(@max(now() - start, 0));
        const t = table orelse blk: {
            const created = std.heap.page_allocator.create(Table) catch return;
            created.* = .{};
            table = created;
            break :blk created;
        };
        t.total_ns += ns;
        t.calls += 1;

        const label = label_in[0..@min(label_in.len, label_max)];
        const len = label.len;
        const hash = std.hash.Wyhash.hash(0, label) | 1;
        var i: usize = @intCast(hash % capacity);
        for (0..capacity) |_| {
            const slot = &t.slots[i];
            if (slot.hash == 0) {
                if (t.used >= capacity / 2) return;
                slot.* = .{ .hash = hash, .len = @intCast(len) };
                @memcpy(slot.label[0..len], label);
                t.used += 1;
            }
            if (slot.hash == hash and std.mem.eql(u8, slot.label[0..slot.len], label)) {
                slot.ns += ns;
                slot.count += 1;
                return;
            }
            i = (i + 1) % capacity;
        }
    }

    /// A task starts on this thread.
    pub fn taskStarted() void {
        if (!enabled()) return;
        const t = table orelse return;
        t.* = .{};
    }

    /// A long task ended on this thread: its callbacks' time, the most first.
    /// A promise job that runs long on its own counts what ran since the last
    /// task started.
    pub fn taskEnded(task_us: u64, url: []const u8) void {
        if (!enabled()) return;
        const t = table orelse return;
        var top: [12]*const Slot = undefined;
        var n: usize = 0;
        for (&t.slots) |*slot| {
            if (slot.hash == 0) continue;
            var at = n;
            while (at > 0 and top[at - 1].ns < slot.ns) : (at -= 1) {}
            if (at >= top.len) continue;
            if (n < top.len) n += 1;
            var k = n - 1;
            while (k > at) : (k -= 1) top[k] = top[k - 1];
            top[at] = slot;
        }
        if (t.calls == 0) return;
        defer t.* = .{};
        mutex.lockUncancelable(lp.io);
        defer mutex.unlock(lp.io);
        std.debug.print("API-PROF @{d} task={d:.1}ms callbacks={d:.1}ms calls={d} {s}\n", .{
            log.elapsedMs(),
            @as(f64, @floatFromInt(task_us)) / 1000.0,
            @as(f64, @floatFromInt(t.total_ns)) / 1e6,
            t.calls,
            url,
        });
        for (top[0..n]) |slot| {
            std.debug.print("API-PROF   {d:.2}ms x{d} {s}\n", .{ @as(f64, @floatFromInt(slot.ns)) / 1e6, slot.count, slot.label[0..slot.len] });
        }
    }

    const mutex = &api_trace.mutex;
};

/// -Dapi_trace: prints each Web API member, by the label Snapshot gave its
/// callback, the first time each document or worker calls it with a given set
/// of arguments. Primitive arguments are shown (strings cut at 80 bytes);
/// objects only by kind.
const api_trace = struct {
    var mutex: std.Io.Mutex = .init;
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    var tags: std.AutoHashMapUnmanaged(u32, void) = .empty;

    /// With LP_API_TRACE_QUIET set, no API, API-ENC or API-SOURCE lines:
    /// printing them slows a page's tasks several times over, so their
    /// long-frame and resource timings (API-LOAF, API-RES, API-RUN) read as a
    /// plain build's would.
    var quiet: std.atomic.Value(enum(u8) { unknown, off, on }) = .init(.unknown);

    fn isQuiet() bool {
        return switch (quiet.load(.monotonic)) {
            .on => true,
            .off => false,
            .unknown => {
                const on = std.c.getenv("LP_API_TRACE_QUIET") != null;
                quiet.store(if (on) .on else .off, .monotonic);
                return on;
            },
        };
    }

    fn note(isolate: *v8.Isolate, info_handle: *const v8.FunctionCallbackInfo) void {
        if (isQuiet()) return;
        const data = v8.v8__FunctionCallbackInfo__Data(info_handle) orelse return;
        if (!v8.v8__Value__IsString(data)) return;
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const len = v8.v8__String__WriteUtf8(@ptrCast(data), isolate, &buf, 128, v8.WRITE_REPLACE_INVALID_UTF8, null);
        w.end = len;

        const argc: usize = @intCast(v8.v8__FunctionCallbackInfo__Length(info_handle));
        // A shader's whole source: the line below keeps only 80 bytes.
        if (argc >= 2 and std.mem.endsWith(u8, buf[0..len], ".shaderSource")) {
            const source = v8.v8__FunctionCallbackInfo__INDEX(info_handle, 1).?;
            if (v8.v8__Value__IsString(source)) noteSource(isolate, buf[0..len], source);
        }
        // A font made from bytes: their size and start, to tell a real font
        // from a probe's filler.
        if (argc >= 2 and std.mem.eql(u8, buf[0..len], "FontFace")) {
            noteBytes(buf[0..len], v8.v8__FunctionCallbackInfo__INDEX(info_handle, 1).?);
        }
        // Code a page hands a worker to run, whole.
        if (argc >= 1 and (std.mem.endsWith(u8, buf[0..len], "Worker.postMessage") or std.mem.endsWith(u8, buf[0..len], ".createScript"))) {
            const code = v8.v8__FunctionCallbackInfo__INDEX(info_handle, 0).?;
            if (v8.v8__Value__IsString(code) and v8.v8__String__Utf8Length(@ptrCast(code), isolate) > 80) noteSource(isolate, buf[0..len], code);
        }
        // Style text a page copies in, such as a widget's CSS.
        if (argc >= 1 and (std.mem.endsWith(u8, buf[0..len], ".innerText=") or std.mem.endsWith(u8, buf[0..len], ".textContent="))) {
            const text = v8.v8__FunctionCallbackInfo__INDEX(info_handle, 0).?;
            if (v8.v8__Value__IsString(text) and v8.v8__String__Utf8Length(@ptrCast(text), isolate) > 80) noteSource(isolate, buf[0..len], text);
        }
        // Every value a script serializes, in full and in order: a
        // challenge's telemetry passes through here before it is encrypted.
        if (argc >= 1 and std.mem.endsWith(u8, buf[0..len], "TextEncoder.encode")) {
            const value = v8.v8__FunctionCallbackInfo__INDEX(info_handle, 0).?;
            if (v8.v8__Value__IsString(value)) noteEncoded(isolate, value);
        }
        // A 2D canvas drawing is replayed elsewhere to compare its pixels, so
        // its calls print whole and every time, in order.
        const label = buf[0..len];
        const canvas = std.mem.startsWith(u8, label, "OffscreenCanvasRenderingContext2D.") or
            std.mem.startsWith(u8, label, "CanvasRenderingContext2D.") or
            std.mem.startsWith(u8, label, "CanvasGradient.") or
            std.mem.startsWith(u8, label, "Path2D.");
        const max_args: usize = if (canvas) 12 else 4;
        if (argc > 0) {
            const context = v8.v8__Isolate__GetCurrentContext(isolate);
            w.writeByte('(') catch {};
            for (0..@min(argc, max_args)) |i| {
                if (i > 0) w.writeAll(", ") catch {};
                const arg = v8.v8__FunctionCallbackInfo__INDEX(info_handle, @intCast(i)).?;
                writeArg(&w, isolate, context, arg) catch break;
            }
            if (argc > max_args) w.writeAll(", ...") catch {};
            w.writeByte(')') catch {};
        }
        const line = w.buffered();
        // The document or worker calling, as a tag: each one's first call of
        // a member prints, not only the first page's.
        const ctx = contextTag(isolate);

        mutex.lockUncancelable(lp.io);
        defer mutex.unlock(lp.io);
        // A tag's document or worker, the first time it calls.
        const tag_gop = tags.getOrPut(std.heap.page_allocator, ctx) catch return;
        if (!tag_gop.found_existing) {
            const url = if (Context.fromIsolate(.{ .handle = isolate })) |c| c[0].global.url() else "?";
            std.debug.print("API-CTX #{x} {s}\n", .{ ctx, url });
        }
        if (canvas) {
            std.debug.print("API-CANVAS {s}\n", .{line});
            return;
        }
        if (api_trace_burst.load(.monotonic) > 0) {
            _ = api_trace_burst.fetchSub(1, .monotonic);
            std.debug.print("API* {s} @{d} #{x}\n", .{ line, log.elapsedMs(), ctx });
            return;
        }
        // Requests, messages and the calls that pace a page (animation
        // frames, idle callbacks, scheduler tasks) print every time, so
        // their timing shows.
        const always = std.mem.endsWith(u8, label, ".send") or
            std.mem.endsWith(u8, label, ".open") or
            std.mem.endsWith(u8, label, ".fetch") or
            std.mem.endsWith(u8, label, ".postMessage") or
            std.mem.endsWith(u8, label, "AnimationFrame") or
            std.mem.endsWith(u8, label, "IdleCallback") or
            std.mem.startsWith(u8, label, "Scheduler.") or
            std.mem.eql(u8, label, "MessageEvent.data?") or
            std.mem.startsWith(u8, label, "WebSocket");
        if (always) {
            std.debug.print("API {s} @{d} #{x}\n", .{ line, log.elapsedMs(), ctx });
            return;
        }
        var key_buf: [600]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{x}|{s}", .{ ctx, line }) catch return;
        const gop = seen.getOrPut(std.heap.page_allocator, key) catch return;
        if (gop.found_existing) {
            return;
        }
        gop.key_ptr.* = std.heap.page_allocator.dupe(u8, key) catch {
            _ = seen.swapRemove(key);
            return;
        };
        std.debug.print("API {s} @{d} #{x}\n", .{ line, log.elapsedMs(), ctx });
    }

    /// The identity hash of the calling context's global object.
    fn contextTag(isolate: *v8.Isolate) u32 {
        const context = v8.v8__Isolate__GetCurrentContext(isolate) orelse return 0;
        return apiTraceTag(context);
    }

    fn noteEncoded(isolate: *v8.Isolate, value: *const v8.Value) void {
        const size: usize = @intCast(v8.v8__String__Utf8Length(@ptrCast(value), isolate));
        const text = std.heap.page_allocator.alloc(u8, size) catch return;
        defer std.heap.page_allocator.free(text);
        const n = v8.v8__String__WriteUtf8(@ptrCast(value), isolate, text.ptr, @intCast(size), v8.WRITE_REPLACE_INVALID_UTF8, null);
        mutex.lockUncancelable(lp.io);
        defer mutex.unlock(lp.io);
        std.debug.print("API-ENC {f}\n", .{std.json.fmt(text[0..n], .{})});
    }

    fn noteBytes(label: []const u8, value: *const v8.Value) void {
        var bytes: []const u8 = &.{};
        if (v8.v8__Value__IsArrayBufferView(value)) {
            const view: *const v8.ArrayBufferView = @ptrCast(value);
            const len = v8.v8__ArrayBufferView__ByteLength(view);
            const buffer = v8.v8__ArrayBufferView__Buffer(view) orelse return;
            if (len > 0) {
                const base: [*]const u8 = @ptrCast(js.arrayBufferData(buffer) orelse return);
                const offset = v8.v8__ArrayBufferView__ByteOffset(view);
                bytes = base[offset .. offset + len];
            }
        } else if (v8.v8__Value__IsArrayBuffer(value)) {
            const buffer: *const v8.ArrayBuffer = @ptrCast(value);
            const len = v8.v8__ArrayBuffer__ByteLength(buffer);
            if (len > 0) {
                const base: [*]const u8 = @ptrCast(js.arrayBufferData(buffer) orelse return);
                bytes = base[0..len];
            }
        } else return;
        mutex.lockUncancelable(lp.io);
        defer mutex.unlock(lp.io);
        std.debug.print("API-BYTES {s} len={d} head={x}\n", .{ label, bytes.len, bytes[0..@min(bytes.len, 64)] });
    }

    fn noteSource(isolate: *v8.Isolate, label: []const u8, source: *const v8.Value) void {
        const size: usize = @intCast(v8.v8__String__Utf8Length(@ptrCast(source), isolate));
        const text = std.heap.page_allocator.alloc(u8, size) catch return;
        const n = v8.v8__String__WriteUtf8(@ptrCast(source), isolate, text.ptr, @intCast(size), v8.WRITE_REPLACE_INVALID_UTF8, null);
        mutex.lockUncancelable(lp.io);
        defer mutex.unlock(lp.io);
        const gop = seen.getOrPut(std.heap.page_allocator, text[0..n]) catch return;
        if (gop.found_existing) {
            std.heap.page_allocator.free(text);
            return;
        }
        std.debug.print("API-SOURCE {s} <<<\n{s}\n>>>\n", .{ label, text[0..n] });
    }

    fn writeArg(w: *std.Io.Writer, isolate: *v8.Isolate, context: ?*const v8.Context, arg: *const v8.Value) !void {
        if (v8.v8__Value__IsString(arg)) {
            var tmp: [80]u8 = undefined;
            const n = v8.v8__String__WriteUtf8(@ptrCast(arg), isolate, &tmp, tmp.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
            try w.print("\"{s}\"", .{tmp[0..n]});
        } else if (v8.v8__Value__IsNumber(arg)) {
            var out: v8.MaybeF64 = undefined;
            v8.v8__Value__NumberValue(arg, context, &out);
            try w.print("{d}", .{out.value});
        } else if (v8.v8__Value__IsBoolean(arg)) {
            try w.writeAll(if (v8.v8__Value__BooleanValue(arg, isolate)) "true" else "false");
        } else if (v8.v8__Value__IsNull(arg)) {
            try w.writeAll("null");
        } else if (v8.v8__Value__IsUndefined(arg)) {
            try w.writeAll("undefined");
        } else if (v8.v8__Value__IsFunction(arg)) {
            try w.writeAll("fn");
        } else if (v8.v8__Value__IsArray(arg)) {
            try w.writeAll("[]");
        } else if (v8.v8__Value__IsArrayBufferView(arg)) {
            try w.print("obj:view[{d}]", .{v8.v8__ArrayBufferView__ByteLength(@ptrCast(arg))});
        } else if (v8.v8__Value__IsArrayBuffer(arg)) {
            try w.print("obj:ArrayBuffer[{d}]", .{v8.v8__ArrayBuffer__ByteLength(@ptrCast(arg))});
        } else if (v8.v8__Value__IsObject(arg)) {
            // The constructor's name tells a String wrapper from a dictionary.
            var name: [40]u8 = undefined;
            const ctor = v8.v8__Object__GetConstructorName(@ptrCast(arg)).?;
            const n = v8.v8__String__WriteUtf8(ctor, isolate, &name, name.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
            try w.print("obj:{s}", .{name[0..n]});
        } else {
            try w.writeAll("obj");
        }
    }
};
