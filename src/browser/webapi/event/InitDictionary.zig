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

const js = @import("../../js/js.zig");

const Event = @import("../Event.zig");
const DOMException = @import("../DOMException.zig");

const String = lp.String;
const Allocator = std.mem.Allocator;

// Reads the init dictionary of an event constructor the way Blink's bindings
// do: one member at a time, in the order the caller asks for them, with Web
// IDL's conversions and Chrome's error messages. The event constructors in
// generated_interfaces.zig use it.
const InitDictionary = @This();

exec: *js.Execution,
object: ?js.Object,
// the interface being constructed, and the dictionary being read
interface_name: []const u8,
name: []const u8,
arena: Allocator = undefined,

pub const Flags = struct {
    required: bool = false,
    nullable: bool = false,
};

pub const Real = enum { double, float, unrestricted_double };

// `required` is true when the dictionary has a required member: Chrome then
// rejects a null or undefined dictionary outright.
pub fn open(exec: *js.Execution, value: ?js.Value, comptime name: []const u8, comptime required: bool) !InitDictionary {
    var object: ?js.Object = null;
    if (value) |v| {
        if (v.isObject()) {
            object = v.toObject();
        } else if (required or !v.isNullOrUndefined()) {
            return exec.js.fail(error.TypeError, "The provided value is not of type '" ++ name ++ "'.", .{});
        }
    } else if (required) {
        return exec.js.fail(error.TypeError, "The provided value is not of type '" ++ name ++ "'.", .{});
    }
    return .{ .exec = exec, .object = object, .interface_name = name[0 .. name.len - "Init".len], .name = name };
}

// For a constructor that takes no dictionary.
pub fn empty(exec: *js.Execution) InitDictionary {
    return .{ .exec = exec, .object = null, .interface_name = "", .name = "" };
}

// Reads EventInit's members, then allocates the event. The caller reads the
// event's own members into it and, if one fails, frees it with destroy.
pub fn create(self: *InitDictionary, comptime T: type, typ: []const u8) !*T {
    const bubbles = try self.boolean("bubbles", false, .{});
    const cancelable = try self.boolean("cancelable", false, .{});
    const composed = try self.boolean("composed", false, .{});

    const arena = try self.exec.getArena(.tiny, @typeName(T));
    errdefer arena.release();
    const type_string = try String.init(arena.allocator(), typ, .{});
    const event = if (comptime T.Proto == Event)
        try self.exec._factory.event(arena, type_string, T{ ._proto = undefined })
    else
        try self.exec._factory.eventWithParent(T.Proto, arena, type_string, T{ ._proto = undefined });

    const base = baseEvent(event);
    base._bubbles = bubbles;
    base._cancelable = cancelable;
    base._composed = composed;
    self.arena = arena.allocator();
    return event;
}

// For the events whose flags Chrome fixes after reading the dictionary.
pub fn setFlags(event: anytype, flags: Event.Options) void {
    const base = baseEvent(event);
    base._bubbles = flags.bubbles;
    base._cancelable = flags.cancelable;
    base._composed = flags.composed;
}

pub fn destroy(self: *const InitDictionary, event: anytype) void {
    baseEvent(event).deinit(self.exec.page);
}

fn baseEvent(event: anytype) *Event {
    const T = @typeInfo(@TypeOf(event)).pointer.child;
    if (comptime T == Event) {
        return event;
    }
    return baseEvent(event._proto);
}

// Releases the values an event holds on to; its deinit calls this.
pub fn release(event: anytype) void {
    const info = @typeInfo(@TypeOf(event.*)).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        if (T == ?js.Value.Global) {
            if (@field(event, name)) |global| {
                global.release();
            }
        }
    }
}

fn get(self: *const InitDictionary, comptime member: []const u8) !?js.Value {
    const object = self.object orelse return null;
    const value = try object.get(member);
    if (value.isUndefined()) {
        return null;
    }
    return value;
}

// Blink nests the member's message in the constructor's.
fn fail(self: *const InitDictionary, comptime member: []const u8, comptime fmt: []const u8, args: anytype) error{TypeError} {
    return self.exec.js.fail(
        error.TypeError,
        "Failed to construct '{s}': Failed to read the '" ++ member ++ "' property from '{s}': " ++ fmt,
        .{ self.interface_name, self.name } ++ args,
    );
}

fn absent(self: *const InitDictionary, comptime member: []const u8, comptime flags: Flags, default: anytype) !@TypeOf(default) {
    if (flags.required) {
        return self.fail(member, "Required member is undefined.", .{});
    }
    return default;
}

pub fn boolean(self: *const InitDictionary, comptime member: []const u8, default: bool, comptime flags: Flags) !bool {
    const value = try self.get(member) orelse return self.absent(member, flags, default);
    return value.toBool();
}

pub fn string(self: *const InitDictionary, comptime member: []const u8, default: []const u8, comptime flags: Flags) ![]const u8 {
    const value = try self.get(member) orelse return self.absent(member, flags, default);
    return self.toString(member, value);
}

pub fn nullableString(self: *const InitDictionary, comptime member: []const u8, comptime flags: Flags) !?[]const u8 {
    const value = try self.get(member) orelse return self.absent(member, flags, @as(?[]const u8, null));
    if (value.isNull()) {
        return null;
    }
    return try self.toString(member, value);
}

fn toString(self: *const InitDictionary, comptime member: []const u8, value: js.Value) ![]const u8 {
    if (value.isSymbol()) {
        return self.fail(member, "Cannot convert a Symbol value to a string", .{});
    }
    return value.toStringSliceWithAlloc(self.arena);
}

pub fn enumeration(
    self: *const InitDictionary,
    comptime member: []const u8,
    default: []const u8,
    comptime values: []const []const u8,
    comptime enum_name: []const u8,
    comptime flags: Flags,
) ![]const u8 {
    const value = try self.get(member) orelse return self.absent(member, flags, default);
    const str = try self.toString(member, value);
    inline for (values) |v| {
        if (std.mem.eql(u8, str, v)) {
            return v;
        }
    }
    return self.fail(member, "The provided value '{s}' is not a valid enum value of type " ++ enum_name ++ ".", .{str});
}

pub fn real(self: *const InitDictionary, comptime member: []const u8, default: f64, comptime kind: Real, comptime flags: Flags) !f64 {
    const value = try self.get(member) orelse return self.absent(member, flags, default);
    if (value.isSymbol()) {
        return self.fail(member, "Cannot convert a Symbol value to a number", .{});
    }
    const n = try value.toF64();
    switch (kind) {
        .unrestricted_double => return n,
        .double => {
            if (!std.math.isFinite(n)) {
                return self.fail(member, "The provided double value is non-finite.", .{});
            }
            return n;
        },
        .float => {
            if (!std.math.isFinite(n)) {
                return self.fail(member, "The provided float value is non-finite.", .{});
            }
            const f: f32 = @floatCast(n);
            return f;
        },
    }
}

// Web IDL's integer types wrap modulo 2^bits, as V8's Int32Value and
// Uint32Value do.
pub fn integer(self: *const InitDictionary, comptime T: type, comptime member: []const u8, default: T, comptime flags: Flags) !T {
    const value = try self.get(member) orelse return self.absent(member, flags, default);
    return self.toInteger(T, member, value);
}

pub fn nullableInteger(self: *const InitDictionary, comptime T: type, comptime member: []const u8, comptime flags: Flags) !?T {
    const value = try self.get(member) orelse return self.absent(member, flags, @as(?T, null));
    if (value.isNull()) {
        return null;
    }
    return try self.toInteger(T, member, value);
}

fn toInteger(self: *const InitDictionary, comptime T: type, comptime member: []const u8, value: js.Value) !T {
    if (value.isSymbol()) {
        return self.fail(member, "Cannot convert a Symbol value to a number", .{});
    }
    return switch (T) {
        i32 => value.toI32(),
        u32 => value.toU32(),
        u16 => @truncate(try value.toU32()),
        i16 => @bitCast(@as(u16, @truncate(try value.toU32()))),
        else => @compileError("unsupported integer type " ++ @typeName(T)),
    };
}

// `I` is null for an interface no instance of which can exist here.
pub fn interface(self: *const InitDictionary, comptime member: []const u8, comptime I: ?type, comptime iface: []const u8, comptime flags: Flags) !?js.Value.Global {
    const value = try self.get(member) orelse return self.absent(member, flags, @as(?js.Value.Global, null));
    if (flags.nullable and value.isNull()) {
        return null;
    }
    if (isInstance(I, value)) {
        return try value.persist();
    }
    return self.fail(member, "Failed to convert value to '" ++ iface ++ "'.", .{});
}

pub fn oneOf(self: *const InitDictionary, comptime member: []const u8, comptime types: []const type, comptime union_name: []const u8, comptime flags: Flags) !?js.Value.Global {
    const value = try self.get(member) orelse return self.absent(member, flags, @as(?js.Value.Global, null));
    if (flags.nullable and value.isNull()) {
        return null;
    }
    inline for (types) |I| {
        if (isInstance(I, value)) {
            return try value.persist();
        }
    }
    return self.fail(member, "The provided value is not of type '" ++ union_name ++ "'.", .{});
}

pub fn buffer(self: *const InitDictionary, comptime member: []const u8, comptime kind: []const u8, comptime flags: Flags) !?js.Value.Global {
    const value = try self.get(member) orelse return self.absent(member, flags, @as(?js.Value.Global, null));
    if (flags.nullable and value.isNull()) {
        return null;
    }
    const matches = if (comptime std.mem.eql(u8, kind, "ArrayBuffer"))
        value.isArrayBuffer()
    else if (comptime std.mem.eql(u8, kind, "Uint8Array"))
        value.isUint8Array()
    else if (comptime std.mem.eql(u8, kind, "Uint32Array"))
        value.isUint32Array()
    else if (comptime std.mem.eql(u8, kind, "Float32Array"))
        value.isFloat32Array()
    else
        @compileError("unsupported buffer type " ++ kind);
    if (matches) {
        return try value.persist();
    }
    return self.fail(member, "Failed to convert value to '" ++ kind ++ "'.", .{});
}

// A sequence<DOMString>, kept as an array of the converted strings.
pub fn stringSequence(self: *const InitDictionary, comptime member: []const u8, comptime flags: Flags) !?js.Value.Global {
    return self.sequence(member, null, "", true, flags);
}

// A sequence of interface values; `I` as in interface.
pub fn interfaceSequence(self: *const InitDictionary, comptime member: []const u8, comptime I: ?type, comptime iface: []const u8, comptime flags: Flags) !?js.Value.Global {
    return self.sequence(member, I, iface, false, flags);
}

fn sequence(self: *const InitDictionary, comptime member: []const u8, comptime I: ?type, comptime iface: []const u8, comptime strings: bool, comptime flags: Flags) !?js.Value.Global {
    const value = try self.get(member) orelse return self.absent(member, flags, @as(?js.Value.Global, null));
    if (!value.isObject()) {
        return self.fail(member, "The provided value cannot be converted to a sequence.", .{});
    }
    const iterator = value.iterator() catch |err| switch (err) {
        error.TypeError => null,
        else => return err,
    } orelse return self.fail(member, "The object must have a callable @@iterator property.", .{});

    const array = value.local.newArray(0);
    var index: u32 = 0;
    while (try iterator.next()) |item| : (index += 1) {
        if (strings) {
            _ = try array.set(index, try self.toString(member, item), .{});
        } else {
            if (!isInstance(I, item)) {
                return self.fail(member, "Failed to convert value to '" ++ iface ++ "'.", .{});
            }
            _ = try array.set(index, item, .{});
        }
    }
    return try array.toValue().persist();
}

fn isInstance(comptime I: ?type, value: js.Value) bool {
    const T = I orelse return false;
    if (!value.isObject()) {
        return false;
    }
    _ = value.toZig(*T) catch return false;
    return true;
}

// Getters for an event's fields.
pub fn Field(comptime T: type, comptime field: []const u8) type {
    return struct {
        pub fn get(self: *const T) @FieldType(T, field) {
            return @field(self, field);
        }

        // A FrozenArray attribute: a new frozen array of the items on each get.
        pub fn frozenArray(self: *const T, exec: *js.Execution) !js.Value {
            const copy = try copyArray(@field(self, field), exec);
            const local = exec.js.local.?;
            const object_ctor = (try exec.js.globalObject(local).get("Object")).toObject();
            if (try object_ctor.getFunction("freeze")) |freeze| {
                _ = try freeze.callWithThisRethrow(js.Value, object_ctor, .{copy.toValue()});
            }
            return copy.toValue();
        }

        // A method returning a sequence: a new array of the items on each call.
        pub fn array(self: *const T, exec: *js.Execution) !js.Value {
            return (try copyArray(@field(self, field), exec)).toValue();
        }
    };
}

fn copyArray(items: ?js.Value.Global, exec: *js.Execution) !js.Array {
    const local = exec.js.local.?;
    const source = (items orelse return local.newArray(0)).local(local).toArray();
    const len: u32 = @intCast(source.len());
    const copy = local.newArray(len);
    for (0..len) |i| {
        const index: u32 = @intCast(i);
        _ = try copy.set(index, try source.get(index), .{});
    }
    return copy;
}

// A getter that returns the same value whatever the event was made with.
pub fn Constant(comptime T: type, comptime value: anytype) type {
    return struct {
        pub fn get(_: *const T) @TypeOf(value) {
            return value;
        }
    };
}

// A getter or method that returns a new promise, rejected with a DOMException.
pub fn Rejected(comptime T: type, comptime name: []const u8, comptime message: []const u8) type {
    return struct {
        pub fn call(_: *const T, exec: *js.Execution) js.Promise {
            var resolver = exec.js.local.?.createPromiseResolver();
            resolver.reject(@typeName(T), DOMException.init(message, name));
            return resolver.promise();
        }
    };
}

const testing = @import("../../../testing.zig");
test "WebApi: generated events" {
    try testing.htmlRunner("event/generated_events.html", .{});
}
