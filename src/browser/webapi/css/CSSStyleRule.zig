const std = @import("std");
const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const CSSRule = @import("CSSRule.zig");
const CSSRuleList = @import("CSSRuleList.zig");
const CSSStyleProperties = @import("CSSStyleProperties.zig");
const CSSStyleDeclaration = @import("CSSStyleDeclaration.zig");
const StylePropertyMap = @import("StylePropertyMap.zig");
const CSSStyleSheet = @import("CSSStyleSheet.zig");
const canonical = @import("../../css/canonical.zig");

const CSSStyleRule = @This();

pub const Proto = CSSRule;

_proto: *CSSRule,
_selector_text: []const u8 = "",
_style: ?*CSSStyleProperties = null,
/// The rules nested in this rule's block (CSS Nesting), null when there are
/// none. A nested style rule keeps its selector as written (`&.active`).
_rules: ?*CSSRuleList = null,

pub fn init(frame: *Frame) !*CSSStyleRule {
    const style_rule = try frame._factory.chained(.{
        CSSRule{ ._type = undefined },
        CSSStyleRule{ ._proto = undefined },
    });
    style_rule._proto._type = .{ .style = style_rule };
    return style_rule;
}

// As Chrome serializes it; the cascade matches the text as written.
pub fn getSelectorText(self: *const CSSStyleRule, frame: *Frame) ![]const u8 {
    return (try canonical.selector(frame.local_arena, self._selector_text)) orelse self._selector_text;
}

pub fn setSelectorText(self: *CSSStyleRule, text: []const u8, frame: *Frame) !void {
    self._selector_text = try frame.dupeString(text);
}

// rule.style = text: [PutForwards=cssText]
fn setStyle(self: *CSSStyleRule, text: []const u8, frame: *Frame) !void {
    const style = try self.getStyle(frame);
    try style.asCSSStyleDeclaration().setCssText(text, frame);
}

pub fn getStyle(self: *CSSStyleRule, frame: *Frame) !*CSSStyleProperties {
    if (self._style) |style| {
        return style;
    }
    const style = try CSSStyleProperties.init(null, false, frame);
    self._style = style;
    return style;
}

pub fn getCssRules(self: *CSSStyleRule, frame: *Frame) !*CSSRuleList {
    if (self._rules) |rules| {
        return rules;
    }
    const rules = try CSSRuleList.init(frame);
    self._rules = rules;
    return rules;
}

// Nested rules (CSS nesting). They're kept, not applied.
fn insertRule(self: *CSSStyleRule, rule: []const u8, maybe_index: ?u32, frame: *Frame) !u32 {
    const rules = try self.getCssRules(frame);
    const index = maybe_index orelse 0;
    if (index > rules.length()) {
        return frame.js.fail(error.IndexSizeError, "The index provided ({d}) is larger than the maximum index ({d}).", .{ index, rules.length() });
    }
    try rules.insert(index, try CSSStyleSheet.parseRule(rule, frame), frame);
    return index;
}

fn deleteRule(self: *CSSStyleRule, index: u32, frame: *Frame) !void {
    const rules = try self.getCssRules(frame);
    if (index >= rules.length()) {
        return frame.js.fail(error.IndexSizeError, "The index provided ({d}) is larger than the maximum index ({d}).", .{ index, rules.length() -| 1 });
    }
    try rules.remove(index);
}

pub fn getCssText(self: *CSSStyleRule, frame: *Frame) ![]const u8 {
    const style_props = try self.getStyle(frame);
    const style = style_props.asCSSStyleDeclaration();
    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    try buf.writer.print("{s} {{ ", .{try self.getSelectorText(frame)});
    const start = buf.written().len;
    try style.format(&buf.writer);
    if (self._rules) |rules| {
        for (rules._rules.items) |rule| {
            if (buf.written().len > start) {
                try buf.writer.writeByte(' ');
            }
            const text = switch (rule._type) {
                .style => |nested| try nested.getCssText(frame),
                else => rule._text,
            };
            try buf.writer.writeAll(text);
        }
    }
    // An empty block serializes as "a { }", one space inside.
    try buf.writer.writeAll(if (buf.written().len > start) " }" else "}");
    return buf.written();
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CSSStyleRule);

    pub const Meta = struct {
        pub const name = "CSSStyleRule";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const selectorText = bridge.accessor(CSSStyleRule.getSelectorText, CSSStyleRule.setSelectorText, .{});
    pub const style = bridge.accessor(_style, CSSStyleRule.setStyle, .{});
    fn _style(self: *CSSStyleRule, frame: *Frame) !*CSSStyleDeclaration {
        return (try self.getStyle(frame)).asCSSStyleDeclaration();
    }
    pub const styleMap = bridge.accessor(StylePropertyMap.ruleStyleMap, null, .{});
    pub const cssRules = bridge.accessor(CSSStyleRule.getCssRules, null, .{});
    pub const deleteRule = bridge.function(CSSStyleRule.deleteRule, .{});
    pub const insertRule = bridge.function(CSSStyleRule.insertRule, .{});
};
