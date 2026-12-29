const std = @import("std");
const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");

const CSSStyleRule = @import("CSSStyleRule.zig");
const CSSStyleSheet = @import("CSSStyleSheet.zig");
const CSSStyleProperties = @import("CSSStyleProperties.zig");
const StyleManager = @import("../../StyleManager.zig");
const Parser = @import("../../css/Parser.zig");
const canonical = @import("../../css/canonical.zig");
const media_list = @import("../../css/media_list.zig");

const Writer = std.Io.Writer;

const CSSRule = @This();

pub const Type = union(enum) {
    style: *CSSStyleRule,
    charset: void,
    import: void,
    media: void,
    font_face: void,
    frame: void,
    keyframes: void,
    keyframe: void,
    margin: void,
    namespace: void,
    counter_style: void,
    supports: void,
    document: void,
    font_feature_values: void,
    viewport: void,
    region_style: void,
    layer: void,
    unknown: void,
};

_type: Type,
/// Original source text for at-rules (`@keyframes`, `@media`, ...). Empty
/// for `.style` because `CSSStyleRule.getCssText` constructs its own
/// serialization from selector + declarations. The bridge dispatches the
/// most-derived `cssText` accessor (CSSStyleRule's), so this field only
/// surfaces for opaque at-rule placeholders. See lightpanda-io/browser#2459.
_text: []const u8 = "",
/// A @keyframes or @media rule's cssText as Chrome serializes it, made from
/// `_text` on the first read.
_css_text: ?[]const u8 = null,

pub fn as(self: *CSSRule, comptime T: type) *T {
    return self.is(T).?;
}

pub fn is(self: *CSSRule, comptime T: type) ?*T {
    switch (self._type) {
        .style => |r| return if (T == CSSStyleRule) r else null,
        else => return null,
    }
}

pub fn init(rule_type: Type, frame: *Frame) !*CSSRule {
    return frame._factory.create(CSSRule{
        ._type = rule_type,
    });
}

/// Construct an at-rule placeholder with stored source text. Used when an
/// `@keyframes` / `@media` / etc. lands via `insertRule` or `replaceSync`
/// so that JS-side reads via `cssRules` see the rule (matching length and
/// `cssText`) without the CSS engine actually applying it.
pub fn initAtRule(rule_type: Type, text: []const u8, frame: *Frame) !*CSSRule {
    return frame._factory.create(CSSRule{
        ._type = rule_type,
        ._text = try frame.dupeString(text),
    });
}

pub fn getType(self: *const CSSRule) u16 {
    return switch (self._type) {
        // `@layer` rules postdate the legacy numeric type constants, so
        // their `type` is 0 (CSSOM §6.4.1) — same as unknown at-rules.
        .layer, .unknown => 0,
        else => @as(u16, @backingInt(std.meta.activeTag(self._type))) + 1,
    };
}

pub fn getCssText(self: *CSSRule, frame: *Frame) ![]const u8 {
    switch (self._type) {
        .style => |rule| return rule.getCssText(frame),
        .keyframes, .media => {},
        else => return self._text,
    }
    if (self._css_text) |text| {
        return text;
    }
    var buf: Writer.Allocating = .init(frame.local_arena);
    const written = switch (self._type) {
        .keyframes => writeKeyframes(&buf.writer, self._text, frame),
        .media => writeMedia(&buf.writer, self._text, frame),
        else => unreachable,
    } catch |err| switch (err) {
        error.WriteFailed, error.NoSpaceLeft => return error.OutOfMemory,
        else => |e| return e,
    };
    const text = if (written) try frame.dupeString(buf.written()) else self._text;
    self._css_text = text;
    return text;
}

// "@keyframes name { \n", a line for each keyframe, then "}". False for a
// rule it can't read, which keeps its source text.
fn writeKeyframes(w: *Writer, text: []const u8, frame: *Frame) !bool {
    var end: usize = 1;
    while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '-')) end += 1;
    const block = StyleManager.atRuleBlock(text, text[0..end]) orelse return false;
    const name = std.mem.trim(u8, block.prelude, &std.ascii.whitespace);
    if (name.len == 0) {
        return false;
    }
    try w.writeByte('@');
    for (text[1..end]) |c| try w.writeByte(std.ascii.toLower(c));
    try w.writeByte(' ');
    try canonical.writeCustomIdent(w, name);
    try w.writeAll(" { \n");
    var it = Parser.parseStylesheet(block.body);
    while (it.next()) |item| {
        const keyframe = switch (item) {
            .style => |s| s,
            .at_rule => continue,
        };
        try w.writeAll("  ");
        if (!try canonical.writeKeyframeKeys(w, keyframe.selector)) {
            return false;
        }
        const style = try CSSStyleProperties.init(null, false, frame);
        const declarations = style.asCSSStyleDeclaration();
        try declarations.replaceStyleBlock(keyframe.block, frame);
        var formatted: Writer.Allocating = .init(frame.local_arena);
        try declarations.format(&formatted.writer);
        try w.writeAll(" { ");
        if (formatted.written().len > 0) {
            try w.writeAll(formatted.written());
            try w.writeByte(' ');
        }
        try w.writeAll("}\n");
    }
    try w.writeByte('}');
    return true;
}

// "@media query {\n", each rule on its own line indented by two spaces,
// then "}". A nested at-rule keeps its source text.
fn writeMedia(w: *Writer, text: []const u8, frame: *Frame) !bool {
    const block = StyleManager.atRuleBlock(text, "@media") orelse return false;
    const queries = try media_list.parseList(frame.local_arena, block.prelude);
    if (queries.len == 0) {
        return false;
    }
    try w.writeAll("@media ");
    try w.writeAll(try media_list.join(frame.local_arena, queries));
    try w.writeAll(" {\n");
    var it = Parser.parseStylesheet(block.body);
    while (it.next()) |item| {
        try w.writeAll("  ");
        switch (item) {
            .style => |s| {
                const rule = try CSSStyleSheet.initStyleRule(s.selector, s.block, 0, frame);
                try w.writeAll(try rule._type.style.getCssText(frame));
            },
            .at_rule => |a| try w.writeAll(a.text),
        }
        try w.writeByte('\n');
    }
    try w.writeByte('}');
    return true;
}

fn getParentRule(_: *const CSSRule) ?*CSSRule {
    return null;
}

fn getParentStyleSheet(self: *const CSSRule) ?*CSSRule {
    _ = self;
    return null;
}

fn ignoreCssText(_: *CSSRule, _: []const u8) void {}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CSSRule);

    pub const Meta = struct {
        pub const name = "CSSRule";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const @"type" = bridge.accessor(CSSRule.getType, null, .{});
    // Assigning cssText does nothing, as the spec says.
    pub const cssText = bridge.accessor(CSSRule.getCssText, CSSRule.ignoreCssText, .{});
    pub const parentRule = bridge.accessor(CSSRule.getParentRule, null, .{});
    pub const parentStyleSheet = bridge.accessor(CSSRule.getParentStyleSheet, null, .{});

    // Spec rule-type constants. Wrapped with `bridge.property(.template)` so
    // they're exposed on the JS-side `CSSRule` constructor (e.g.
    // `CSSRule.KEYFRAMES_RULE === 7`). Without the wrapping these are plain
    // Zig declarations that never reach JS, and code reading them gets
    // `undefined`.
    pub const STYLE_RULE = bridge.property(1, .{ .template = true });

    pub const CHARSET_RULE = bridge.property(2, .{ .template = true });
    pub const IMPORT_RULE = bridge.property(3, .{ .template = true });
    pub const MEDIA_RULE = bridge.property(4, .{ .template = true });
    pub const FONT_FACE_RULE = bridge.property(5, .{ .template = true });
    pub const PAGE_RULE = bridge.property(6, .{ .template = true });
    pub const MARGIN_RULE = bridge.property(9, .{ .template = true });
    pub const NAMESPACE_RULE = bridge.property(10, .{ .template = true });
    pub const KEYFRAMES_RULE = bridge.property(7, .{ .template = true });
    pub const KEYFRAME_RULE = bridge.property(8, .{ .template = true });
    pub const COUNTER_STYLE_RULE = bridge.property(11, .{ .template = true });
    pub const FONT_FEATURE_VALUES_RULE = bridge.property(14, .{ .template = true });
    pub const SUPPORTS_RULE = bridge.property(12, .{ .template = true });
};
