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

//! The GLSL ES preprocessor: directives (#version, #define, #if..., #extension,
//! #line, #error, #pragma) and macro expansion, with ANGLE's diagnostics.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Diag = @import("Diag.zig");
const Lexer = @import("Lexer.zig");
const Token = Lexer.Token;

const Preprocessor = @This();

pub const Ext = enum { derivatives, frag_depth, shader_texture_lod, draw_buffers };
pub const ext_names = [_][]const u8{ "GL_OES_standard_derivatives", "GL_EXT_frag_depth", "GL_EXT_shader_texture_lod", "GL_EXT_draw_buffers" };

pub const Options = struct {
    webgl2: bool = false,
    fragment: bool = false,
    // Extensions the context supports (WebGL1, after getExtension).
    supported: std.EnumSet(Ext) = .empty,
};

pub const Result = struct {
    tokens: []Token,
    version: u32,
    // Extensions the shader enabled with #extension (and that are supported).
    enabled: std.EnumSet(Ext),
    // An error after which parsing makes no sense.
    fatal: bool,
};

const Macro = struct {
    params: ?[]const []const u8,
    body: []const Token,
    predefined: bool = false,
};

const Cond = struct {
    // This group's lines are kept.
    active: bool,
    // Some group of this #if chain was taken.
    taken: bool,
    // The enclosing group is active.
    parent: bool,
    seen_else: bool = false,
    // The #if/#ifdef/#ifndef that opened the chain.
    at: Token,
};

arena: Allocator,
diag: *Diag,
opts: Options,
clean: []const u8,
macros: std.StringHashMapUnmanaged(Macro) = .empty,
conds: std.ArrayList(Cond) = .empty,
out: std.ArrayList(Token) = .empty,
version: u32 = 100,
enabled: std.EnumSet(Ext) = .empty,
fatal: bool = false,
// Macro argument expansion in progress, and whether it went too deep.
expand_depth: u32 = 0,
too_deep: bool = false,
// #line: reported line = physical line + line_delta.
line_delta: i64 = 0,
file: u32 = 0,

pub fn run(arena: Allocator, diag: *Diag, src: []const u8, opts: Options) Allocator.Error!Result {
    const lexed = try Lexer.tokenize(arena, src, diag);
    var self: Preprocessor = .{ .arena = arena, .diag = diag, .opts = opts, .clean = lexed.clean };
    if (diag.hasErrors()) {
        return .{ .tokens = &.{}, .version = 100, .enabled = .empty, .fatal = true };
    }
    try self.process(lexed.tokens);
    return .{ .tokens = self.out.items, .version = self.version, .enabled = self.enabled, .fatal = self.fatal };
}

fn active(self: *const Preprocessor) bool {
    if (self.conds.items.len == 0) return true;
    return self.conds.items[self.conds.items.len - 1].active;
}

fn supportedExts(self: *const Preprocessor) std.EnumSet(Ext) {
    // ESSL 3.00 shaders, and any shader of a WebGL 2 context, get none of
    // the WebGL 1 extensions.
    if (self.version != 100 or self.opts.webgl2) return .empty;
    return self.opts.supported;
}

fn define(self: *Preprocessor, name: []const u8, value: []const u8) !void {
    const body = try self.arena.alloc(Token, 1);
    body[0] = .{ .kind = .int_lit, .text = value, .line = 0 };
    try self.macros.put(self.arena, name, .{ .params = null, .body = body, .predefined = true });
}

fn predefine(self: *Preprocessor) !void {
    try self.define("GL_ES", "1");
    try self.define("GL_FRAGMENT_PRECISION_HIGH", "1");
    try self.define("__VERSION__", if (self.version == 300) "300" else "100");
    var it = self.supportedExts().iterator();
    while (it.next()) |e| try self.define(ext_names[@backingInt(e)], "1");
}

fn fix(self: *const Preprocessor, t: Token) Token {
    var r = t;
    const l: i64 = @as(i64, t.line) + self.line_delta;
    r.line = @intCast(@max(l, 0));
    r.file = self.file;
    return r;
}

fn err(self: *Preprocessor, t: Token, token: []const u8, msg: []const u8) !void {
    const f = self.fix(t);
    try self.diag.err(f.line, f.file, token, msg);
}

fn process(self: *Preprocessor, tokens: []const Token) !void {
    var run_buf: std.ArrayList(Token) = .empty;
    var seen_any = false;
    var predefined = false;
    var i: usize = 0;
    while (i < tokens.len and tokens[i].kind != .eof) {
        // One line: tokens[i..j], tokens[j] is its .eol.
        var j = i;
        while (tokens[j].kind != .eol) j += 1;
        const line = tokens[i..j];
        const eol = tokens[j];
        i = j + 1;
        if (line.len == 0) continue;

        if (line[0].is("#")) {
            // The first directive decides the version: define the macros
            // depending on it once that's known.
            if (!(line.len > 1 and line[1].is("version")) and !predefined) {
                try self.predefine();
                predefined = true;
            }
            try self.expandRun(&run_buf);
            try self.directive(line, eol, seen_any);
            if (tokens[i].kind == .eof and !std.mem.endsWith(u8, self.clean, "\n")) {
                const f = self.fix(eol);
                try self.diag.warn(f.line, f.file, "", "unexpected end of file found in directive");
            }
            if (line.len > 1 and line[1].is("version") and !predefined) {
                try self.predefine();
                predefined = true;
            }
            seen_any = true;
            if (self.fatal) return;
            continue;
        }
        if (!predefined) {
            try self.predefine();
            predefined = true;
        }
        seen_any = true;
        if (self.active()) {
            for (line) |t| try run_buf.append(self.arena, self.fix(t));
        }
    }
    try self.expandRun(&run_buf);
    if (self.conds.items.len > 0) {
        const at = self.conds.items[self.conds.items.len - 1].at;
        try self.err(at, at.text, "unexpected end of file found in conditional block");
    }
}

fn expandRun(self: *Preprocessor, run_buf: *std.ArrayList(Token)) !void {
    if (run_buf.items.len == 0) return;
    var disabled: Disabled = .{};
    try self.expand(run_buf.items, &self.out, &disabled, null);
    run_buf.clearRetainingCapacity();
}

/// The macros being rescanned, which don't expand again meanwhile.
const Disabled = struct {
    names: std.ArrayList([]const u8) = .empty,
    counts: std.StringHashMapUnmanaged(u32) = .empty,

    fn push(self: *Disabled, arena: Allocator, name: []const u8) Allocator.Error!void {
        try self.names.append(arena, name);
        const e = try self.counts.getOrPut(arena, name);
        if (!e.found_existing) e.value_ptr.* = 0;
        e.value_ptr.* += 1;
    }

    fn pop(self: *Disabled) void {
        const name = self.names.pop().?;
        self.counts.getPtr(name).?.* -= 1;
    }

    fn has(self: *const Disabled, name: []const u8) bool {
        return (self.counts.get(name) orelse 0) > 0;
    }
};

/// Nesting of macro argument expansion past which ANGLE gives up.
const max_expansion_depth = 1000;

/// Macro-expands `input` into `out`. `at`: the invocation every produced
/// token reports as its location. Rescans run on a stack of their own (a
/// chain of thousands of macros is fine); only argument expansion recurses,
/// at most max_expansion_depth deep.
fn expand(self: *Preprocessor, input: []const Token, out: *std.ArrayList(Token), disabled: *Disabled, at: ?Token) Allocator.Error!void {
    const Frame = struct {
        toks: []const Token,
        i: usize = 0,
        at: ?Token,
        // Whether the frame is a macro's rescan: done, the macro is enabled again.
        pops: bool = false,
    };
    var frames: std.ArrayList(Frame) = .empty;
    try frames.append(self.arena, .{ .toks = input, .at = at });
    while (frames.items.len > 0) {
        const fr = &frames.items[frames.items.len - 1];
        if (fr.i >= fr.toks.len) {
            if (fr.pops) disabled.pop();
            _ = frames.pop();
            continue;
        }
        const toks = fr.toks;
        const i = fr.i;
        fr.i += 1;
        var t = toks[i];
        if (fr.at) |a| {
            t.line = a.line;
            t.file = a.file;
        }
        if (t.kind != .ident) {
            try out.append(self.arena, t);
            continue;
        }
        if (std.mem.eql(u8, t.text, "__LINE__")) {
            try out.append(self.arena, .{ .kind = .int_lit, .text = try std.fmt.allocPrint(self.arena, "{d}", .{t.line}), .line = t.line, .file = t.file });
            continue;
        }
        if (std.mem.eql(u8, t.text, "__FILE__")) {
            try out.append(self.arena, .{ .kind = .int_lit, .text = try std.fmt.allocPrint(self.arena, "{d}", .{t.file}), .line = t.line, .file = t.file });
            continue;
        }
        const macro = self.macros.get(t.text) orelse {
            try out.append(self.arena, t);
            continue;
        };
        if (disabled.has(t.text)) {
            try out.append(self.arena, t);
            continue;
        }
        const params = macro.params orelse {
            try disabled.push(self.arena, t.text);
            try frames.append(self.arena, .{ .toks = macro.body, .at = t, .pops = true });
            continue;
        };
        if (i + 1 >= toks.len or !toks[i + 1].is("(")) {
            try out.append(self.arena, t);
            continue;
        }
        // Collect the arguments.
        var args: std.ArrayList([]const Token) = .empty;
        var depth: u32 = 0;
        var k = i + 2;
        var start = k;
        var closed = false;
        while (k < toks.len) : (k += 1) {
            const a = toks[k];
            if (a.is("(")) depth += 1;
            if (a.is(")")) {
                if (depth == 0) {
                    closed = true;
                    break;
                }
                depth -= 1;
            }
            if (a.is(",") and depth == 0) {
                try args.append(self.arena, toks[start..k]);
                start = k + 1;
            }
        }
        if (!closed) {
            try self.diag.err(t.line, t.file, t.text, "unexpected end of file found in macro invocation");
            fr.i = toks.len;
            continue;
        }
        fr.i = k + 1;
        if (k > i + 2 or params.len > 0) try args.append(self.arena, toks[start..k]);
        if (args.items.len != params.len) {
            try self.diag.err(t.line, t.file, t.text, if (args.items.len < params.len) "macro has too few arguments" else "macro has too many arguments");
            continue;
        }
        if (self.expand_depth >= max_expansion_depth) {
            // ANGLE drops every invocation around the one too deep.
            if (!self.too_deep) try self.diag.err(t.line, t.file, ")", "macro invocation chain too deep");
            self.too_deep = true;
            continue;
        }
        // Expand the arguments, then substitute them.
        var subst: std.ArrayList(Token) = .empty;
        self.expand_depth += 1;
        for (macro.body) |b| {
            if (b.kind == .ident) {
                if (indexOf(params, b.text)) |p| {
                    try self.expand(args.items[p], &subst, disabled, t);
                    continue;
                }
            }
            try subst.append(self.arena, b);
        }
        self.expand_depth -= 1;
        if (self.too_deep) {
            if (self.expand_depth == 0) self.too_deep = false;
            continue;
        }
        try disabled.push(self.arena, t.text);
        try frames.append(self.arena, .{ .toks = subst.items, .at = t, .pops = true });
    }
}

fn indexOf(list: []const []const u8, name: []const u8) ?usize {
    for (list, 0..) |p, i| {
        if (std.mem.eql(u8, p, name)) return i;
    }
    return null;
}

fn directive(self: *Preprocessor, line: []const Token, eol: Token, seen_any: bool) !void {
    if (line.len == 1) return; // the null directive
    const name_tok = line[1];
    const name = name_tok.text;
    const args = line[2..];

    // Conditionals are tracked even inside skipped groups.
    if (std.mem.eql(u8, name, "if") or std.mem.eql(u8, name, "ifdef") or std.mem.eql(u8, name, "ifndef")) {
        const parent = self.active();
        var taken = false;
        if (parent) {
            if (std.mem.eql(u8, name, "if")) {
                taken = (try self.evalCondition(name_tok, args)) != 0;
            } else {
                if (args.len == 0 or args[0].kind != .ident) {
                    try self.err(name_tok, name, "unexpected token after conditional expression");
                    self.fatal = true;
                    return;
                }
                const defined = self.macros.contains(args[0].text);
                taken = if (std.mem.eql(u8, name, "ifdef")) defined else !defined;
            }
        }
        try self.conds.append(self.arena, .{ .active = parent and taken, .taken = taken, .parent = parent, .at = name_tok });
        return;
    }
    if (std.mem.eql(u8, name, "elif")) {
        if (self.conds.items.len == 0) {
            try self.err(name_tok, name, "unexpected #elif found without a matching #if");
            self.fatal = true;
            return;
        }
        const c = &self.conds.items[self.conds.items.len - 1];
        if (c.seen_else) {
            try self.err(name_tok, name, "#elif found after #else");
            self.fatal = true;
            return;
        }
        if (c.taken or !c.parent) {
            c.active = false;
        } else {
            const v = try self.evalCondition(name_tok, args);
            c.active = v != 0;
            c.taken = c.active;
        }
        return;
    }
    if (std.mem.eql(u8, name, "else")) {
        if (self.conds.items.len == 0) {
            try self.err(name_tok, name, "unexpected #else found without a matching #if");
            self.fatal = true;
            return;
        }
        const c = &self.conds.items[self.conds.items.len - 1];
        if (c.seen_else) {
            try self.err(name_tok, name, "#else after #else");
            self.fatal = true;
            return;
        }
        c.seen_else = true;
        c.active = c.parent and !c.taken;
        c.taken = true;
        return;
    }
    if (std.mem.eql(u8, name, "endif")) {
        if (self.conds.items.len == 0) {
            try self.err(name_tok, name, "unexpected #endif found without a matching #if");
            self.fatal = true;
            return;
        }
        _ = self.conds.pop();
        return;
    }
    if (!self.active()) return;

    if (std.mem.eql(u8, name, "version")) return self.versionDirective(name_tok, args, seen_any);
    if (std.mem.eql(u8, name, "define")) return self.defineDirective(name_tok, args);
    if (std.mem.eql(u8, name, "undef")) {
        if (args.len == 0 or args[0].kind != .ident) {
            try self.err(name_tok, name, "invalid macro name");
            return;
        }
        if (self.macros.get(args[0].text)) |m| {
            if (m.predefined) {
                try self.err(args[0], args[0].text, "predefined macro undefined");
                return;
            }
        }
        _ = self.macros.remove(args[0].text);
        return;
    }
    if (std.mem.eql(u8, name, "extension")) return self.extensionDirective(name_tok, args);
    if (std.mem.eql(u8, name, "error")) {
        const start = name_tok.pos + name_tok.text.len;
        const text = std.mem.trimEnd(u8, self.clean[start..eol.pos], " \t");
        try self.err(name_tok, "", text);
        self.fatal = true;
        return;
    }
    if (std.mem.eql(u8, name, "pragma")) return self.pragmaDirective(args);
    if (std.mem.eql(u8, name, "line")) {
        var expanded: std.ArrayList(Token) = .empty;
        var disabled: Disabled = .{};
        try self.expand(args, &expanded, &disabled, null);
        const e = expanded.items;
        if (e.len == 0 or e[0].kind != .int_lit) {
            try self.err(name_tok, name, "invalid line number");
            return;
        }
        const n = parseInt(e[0].text) orelse 0;
        // The next physical line gets number n.
        self.line_delta = n - (@as(i64, name_tok.line) + 1);
        if (e.len > 1 and e[1].kind == .int_lit) {
            self.file = @intCast(@max(parseInt(e[1].text) orelse 0, 0));
        }
        return;
    }
    try self.err(name_tok, name, "invalid directive name");
}

fn versionDirective(self: *Preprocessor, name_tok: Token, args: []const Token, seen_any: bool) !void {
    if (seen_any) {
        try self.err(name_tok, "version", "#version directive must occur before anything else, except for comments and white space");
        return;
    }
    if (args.len == 0 or args[0].kind != .int_lit) {
        try self.err(name_tok, "version", "invalid version number");
        self.fatal = true;
        return;
    }
    const v = parseInt(args[0].text) orelse 0;
    if (v == 100) {
        self.version = 100;
        return;
    }
    if (v == 300 and args.len > 1 and args[1].is("es")) {
        if (!self.opts.webgl2) {
            try self.err(name_tok, "", "unsupported shader version 300");
            try self.diag.bare("0:?: '' : syntax error");
            self.fatal = true;
            return;
        }
        if (name_tok.line != 1) {
            try self.err(name_tok, "\n", "#version directive must occur on the first line of the shader");
            return;
        }
        self.version = 300;
        return;
    }
    try self.err(args[0], args[0].text, "client/version number not supported");
    self.fatal = true;
}

fn defineDirective(self: *Preprocessor, name_tok: Token, args: []const Token) !void {
    if (args.len == 0 or args[0].kind != .ident) {
        try self.err(name_tok, "define", "invalid macro name");
        return;
    }
    const mname = args[0];
    if (std.mem.startsWith(u8, mname.text, "GL_")) {
        try self.err(mname, mname.text, "macro name is reserved");
        return;
    }
    if (std.mem.indexOf(u8, mname.text, "__") != null) {
        try self.err(mname, mname.text, "macro names containing \"__\" are reserved");
        return;
    }
    var params: ?[]const []const u8 = null;
    var body = args[1..];
    if (args.len > 1 and args[1].is("(") and !args[1].space) {
        var list: std.ArrayList([]const u8) = .empty;
        var k: usize = 2;
        while (k < args.len and !args[k].is(")")) : (k += 1) {
            if (args[k].kind == .ident) {
                try list.append(self.arena, args[k].text);
            } else if (!args[k].is(",")) {
                try self.err(args[k], args[k].text, "unexpected token in macro parameter list");
                return;
            }
        }
        if (k >= args.len) {
            try self.err(mname, mname.text, "unexpected end of macro parameter list");
            return;
        }
        params = list.items;
        body = args[k + 1 ..];
    }
    if (self.macros.get(mname.text)) |old| {
        if (old.predefined) {
            try self.err(mname, mname.text, "predefined macro redefined");
            return;
        }
        if (!sameTokens(old.body, body)) {
            try self.err(mname, mname.text, "macro redefined");
            return;
        }
    }
    try self.macros.put(self.arena, mname.text, .{ .params = params, .body = body });
}

fn sameTokens(a: []const Token, b: []const Token) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x.text, y.text)) return false;
    }
    return true;
}

fn extensionDirective(self: *Preprocessor, name_tok: Token, args: []const Token) !void {
    if (args.len != 3 or args[0].kind != .ident or !args[1].is(":") or args[2].kind != .ident) {
        try self.err(name_tok, "extension", "invalid extension directive");
        return;
    }
    const ext = args[0].text;
    const behavior = args[2].text;
    const known = [_][]const u8{ "require", "enable", "warn", "disable" };
    if (indexOf(&known, behavior) == null) {
        try self.err(args[2], behavior, "invalid extension behavior");
        return;
    }
    if (std.mem.eql(u8, ext, "all")) {
        if (std.mem.eql(u8, behavior, "require") or std.mem.eql(u8, behavior, "enable")) {
            try self.err(args[0], ext, "extension 'all' cannot have 'require' or 'enable' behavior");
        }
        if (std.mem.eql(u8, behavior, "disable")) self.enabled = .empty;
        return;
    }
    const supported = self.supportedExts();
    for (ext_names, 0..) |n, idx| {
        if (!std.mem.eql(u8, n, ext)) continue;
        const e: Ext = @fromBackingInt(@intCast(idx));
        if (!supported.contains(e)) break;
        if (std.mem.eql(u8, behavior, "disable")) {
            self.enabled.remove(e);
        } else {
            self.enabled.insert(e);
        }
        return;
    }
    if (std.mem.eql(u8, behavior, "require")) {
        try self.err(args[0], ext, "extension is not supported");
        self.fatal = true;
    } else if (!std.mem.eql(u8, behavior, "disable")) {
        const f = self.fix(args[0]);
        try self.diag.warn(f.line, f.file, ext, "extension is not supported");
    }
}

/// `#pragma name`, `#pragma name(value)`, `#pragma STDGL ...`.
fn pragmaDirective(self: *Preprocessor, args: []const Token) !void {
    if (args.len == 0) return;
    const name = args[0];
    if (name.is("STDGL")) return;
    var value: ?Token = null;
    if (args.len >= 4 and args[1].is("(") and args[3].is(")")) {
        value = args[2];
    } else if (args.len > 1) {
        try self.err(name, name.text, "invalid pragma");
        return;
    }
    if (name.is("optimize") or name.is("debug")) {
        if (value) |v| {
            if (!v.is("on") and !v.is("off")) try self.err(v, v.text, "invalid pragma value - 'on' or 'off' expected");
        }
        return;
    }
    const f = self.fix(name);
    try self.diag.warn(f.line, f.file, name.text, "unrecognized pragma");
}

pub fn parseInt(text: []const u8) ?i64 {
    var t = text;
    while (t.len > 0 and (t[t.len - 1] == 'u' or t[t.len - 1] == 'U')) t = t[0 .. t.len - 1];
    if (t.len > 2 and t[0] == '0' and (t[1] == 'x' or t[1] == 'X')) {
        return std.fmt.parseInt(i64, t[2..], 16) catch null;
    }
    if (t.len > 1 and t[0] == '0') {
        return std.fmt.parseInt(i64, t[1..], 8) catch null;
    }
    return std.fmt.parseInt(i64, t, 10) catch null;
}

// #if expressions.

/// What ANGLE's expression parser (Bison) does with an #if: values are 64
/// bits, an undefined identifier is an error worth -1, other errors give 0.
/// The parse runs on an explicit stack, and that stack overflows where
/// Bison's does (10000 states).
const CondParser = struct {
    pp: *Preprocessor,
    toks: []const Token,
    // The end of the directive, for locations.
    eod: Token,
    // A `defined` without a name, reported when the parse reaches it.
    bad_defined: ?Token = null,
    pos: usize = 0,
    // Inside the right side of a || or && that its left side decides.
    ignoring: u32 = 0,

    const max_states = 10000;

    const Item = struct {
        kind: enum { value, unary, paren, op },
        tok: Token,
        value: i64 = 0,
        prec: u8 = 0,
        ignores: bool = false,
    };

    const Outcome = struct { value: i64, rest: Token };

    fn isEod(t: Token) bool {
        return t.kind == .eof;
    }

    fn next(self: *CondParser) !Token {
        if (self.pos < self.toks.len) {
            self.pos += 1;
            return self.toks[self.pos - 1];
        }
        if (self.bad_defined) |d| {
            self.bad_defined = null;
            try self.pp.err(d, d.text, "unexpected token");
        }
        return self.eod;
    }

    fn prec(t: Token) ?u8 {
        if (t.kind != .punct) return null;
        const ops = [_]struct { []const u8, u8 }{
            .{ "||", 1 }, .{ "&&", 2 }, .{ "|", 3 },  .{ "^", 4 },  .{ "&", 5 },  .{ "==", 6 }, .{ "!=", 6 },
            .{ "<", 7 },  .{ ">", 7 },  .{ "<=", 7 }, .{ ">=", 7 }, .{ "<<", 8 }, .{ ">>", 8 }, .{ "+", 9 },
            .{ "-", 9 },  .{ "*", 10 }, .{ "/", 10 }, .{ "%", 10 },
        };
        for (ops) |o| {
            if (std.mem.eql(u8, o[0], t.text)) return o[1];
        }
        return null;
    }

    fn isUnary(t: Token) bool {
        return t.kind == .punct and (t.is("-") or t.is("+") or t.is("!") or t.is("~"));
    }

    /// The parse; null after a syntax error or overflow (reported, value 0).
    fn parse(self: *CondParser) !?Outcome {
        var stack: std.ArrayList(Item) = .empty;
        var states: u32 = 1;
        var t = try self.next();
        while (true) {
            // An operand, after any prefix operators and parentheses.
            while (true) {
                var item: Item = .{ .kind = .value, .tok = t };
                if (t.kind == .int_lit and intLiteral(t.text) != null) {
                    const lit = intLiteral(t.text).?;
                    if (lit.overflow) try self.pp.err(t, t.text, "integer overflow");
                    item.value = lit.value;
                } else if (t.kind == .ident) {
                    item.value = -1;
                } else if (isUnary(t)) {
                    item.kind = .unary;
                } else if (t.is("(")) {
                    item.kind = .paren;
                } else return self.syntaxError(t);
                try stack.append(self.pp.arena, item);
                states += 1;
                if (states >= max_states) return self.exhausted(t);
                if (item.kind == .value) {
                    if (t.kind == .ident and self.ignoring == 0) try self.pp.err(t, t.text, "unexpected token after conditional expression");
                    break;
                }
                t = try self.next();
            }
            t = try self.next();
            // After an operand: shift an operator, close a parenthesis, or stop.
            while (true) {
                if (prec(t)) |p| {
                    try self.reduce(&stack, &states, p, t);
                    const lhs = stack.items[stack.items.len - 1].value;
                    const ignores = (t.is("||") and lhs != 0) or (t.is("&&") and lhs == 0);
                    try stack.append(self.pp.arena, .{ .kind = .op, .tok = t, .prec = p, .ignores = ignores });
                    // || and && carry a mid-rule action: a state of their own.
                    states += if (p <= 2) 2 else 1;
                    if (states >= max_states) return self.exhausted(t);
                    if (ignores) self.ignoring += 1;
                    t = try self.next();
                    break;
                }
                try self.reduce(&stack, &states, 1, t);
                const open = stack.items.len >= 2 and stack.items[stack.items.len - 2].kind == .paren;
                if (t.is(")") and open) {
                    states += 1;
                    if (states >= max_states) return self.exhausted(t);
                    const v = stack.pop().?.value;
                    _ = stack.pop();
                    try stack.append(self.pp.arena, .{ .kind = .value, .tok = t, .value = v });
                    states -= 2;
                    t = try self.next();
                    continue;
                }
                // Bison accepts as soon as nothing can extend the expression.
                if (open) return self.syntaxError(t);
                for (stack.items) |it| {
                    if (it.kind == .paren) return self.syntaxError(t);
                }
                return .{ .value = stack.items[stack.items.len - 1].value, .rest = t };
            }
        }
    }

    /// Applies the prefix operators and binary operators binding at least as
    /// tight as `min` sitting under the value on top.
    fn reduce(self: *CondParser, stack: *std.ArrayList(Item), states: *u32, min: u8, at: Token) !void {
        while (stack.items.len >= 2) {
            const below = stack.items[stack.items.len - 2];
            const top = stack.items[stack.items.len - 1].value;
            if (below.kind == .unary) {
                const v: i64 = if (below.tok.is("-")) 0 -% top else if (below.tok.is("+")) top else if (below.tok.is("!")) @intFromBool(top == 0) else ~top;
                stack.items.len -= 2;
                try stack.append(self.pp.arena, .{ .kind = .value, .tok = below.tok, .value = v });
                states.* -= 1;
                continue;
            }
            if (below.kind != .op or below.prec < min) return;
            if (below.ignores) self.ignoring -= 1;
            const lhs = stack.items[stack.items.len - 3].value;
            const v = try self.apply(below.tok.text, lhs, top, at);
            stack.items.len -= 3;
            try stack.append(self.pp.arena, .{ .kind = .value, .tok = below.tok, .value = v });
            states.* -= if (below.prec <= 2) 3 else 2;
        }
    }

    fn apply(self: *CondParser, op: []const u8, a: i64, b: i64, at: Token) !i64 {
        const eql = std.mem.eql;
        if (eql(u8, op, "||")) return @intFromBool(a != 0 or b != 0);
        if (eql(u8, op, "&&")) return @intFromBool(a != 0 and b != 0);
        if (eql(u8, op, "|")) return a | b;
        if (eql(u8, op, "^")) return a ^ b;
        if (eql(u8, op, "&")) return a & b;
        if (eql(u8, op, "==")) return @intFromBool(a == b);
        if (eql(u8, op, "!=")) return @intFromBool(a != b);
        if (eql(u8, op, "<")) return @intFromBool(a < b);
        if (eql(u8, op, ">")) return @intFromBool(a > b);
        if (eql(u8, op, "<=")) return @intFromBool(a <= b);
        if (eql(u8, op, ">=")) return @intFromBool(a >= b);
        if (eql(u8, op, "+")) return a +% b;
        if (eql(u8, op, "-")) return a -% b;
        if (eql(u8, op, "*")) return a *% b;
        if (eql(u8, op, "<<") or eql(u8, op, ">>")) {
            if (b < 0 or b > 31) {
                if (self.ignoring == 0) try self.pp.err(at, try std.fmt.allocPrint(self.pp.arena, "{d} {s} {d}", .{ a, op, b }), "shift exponent is negative or undefined");
                return 0;
            }
            const sh: u6 = @intCast(b);
            const u: u64 = @bitCast(a);
            if (op[0] == '<') return @bitCast(u << sh);
            return if (a < 0) @bitCast(u >> sh) else a >> sh;
        }
        // / and %.
        if (b == 0) {
            if (self.ignoring == 0) try self.pp.err(at, try std.fmt.allocPrint(self.pp.arena, "{d} {s} {d}", .{ a, op, b }), "division by zero");
            return 0;
        }
        if (a == std.math.minInt(i64) and b == -1) return 0;
        return if (op[0] == '/') @divTrunc(a, b) else @rem(a, b);
    }

    fn syntaxError(self: *CondParser, t: Token) !?Outcome {
        try self.pp.err(t, "syntax error", "invalid expression");
        if (!isEod(t)) try self.pp.err(t, t.text, "unexpected token after conditional expression");
        return null;
    }

    fn exhausted(self: *CondParser, t: Token) !?Outcome {
        try self.pp.err(t, "memory exhausted", "invalid expression");
        try self.pp.err(t, "", "out of memory");
        if (!isEod(t)) try self.pp.err(t, t.text, "unexpected token after conditional expression");
        return null;
    }
};

/// An #if integer the way ANGLE reads it: 32 bits unsigned, saturating with
/// an error past that; null: not a number at all (like `0x`).
fn intLiteral(text: []const u8) ?struct { value: i64, overflow: bool } {
    var t = text;
    while (t.len > 0 and (t[t.len - 1] == 'u' or t[t.len - 1] == 'U')) t = t[0 .. t.len - 1];
    var base: u8 = 10;
    if (t.len >= 2 and t[0] == '0' and (t[1] == 'x' or t[1] == 'X')) {
        base = 16;
        t = t[2..];
    } else if (t.len > 1 and t[0] == '0') {
        base = 8;
        t = t[1..];
    }
    if (t.len == 0) return null;
    var v: u64 = 0;
    var overflow = false;
    for (t) |c| {
        const d = std.fmt.charToDigit(c, base) catch return null;
        if (!overflow) {
            v = v * base + d;
            if (v > std.math.maxInt(u32)) overflow = true;
        }
    }
    return .{ .value = if (overflow) std.math.maxInt(u32) else @intCast(v), .overflow = overflow };
}

fn evalCondition(self: *Preprocessor, name_tok: Token, args: []const Token) !i64 {
    // `defined X` / `defined(X)` first, then macro expansion. A `defined`
    // without a name ends the expression there.
    var pre: std.ArrayList(Token) = .empty;
    var bad_defined: ?Token = null;
    const eod: Token = .{ .kind = .eof, .text = "\n", .line = name_tok.line, .file = name_tok.file };
    var k: usize = 0;
    while (k < args.len) : (k += 1) {
        const t = args[k];
        if (t.is("defined")) {
            var name: ?Token = null;
            const at = if (k + 1 < args.len) args[k + 1] else eod;
            if (at.kind == .ident) {
                name = at;
                k += 1;
            } else if (at.is("(")) {
                const id = if (k + 2 < args.len) args[k + 2] else eod;
                const close = if (k + 3 < args.len) args[k + 3] else eod;
                if (id.kind != .ident) {
                    bad_defined = id;
                } else if (!close.is(")")) {
                    bad_defined = close;
                } else {
                    name = id;
                    k += 3;
                }
            } else bad_defined = at;
            const n = name orelse break;
            try pre.append(self.arena, .{ .kind = .int_lit, .text = if (self.macros.contains(n.text)) "1" else "0", .line = t.line, .file = t.file });
            continue;
        }
        try pre.append(self.arena, t);
    }
    var expanded: std.ArrayList(Token) = .empty;
    var disabled: Disabled = .{};
    try self.expand(pre.items, &expanded, &disabled, null);
    var p: CondParser = .{ .pp = self, .toks = expanded.items, .eod = .{ .kind = .eof, .text = "", .line = name_tok.line, .file = name_tok.file }, .bad_defined = bad_defined };
    const r = try p.parse() orelse return 0;
    if (!CondParser.isEod(r.rest)) try self.err(r.rest, r.rest.text, "unexpected token after conditional expression");
    return r.value;
}

const testing = std.testing;

test "Preprocessor: macros and conditionals" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag = Diag.init(arena);
    const src =
        \\#define N 3
        \\#define SQ(x) ((x)*(x))
        \\#if N > 2 && defined(N)
        \\float a = SQ(N);
        \\#else
        \\float b;
        \\#endif
        \\#ifdef GL_ES
        \\int l = __LINE__;
        \\#endif
    ;
    const r = try run(arena, &diag, src, .{});
    try testing.expectEqual(false, diag.hasErrors());
    var texts: std.ArrayList(u8) = .empty;
    for (r.tokens) |t| {
        try texts.appendSlice(arena, t.text);
        try texts.append(arena, ' ');
    }
    try testing.expectEqualStrings("float a = ( ( 3 ) * ( 3 ) ) ; int l = 9 ; ", texts.items);
    try testing.expectEqual(@as(u32, 4), r.tokens[0].line);
}

test "Preprocessor: diagnostics" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "#error custom message\nvoid main() {}", "ERROR: 0:1: '' :  custom message\n" },
        .{ "#if FOO\n#endif\n", "ERROR: 0:1: 'FOO' : unexpected token after conditional expression\n" },
        .{ "#define GL_FOO 1\n", "ERROR: 0:1: 'GL_FOO' : macro name is reserved\n" },
        .{ "#version 200\n", "ERROR: 0:1: '200' : client/version number not supported\n" },
        .{ "void main() {}\n#version 100\n", "ERROR: 0:2: 'version' : #version directive must occur before anything else, except for comments and white space\n" },
        .{ "#version 300 es\n", "ERROR: 0:1: '' : unsupported shader version 300\nERROR: 0:?: '' : syntax error\n" },
        .{ "#extension GL_FOO_bar : enable\n", "WARNING: 0:1: 'GL_FOO_bar' : extension is not supported\n" },
        .{ "#extension GL_OES_standard_derivatives : require\n", "ERROR: 0:1: 'GL_OES_standard_derivatives' : extension is not supported\n" },
        .{ "#foo\n", "ERROR: 0:1: 'foo' : invalid directive name\n" },
        .{ "float x = 1.0; $", "ERROR: 0:1: '$' : invalid character\n" },
    };
    for (cases) |c| {
        var diag = Diag.init(arena);
        _ = try run(arena, &diag, c[0], .{});
        const log = try diag.render(testing.allocator);
        defer testing.allocator.free(log);
        try testing.expectEqualStrings(c[1], log);
    }
}
