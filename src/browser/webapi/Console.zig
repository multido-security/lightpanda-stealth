// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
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
const js = @import("../js/js.zig");

const Notification = @import("../../Notification.zig");
const MemoryInfo = @import("Performance.zig").MemoryInfo;

const logger = lp.log;
const v8 = js.v8;
const Allocator = std.mem.Allocator;

const Console = @This();

_timers: std.StringHashMapUnmanaged(u64) = .{},
_counts: std.StringHashMapUnmanaged(u64) = .{},

pub const init: Console = .{};

// Chrome's console runs page code on some of its arguments before it logs
// anything, whether or not DevTools is open, and bot challenges check which
// conversions happen. V8 does it in two steps, mirrored here:
//   1. Its builtins' Formatter (builtins-console.cc) converts the arguments
//      that a format string's %d, %i, %f and %s consume. An exception from a
//      conversion propagates to the caller.
//   2. The inspector builds the message text from every argument with
//      V8ValueStringBuilder (v8-console-message.cc), catching any exception.
// Logging then only ever uses the side-effect-free js.Value.format.
const chrome_args = struct {
    /// Step 1, for methods whose arguments start with an optional format
    /// string. Returns the arguments with the conversions in place.
    fn format(local: *const js.Local, arena: Allocator, values: []const js.Value) ![]const js.Value {
        if (values.len < 2) return values;
        const format_string = values[0].isString() orelse return values;

        const out = try arena.dupe(js.Value, values);
        const State = struct { str: []const u8, off: usize };
        var states: std.ArrayList(State) = .empty;
        try states.append(arena, .{ .str = try format_string.toSliceWithAlloc(arena), .off = 0 });

        var index: usize = 1;
        while (states.items.len > 0 and index < out.len) {
            const top = states.items.len - 1;
            const state = states.items[top];
            const off = std.mem.findScalarPos(u8, state.str, state.off, '%') orelse {
                _ = states.pop();
                continue;
            };
            if (off == state.str.len - 1) {
                _ = states.pop();
                continue;
            }
            states.items[top].off = off;

            const current = out[index];
            switch (state.str[off + 1]) {
                'd', 'f', 'i' => |specifier| {
                    // parseInt(value, 10) / parseFloat(value): ToString, then parse.
                    const number = if (current.isSymbol()) std.math.nan(f64) else blk: {
                        const str = v8.v8__Value__ToString(current.handle, local.handle) orelse return error.JsException;
                        const js_str: js.String = .{ .local = local, .handle = str };
                        break :blk parseNumber(try js_str.toSliceWithAlloc(arena), specifier == 'f');
                    };
                    out[index] = try local.newNumber(number);
                },
                's' => {
                    // String(value): a symbol gets its description, anything
                    // else ToString. The result can hold more specifiers.
                    const str = try stringOf(local, arena, current);
                    out[index] = str.value;
                    try states.append(arena, .{ .str = str.slice, .off = 0 });
                },
                // Left to DevTools: the argument is consumed unchanged.
                'c', 'o', 'O', '_' => {},
                else => {
                    // `%%` and unknown specifiers consume nothing, and the
                    // search resumes after them: "%%d" is literal text.
                    states.items[top].off += 2;
                    continue;
                },
            }
            index += 1;
            states.items[top].off += 2;
        }
        return out;
    }

    const Str = struct { value: js.Value, slice: []const u8 };

    fn stringOf(local: *const js.Local, arena: Allocator, value: js.Value) !Str {
        if (value.isSymbol()) {
            const description = v8.v8__Symbol__Description(@ptrCast(value.handle), local.isolate.handle).?;
            const inner = if (v8.v8__Value__IsString(description)) blk: {
                const js_str: js.String = .{ .local = local, .handle = @ptrCast(description) };
                break :blk try js_str.toSliceWithAlloc(arena);
            } else "";
            const slice = try std.mem.concat(arena, u8, &.{ "Symbol(", inner, ")" });
            const str = try local.newString(slice);
            return .{ .value = .{ .local = local, .handle = @ptrCast(str.handle) }, .slice = slice };
        }
        const handle = v8.v8__Value__ToString(value.handle, local.handle) orelse return error.JsException;
        const js_str: js.String = .{ .local = local, .handle = handle };
        return .{ .value = .{ .local = local, .handle = @ptrCast(handle) }, .slice = try js_str.toSliceWithAlloc(arena) };
    }

    /// The number parseInt(str, 10) or parseFloat(str) gives, for the log.
    /// The conversion's side effects already happened in ToString.
    fn parseNumber(str: []const u8, float: bool) f64 {
        var s = str;
        while (s.len > 0 and std.ascii.isWhitespace(s[0])) s = s[1..];
        var sign: f64 = 1;
        if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
            if (s[0] == '-') sign = -1;
            s = s[1..];
        }
        if (float and std.mem.startsWith(u8, s, "Infinity")) return sign * std.math.inf(f64);

        var end: usize = 0;
        while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
        if (float) {
            if (end < s.len and s[end] == '.') {
                end += 1;
                while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
            }
            if (end < s.len and (s[end] == 'e' or s[end] == 'E')) {
                var exp = end + 1;
                if (exp < s.len and (s[exp] == '+' or s[exp] == '-')) exp += 1;
                const digits = exp;
                while (exp < s.len and std.ascii.isDigit(s[exp])) exp += 1;
                if (exp > digits) end = exp;
            }
        }
        const number = std.fmt.parseFloat(f64, s[0..end]) catch return std.math.nan(f64);
        return sign * number;
    }

    /// Step 2: the reads V8ValueStringBuilder makes, one builder per
    /// argument, each argument's exceptions caught.
    fn touch(local: *const js.Local, values: []const js.Value) void {
        for (values) |value| {
            var try_catch: js.TryCatch = undefined;
            try_catch.init(local);
            defer try_catch.deinit();
            var builder: Builder = .{ .local = local, .try_catch = &try_catch };
            _ = builder.append(value.handle, false);
        }
    }

    const Builder = struct {
        local: *const js.Local,
        try_catch: *const js.TryCatch,
        array_limit: u32 = max_array_items,
        depth: usize = 0,
        arrays: [max_depth + 1]*const v8.Value = undefined,

        const max_array_items = 10_000;
        const max_depth = 32;

        fn append(self: *Builder, handle: *const v8.Value, ignore_nullish: bool) bool {
            if (ignore_nullish and (v8.v8__Value__IsNull(handle) or v8.v8__Value__IsUndefined(handle))) return true;

            // Wrappers are read through their internal slot, and primitives
            // convert without running JS.
            if (v8.v8__Value__IsBigIntObject(handle) or v8.v8__Value__IsBooleanObject(handle) or
                v8.v8__Value__IsNumberObject(handle) or v8.v8__Value__IsStringObject(handle) or
                v8.v8__Value__IsSymbolObject(handle) or v8.v8__Value__IsObject(handle) == false)
            {
                return self.appendString();
            }

            if (v8.v8__Value__IsArray(handle)) return self.appendArray(handle);
            if (v8.v8__Value__IsProxy(handle)) return true;

            const local = self.local;
            if (!v8.v8__Value__IsDate(handle) and !v8.v8__Value__IsFunction(handle) and
                !v8.v8__Value__IsNativeError(handle) and !v8.v8__Value__IsRegExp(handle))
            {
                // ObjectProtoToString: the @@toStringTag lookup is its only
                // step a page can observe. When it throws, V8 tries ToString.
                const tag: *const v8.Value = @ptrCast(v8.v8__Symbol__GetToStringTag(local.isolate.handle).?);
                if (v8.v8__Object__Get(@ptrCast(handle), local.handle, tag) != null) {
                    return self.appendString();
                }
            }

            // Dates, functions, errors and regexps go through ToString.
            if (v8.v8__Value__ToString(handle, local.handle) == null) return false;
            return self.appendString();
        }

        // Appending text fails once anything in this argument has thrown,
        // even an array element V8 skipped over.
        fn appendString(self: *const Builder) bool {
            return self.try_catch.hasCaught() == false;
        }

        fn appendArray(self: *Builder, handle: *const v8.Value) bool {
            for (self.arrays[0..self.depth]) |seen| {
                if (v8.v8__Value__StrictEquals(seen, handle)) return true;
            }
            const len = v8.v8__Array__Length(@ptrCast(handle));
            if (len > self.array_limit) return false;
            if (self.depth > max_depth) return false;
            self.array_limit -= len;
            self.arrays[self.depth] = handle;
            self.depth += 1;
            defer self.depth -= 1;

            for (0..len) |i| {
                const element = v8.v8__Object__GetIndex(@ptrCast(handle), self.local.handle, @intCast(i)) orelse continue;
                if (!self.append(element, true)) return false;
            }
            return true;
        }
    };
};

/// What every console method that reports its arguments does with them:
/// Chrome's conversions, then the message for the log and CDP.
fn report(
    args: []const js.Value,
    comptime formats: bool,
    exec: *js.Execution,
) ![]const js.Value {
    const local = exec.js.local.?;
    const values = if (formats) try chrome_args.format(local, exec.call_arena, args) else args;
    chrome_args.touch(local, values);
    return values;
}

fn dispatchConsoleMessage(values: []const js.Value, console_type: Notification.ConsoleMessageType, exec: *js.Execution) void {
    const notification = exec.session.notification;
    const ts = lp.datetime.timestamp(.boot);
    const local = exec.js.local.?;

    notification.dispatch(.console_message, &.{
        .source = .javascript,
        .type = console_type,
        .values = values,
        .local = local,
        .timestamp = ts,
    });

    notification.dispatch(.runtime_console_message, &.{
        .source = .javascript,
        .type = console_type,
        .values = values,
        .local = local,
        .timestamp = ts,
    });
}

pub fn trace(args: js.Variadic(js.Value), exec: *js.Execution) !void {
    const values = try report(args.values, true, exec);
    logger.debug(.js, "console.trace", .{
        .stack = exec.js.local.?.stackTrace() catch "???",
        .args = ValueWriter{ .values = values },
    });
    dispatchConsoleMessage(values, .trace, exec);
}

pub fn debug(args: js.Variadic(js.Value), exec: *js.Execution) !void {
    const values = try report(args.values, true, exec);
    logger.debug(.js, "console.debug", .{ValueWriter{ .values = values }});
    dispatchConsoleMessage(values, .debug, exec);
}

pub fn info(args: js.Variadic(js.Value), exec: *js.Execution) !void {
    const values = try report(args.values, true, exec);
    logger.info(.js, "console.info", .{ValueWriter{ .values = values }});
    dispatchConsoleMessage(values, .info, exec);
}

pub fn log(args: js.Variadic(js.Value), exec: *js.Execution) !void {
    const values = try report(args.values, true, exec);
    logger.info(.js, "console.log", .{ValueWriter{ .values = values }});
    dispatchConsoleMessage(values, .log, exec);
}

pub fn warn(args: js.Variadic(js.Value), exec: *js.Execution) !void {
    const values = try report(args.values, true, exec);
    logger.warn(.js, "console.warn", .{ValueWriter{ .values = values }});
    dispatchConsoleMessage(values, .warning, exec);
}

pub fn clear(args: js.Variadic(js.Value), exec: *js.Execution) !void {
    _ = try report(args.values, false, exec);
}

pub fn assert(assertion_: ?js.Value, args: js.Variadic(js.Value), exec: *js.Execution) !void {
    if (assertion_) |assertion| {
        if (assertion.toBool()) {
            return;
        }
    }
    const values = try report(args.values, true, exec);
    logger.warn(.js, "console.assert", .{ValueWriter{ .values = values }});
    dispatchConsoleMessage(values, .warning, exec);
}

pub fn @"error"(args: js.Variadic(js.Value), exec: *js.Execution) !void {
    const values = try report(args.values, true, exec);
    logger.warn(.js, "console.error", .{ValueWriter{ .values = values, .stack = exec.js.local.?.stackTrace() catch |err| @errorName(err) orelse "???" }});
    dispatchConsoleMessage(values, .@"error", exec);
}

pub fn table(args: js.Variadic(js.Value), exec: *js.Execution) !void {
    const values = try report(args.values, false, exec);
    const data: ?js.Value = if (values.len > 0) values[0] else null;
    const columns: ?js.Value = if (values.len > 1) values[1] else null;
    logger.info(.js, "console.table", .{ .data = data, .columns = columns });
}

pub fn dir(args: js.Variadic(js.Value), exec: *js.Execution) !void {
    const values = try report(args.values, false, exec);
    // console.dir(item, options) shows only the item.
    const shown = values[0..@min(values.len, 1)];
    logger.info(.js, "console.dir", .{ValueWriter{ .values = shown }});
    dispatchConsoleMessage(shown, .dir, exec);
}

pub fn dirxml(args: js.Variadic(js.Value), exec: *js.Execution) !void {
    const values = try report(args.values, false, exec);
    logger.info(.js, "console.dirxml", .{ValueWriter{ .values = values }});
    dispatchConsoleMessage(values, .dirxml, exec);
}

pub fn count(label_: ?[]const u8, exec: *js.Execution) !void {
    const self = exec.console();
    const label = label_ orelse "default";
    const gop = try self._counts.getOrPut(exec.page_arena, label);

    var current: u64 = 0;
    if (gop.found_existing) {
        current = gop.value_ptr.*;
    } else {
        gop.key_ptr.* = try exec.page_arena.dupe(u8, label);
    }

    const c = current + 1;
    gop.value_ptr.* = c;

    logger.info(.js, "console.count", .{ .label = label, .count = c });
}

pub fn countReset(label_: ?[]const u8, exec: *js.Execution) !void {
    const self = exec.console();
    const label = label_ orelse "default";
    const kv = self._counts.fetchRemove(label) orelse {
        logger.info(.js, "console.countReset", .{ .label = label, .err = "invalid label" });
        return;
    };
    logger.info(.js, "console.countReset", .{ .label = label, .count = kv.value });
}

pub fn time(label_: ?[]const u8, exec: *js.Execution) !void {
    const self = exec.console();
    const label = label_ orelse "default";
    const gop = try self._timers.getOrPut(exec.page_arena, label);

    if (gop.found_existing) {
        logger.info(.js, "console.time", .{ .label = label, .err = "duplicate timer" });
        return;
    }
    gop.key_ptr.* = try exec.page_arena.dupe(u8, label);
    gop.value_ptr.* = lp.datetime.timestamp(.boot);
}

pub fn timeLog(label_: ?[]const u8, data: js.Variadic(js.Value), exec: *js.Execution) !void {
    const self = exec.console();
    const elapsed = lp.datetime.timestamp(.boot);
    const label = label_ orelse "default";
    const start = self._timers.get(label) orelse {
        // Chrome only warns: the data is never looked at.
        logger.info(.js, "console.timeLog", .{ .label = label, .err = "invalid timer" });
        return;
    };
    _ = try report(data.values, false, exec);
    logger.info(.js, "console.timeLog", .{ .label = label, .elapsed = elapsed - start });
}

pub fn timeEnd(label_: ?[]const u8, exec: *js.Execution) void {
    const self = exec.console();
    const elapsed = lp.datetime.timestamp(.boot);
    const label = label_ orelse "default";
    const kv = self._timers.fetchRemove(label) orelse {
        logger.info(.js, "console.timeEnd", .{ .label = label, .err = "invalid timer" });
        return;
    };

    logger.info(.js, "console.timeEnd", .{ .label = label, .elapsed = elapsed - kv.value });
}

pub fn group(args: js.Variadic(js.Value), exec: *js.Execution) !void {
    const values = try report(args.values, true, exec);
    logger.info(.js, "console.group", .{ValueWriter{ .values = values }});
}

pub fn groupCollapsed(args: js.Variadic(js.Value), exec: *js.Execution) !void {
    const values = try report(args.values, true, exec);
    logger.info(.js, "console.groupCollapsed", .{ValueWriter{ .values = values }});
}

fn groupEnd(args: js.Variadic(js.Value), exec: *js.Execution) !void {
    _ = try report(args.values, false, exec);
}

// Chrome's members for the DevTools profiler and timeline: with DevTools
// closed they only convert their label.
fn profile(_: ?[]const u8) void {}
fn profileEnd(_: ?[]const u8) void {}
fn timeStamp(_: ?[]const u8) void {}

/// console.context(name): a console whose messages DevTools files under
/// `name`. As in V8, a new object each call, holding these members.
const context_members = [_][:0]const u8{
    "dir",
    "dirxml",
    "table",
    "groupEnd",
    "clear",
    "count",
    "countReset",
    "profile",
    "profileEnd",
    "debug",
    "error",
    "info",
    "log",
    "warn",
    "trace",
    "group",
    "groupCollapsed",
    "assert",
    "time",
    "timeLog",
    "timeEnd",
    "timeStamp",
};

fn context(_: ?[]const u8, exec: *js.Execution) !js.Object {
    const local = exec.js.local.?;
    const isolate = local.isolate.handle;
    const templates = &exec.js.env.console_templates;

    // An empty prototype of its own, whose prototype is Object.prototype.
    const object = v8.v8__Object__New(isolate).?;
    var ok: v8.MaybeBool = undefined;
    v8.v8__Object__SetPrototype(object, local.handle, v8.v8__Object__New(isolate).?, &ok);

    for (&templates.context_members, context_members) |*eternal, name| {
        const template: *const v8.FunctionTemplate = @ptrCast(v8.v8__Eternal__Get(eternal, isolate).?);
        const function = v8.v8__FunctionTemplate__GetFunction(template, local.handle) orelse return error.JsException;
        const key = v8.v8__String__NewFromUtf8(isolate, name.ptr, v8.kNormal, @intCast(name.len)).?;
        v8.v8__Object__DefineOwnProperty(object, local.handle, @ptrCast(key), @ptrCast(function), v8.None, &ok);
    }
    return .{ .local = local, .handle = object };
}

/// console.createTask(name): a task whose run(f) calls f. Chrome uses it to
/// link async stacks in DevTools; there is nothing else to do here.
fn createTask(name_: ?js.Value, exec: *js.Execution) !js.Object {
    const local = exec.js.local.?;
    const isolate = local.isolate.handle;
    const name = name_ orelse return throwError(local, "First argument must be a non-empty string.");
    if (!v8.v8__Value__IsString(name.handle) or v8.v8__String__Length(@ptrCast(name.handle)) == 0) {
        return throwError(local, "First argument must be a non-empty string.");
    }

    const templates = &exec.js.env.console_templates;
    const template: *const v8.FunctionTemplate = @ptrCast(v8.v8__Eternal__Get(&templates.task, isolate).?);
    const constructor = v8.v8__FunctionTemplate__GetFunction(template, local.handle) orelse return error.JsException;
    const task = v8.v8__Function__NewInstance(constructor, local.handle, 0, null) orelse return error.JsException;
    var ok: v8.MaybeBool = undefined;
    v8.v8__Object__SetPrivate(task, local.handle, templates.taskMarker(isolate), @ptrCast(v8.v8__True(isolate)), &ok);
    return .{ .local = local, .handle = task };
}

fn runTask(handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const call = handle.?;
    const isolate = v8.v8__FunctionCallbackInfo__GetIsolate(call).?;
    const ctx, const v8_context = js.Context.fromIsolate(.{ .handle = isolate }) orelse return;

    const callback = if (v8.v8__FunctionCallbackInfo__Length(call) > 0) v8.v8__FunctionCallbackInfo__INDEX(call, 0) else null;
    if (callback == null or !v8.v8__Value__IsFunction(callback.?)) {
        _ = v8.v8__Isolate__ThrowException(isolate, ctx.isolate.createError("First argument must be a function."));
        return;
    }
    const this = v8.v8__FunctionCallbackInfo__This(call).?;
    const tagged = v8.v8__Object__GetPrivate(this, v8_context, ctx.env.console_templates.taskMarker(isolate));
    if (tagged == null or !v8.v8__Value__IsTrue(tagged.?)) {
        _ = v8.v8__Isolate__ThrowException(isolate, ctx.isolate.createError("'run' called with illegal receiver."));
        return;
    }
    const result = v8.v8__Function__Call(@ptrCast(callback.?), v8_context, @ptrCast(v8.v8__Undefined(isolate)), 0, null) orelse return;
    var return_value: v8.ReturnValue = undefined;
    v8.v8__FunctionCallbackInfo__GetReturnValue(call, &return_value);
    v8.v8__ReturnValue__Set(return_value, result);
}

fn throwError(local: *const js.Local, message: []const u8) error{JsException} {
    _ = local.isolate.throwException(local.isolate.createError(message));
    return error.JsException;
}

/// Isolate-wide templates behind console.createTask and console.context. V8
/// instantiates a template once per context, so, as in Chrome, every task in
/// a page shares one prototype and one `run`.
pub const Templates = struct {
    task: v8.Eternal,
    task_marker: v8.Eternal,
    context_members: [context_members.len]v8.Eternal,

    pub fn init(isolate: *v8.Isolate) Templates {
        var self: Templates = undefined;

        // An unnamed constructor; each task has `run` as an own property.
        const task = v8.v8__FunctionTemplate__New__Config(isolate, &.{ .behavior = v8.kConstructorBehavior_Allow }).?;
        const run = v8.v8__FunctionTemplate__New__Config(isolate, &.{
            .callback = runTask,
            .behavior = v8.kConstructorBehavior_Allow,
        }).?;
        const run_name = v8.v8__String__NewFromUtf8(isolate, "run", v8.kNormal, 3).?;
        v8.v8__FunctionTemplate__SetClassName(run, run_name);
        v8.v8__Template__Set(@ptrCast(v8.v8__FunctionTemplate__InstanceTemplate(task)), @ptrCast(run_name), @ptrCast(run), v8.None);
        v8.v8__Eternal__New(isolate, @ptrCast(task), &self.task);

        const marker_name = v8.v8__String__NewFromUtf8(isolate, "lp:console_task", v8.kNormal, 15).?;
        v8.v8__Eternal__New(isolate, @ptrCast(v8.v8__Private__New(isolate, marker_name)), &self.task_marker);

        // V8 gives every member of a console context a length of 1.
        inline for (&self.context_members, context_members) |*eternal, name| {
            const template = v8.v8__FunctionTemplate__New__Config(isolate, &.{
                .callback = @field(JsApi, name).func,
                .length = 1,
            }).?;
            v8.v8__FunctionTemplate__SetClassName(template, v8.v8__String__NewFromUtf8(isolate, name.ptr, v8.kNormal, name.len));
            v8.v8__Eternal__New(isolate, @ptrCast(template), eternal);
        }
        return self;
    }

    fn taskMarker(self: *Templates, isolate: *v8.Isolate) *const v8.Private {
        return @ptrCast(v8.v8__Eternal__Get(&self.task_marker, isolate).?);
    }
};

/// console.memory: like performance.memory, but a new object on every read.
fn getMemory(_: *Console, exec: *js.Execution) !*MemoryInfo {
    return exec.page_arena.create(MemoryInfo);
}

fn setMemory(_: *Console, _: js.Value) void {}

const ValueWriter = struct {
    values: []const js.Value,
    stack: ?[]const u8 = null,

    pub fn format(self: ValueWriter, writer: *std.Io.Writer) !void {
        for (self.valuesToLog(), 1..) |value, i| {
            try writer.print("\n  arg({d}): {f}", .{ i, value });
        }
        if (self.stack) |s| {
            try writer.print("\n stack: {s}", .{s});
        }
    }

    pub fn logFmt(self: ValueWriter, _: []const u8, writer: anytype) !void {
        var buf: [32]u8 = undefined;
        for (self.valuesToLog(), 0..) |value, i| {
            const name = try std.mem.print(&buf, "param.{d}", .{i});
            try writer.write(name, value);
        }
    }

    pub fn jsonStringify(self: ValueWriter, writer: *std.json.Stringify) !void {
        try writer.beginArray();
        for (self.valuesToLog()) |value| {
            try writer.write(value);
        }
        return writer.endArray();
    }

    fn valuesToLog(self: ValueWriter) []const js.Value {
        if (lp.build_config.wpt_extensions) {
            // A few WPT tests print HUGE arrays, it's at best, annoying when
            // running it locally
            return self.values[0..@min(self.values.len, 100)];
        }
        return self.values;
    }
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(Console);

    pub const Meta = struct {
        pub const name = "Console";

        // Per the console spec, members are own properties of the namespace
        // object, so Object.entries(console) returns them.
        pub const namespace = true;

        pub const class_string = "console";

        pub var class_id: bridge.ClassId = undefined;
    };

    // Namespace members ignore their receiver (no signature check), so
    // detached calls like `console.log.apply(other, args)` work. Stateful
    // members resolve their instance from the global scope via exec.console().
    // Chrome's order, which Object.keys(console) shows.
    pub const debug = bridge.function(Console.debug, .{ .static = true });
    pub const @"error" = bridge.function(Console.@"error", .{ .static = true });
    pub const info = bridge.function(Console.info, .{ .static = true });
    pub const log = bridge.function(Console.log, .{ .static = true });
    pub const warn = bridge.function(Console.warn, .{ .static = true });
    pub const dir = bridge.function(Console.dir, .{ .static = true });
    pub const dirxml = bridge.function(Console.dirxml, .{ .static = true });
    pub const table = bridge.function(Console.table, .{ .static = true });
    pub const trace = bridge.function(Console.trace, .{ .static = true });
    pub const group = bridge.function(Console.group, .{ .static = true });
    pub const groupCollapsed = bridge.function(Console.groupCollapsed, .{ .static = true });
    pub const groupEnd = bridge.function(Console.groupEnd, .{ .static = true });
    pub const clear = bridge.function(Console.clear, .{ .static = true });
    pub const count = bridge.function(Console.count, .{ .static = true });
    pub const countReset = bridge.function(Console.countReset, .{ .static = true });
    pub const assert = bridge.function(Console.assert, .{ .static = true });
    pub const profile = bridge.function(Console.profile, .{ .static = true });
    pub const profileEnd = bridge.function(Console.profileEnd, .{ .static = true });
    pub const time = bridge.function(Console.time, .{ .static = true });
    pub const timeLog = bridge.function(Console.timeLog, .{ .static = true });
    pub const timeEnd = bridge.function(Console.timeEnd, .{ .static = true });
    pub const timeStamp = bridge.function(Console.timeStamp, .{ .static = true });
    pub const context = bridge.function(Console.context, .{ .static = true, .length = 1 });
    pub const createTask = bridge.function(Console.createTask, .{ .static = true });
    pub const memory = bridge.accessor(Console.getMemory, Console.setMemory, .{});
};

const testing = @import("../../testing.zig");
test "WebApi: Console" {
    testing.expectLog(&.{ .js, .js, .js });
    try testing.htmlRunner("console", .{});
}

test "WebApi: Console escapes page values in the log" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const format = logger.opts.format;
    defer logger.opts.format = format;

    var aw = std.Io.Writer.Allocating.init(testing.allocator);
    defer aw.deinit();

    var values = [_]js.Value{
        try ls.local.exec("'one\\nx level=fatal'", null),
        try ls.local.exec("'\\x1b[31m'", null),
    };
    logger.opts.format = .logfmt;
    try logger.logTo(.js, .info, "console.log", .{ValueWriter{ .values = &values }}, &aw.writer);
    try testing.expect(std.mem.endsWith(u8, aw.written(), " param.0=\"one\\nx level=fatal\" param.1=G1szMW0\n"));

    aw.clearRetainingCapacity();
    logger.opts.format = .pretty;
    try logger.logTo(.js, .info, "console.log", .{ValueWriter{ .values = &values }}, &aw.writer);
    try testing.expect(std.mem.endsWith(u8, aw.written(), "\n  arg(1): one\nx level=fatal\n  arg(2): \\x1b[31m\n\n"));
}
