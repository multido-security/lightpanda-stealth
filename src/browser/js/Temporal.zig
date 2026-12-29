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

//! Temporal, which every Chrome 155 global has. The prebuilt V8 is built
//! without it (no v8_enable_temporal_support, so `--harmony-temporal` does
//! nothing), and a page listing the global's names sees it missing.
//!
//! The implementation is temporal-polyfill (temporal/polyfill.js), laid out
//! as V8's own (temporal/shape.js): Chrome's member order, attributes, names
//! and lengths, and every function a native one, so `toString` says
//! `[native code]`. Each native function calls its JS implementation with
//! (this, new.target, ...arguments). It is all built once per global in the
//! snapshot, last, which puts Temporal just before the WebAssembly that V8
//! adds to each new context, as in Chrome.

const js = @import("js.zig");
const v8 = js.v8;

const polyfill = @embedFile("temporal/polyfill.js");
const shape = @embedFile("temporal/shape.js");

/// Callbacks the snapshot's functions point to.
pub const callbacks = [_]*const fn (?*const v8.FunctionCallbackInfo) callconv(.c) void{ &forward, &makeNative };

/// Defines Temporal and Date.prototype.toTemporalInstant on the context's
/// global.
pub fn install(isolate: *v8.Isolate, context: *const v8.Context) !void {
    const make = try run(isolate, context, polyfill);
    const layout = try run(isolate, context, shape);
    if (!v8.v8__Value__IsFunction(make) or !v8.v8__Value__IsFunction(layout)) {
        return error.ScriptRunFailed;
    }
    const template = v8.v8__FunctionTemplate__New__Config(isolate, &.{
        .callback = makeNative,
        .length = 4,
        .behavior = v8.kConstructorBehavior_Throw,
    }).?;
    const native = v8.v8__FunctionTemplate__GetFunction(template, context) orelse return error.ScriptRunFailed;
    const argv = [_]*const v8.Value{ make, @ptrCast(native) };
    _ = v8.v8__Function__Call(@ptrCast(layout), context, @ptrCast(v8.v8__Undefined(isolate)), argv.len, &argv) orelse return error.ScriptRunFailed;
}

fn run(isolate: *v8.Isolate, context: *const v8.Context, comptime source: []const u8) !*const v8.Value {
    const code = v8.v8__String__NewFromUtf8(isolate, source.ptr, v8.kNormal, @intCast(source.len));
    const script = v8.v8__Script__Compile(context, code, null) orelse return error.ScriptCompileFailed;
    return v8.v8__Script__Run(script, context) orelse return error.ScriptRunFailed;
}

/// shape.js's `native(impl, name, length, constructor)`: a native function
/// named `name` that forwards to `impl`. Only a constructor can be called
/// with `new`, as with V8's builtins.
fn makeNative(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info = raw_info.?;
    const isolate = v8.v8__FunctionCallbackInfo__GetIsolate(info).?;
    const context = v8.v8__Isolate__GetCurrentContext(isolate).?;
    const impl = v8.v8__FunctionCallbackInfo__INDEX(info, 0).?;
    const name = v8.v8__FunctionCallbackInfo__INDEX(info, 1).?;
    var length: v8.MaybeI32 = undefined;
    v8.v8__Value__Int32Value(v8.v8__FunctionCallbackInfo__INDEX(info, 2).?, context, &length);
    const constructor = v8.v8__Value__BooleanValue(v8.v8__FunctionCallbackInfo__INDEX(info, 3).?, isolate);
    const template = v8.v8__FunctionTemplate__New__Config(isolate, &.{
        .callback = forward,
        .data = impl,
        .length = if (length.has_value) length.value else 0,
        .behavior = if (constructor) v8.kConstructorBehavior_Allow else v8.kConstructorBehavior_Throw,
    }).?;
    v8.v8__FunctionTemplate__SetClassName(template, @ptrCast(name));
    const func = v8.v8__FunctionTemplate__GetFunction(template, context) orelse return;
    var return_value: v8.ReturnValue = undefined;
    v8.v8__FunctionCallbackInfo__GetReturnValue(info, &return_value);
    v8.v8__ReturnValue__Set(return_value, @ptrCast(func));
}

/// Temporal's functions take at most 10 arguments; any past this many are
/// ignored, as they would be by the function itself.
const max_args = 32;

/// Every Temporal function: impl(this, new.target, ...arguments). An
/// exception impl throws is left pending, so it reaches the caller.
fn forward(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info = raw_info.?;
    const isolate = v8.v8__FunctionCallbackInfo__GetIsolate(info).?;
    const context = v8.v8__Isolate__GetCurrentContext(isolate).?;
    const impl: *const v8.Function = @ptrCast(v8.v8__FunctionCallbackInfo__Data(info).?);
    const undefined_value: *const v8.Value = @ptrCast(v8.v8__Undefined(isolate));

    var argv: [2 + max_args]*const v8.Value = undefined;
    argv[0] = @ptrCast(v8.v8__FunctionCallbackInfo__This(info).?);
    argv[1] = if (v8.v8__FunctionCallbackInfo__IsConstructCall(info)) v8.v8__FunctionCallbackInfo__NewTarget(info).? else undefined_value;
    const argc: usize = @intCast(@min(v8.v8__FunctionCallbackInfo__Length(info), max_args));
    for (0..argc) |i| {
        argv[2 + i] = v8.v8__FunctionCallbackInfo__INDEX(info, @intCast(i)).?;
    }

    const result = v8.v8__Function__Call(impl, context, undefined_value, @intCast(2 + argc), &argv) orelse return;
    var return_value: v8.ReturnValue = undefined;
    v8.v8__FunctionCallbackInfo__GetReturnValue(info, &return_value);
    v8.v8__ReturnValue__Set(return_value, result);
}
