const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const Parser = @import("../../css/Parser.zig");
const StyleManager = @import("../../StyleManager.zig");

const Element = @import("../Element.zig");

const CSSRuleList = @import("CSSRuleList.zig");
const MediaList = @import("MediaList.zig");
const StyleSheet = @import("StyleSheet.zig");
const CSSRule = @import("CSSRule.zig");
const CSSStyleRule = @import("CSSStyleRule.zig");

const log = lp.log;

const CSSStyleSheet = @This();

pub const CSSError = error{
    OutOfMemory,
    IndexSizeError,
    WriteFailed,
    StringTooLarge,
    SyntaxError,
};

pub const Proto = StyleSheet;

_proto: *StyleSheet,
_href: ?[]const u8 = null,
_disabled: bool = false,
_css_rules: ?*CSSRuleList = null,
_owner_rule: ?*CSSRule = null,
_owner_node: ?*Element = null,
// [SameObject], made when first read
_media: ?*MediaList = null,
// A constructed sheet's media, from its options
_init_media: []const u8 = "",

/// CSSStyleSheetInit
pub const Init = struct {
    baseURL: ?[]const u8 = null,
    disabled: bool = false,
    // (MediaList or DOMString): a MediaList converts to its mediaText
    media: ?[]const u8 = null,
};

fn create(sheet: CSSStyleSheet, frame: *Frame) !*CSSStyleSheet {
    const self = try frame._factory.chained(.{
        StyleSheet{ ._type = undefined },
        sheet,
    });
    self._proto._type = .{ .css = self };
    return self;
}

pub fn init(options_: ?Init, frame: *Frame) !*CSSStyleSheet {
    const options = options_ orelse Init{};
    return create(.{
        ._proto = undefined,
        ._disabled = options.disabled,
        ._init_media = if (options.media) |m| try frame.dupeString(m) else "",
    }, frame);
}

pub fn initWithOwner(owner: *Element, frame: *Frame) !*CSSStyleSheet {
    return create(.{ ._proto = undefined, ._owner_node = owner }, frame);
}

pub fn asStyleSheet(self: *CSSStyleSheet) *StyleSheet {
    return self._proto;
}

pub fn getOwnerNode(self: *const CSSStyleSheet) ?*Element {
    return self._owner_node;
}

/// An element's sheet has its `media` attribute's queries; a constructed
/// one, those of its options.
pub fn getMedia(self: *CSSStyleSheet, frame: *Frame) !*MediaList {
    if (self._media) |media| return media;
    const owner = self._owner_node;
    const text = if (owner) |element| element.getAttributeSafe(comptime .wrap("media")) orelse "" else self._init_media;
    const media = try MediaList.init(text, owner, frame);
    self._media = media;
    return media;
}

fn ownerStyleManager(self: *const CSSStyleSheet, frame: *Frame) ?*StyleManager {
    const owner = self._owner_node orelse return null;
    return &(owner.ownerFrame(frame) orelse return null)._style_manager;
}

pub fn getHref(self: *const CSSStyleSheet) ?[]const u8 {
    return self._href;
}

/// The owner element's title, or null when it has none (or an empty one).
pub fn getTitle(self: *const CSSStyleSheet) ?[]const u8 {
    const owner = self._owner_node orelse return null;
    const title = owner.getAttributeSafe(comptime .wrap("title")) orelse return null;
    return if (title.len == 0) null else title;
}

fn getCssRules(self: *CSSStyleSheet, frame: *Frame) !*CSSRuleList {
    if (self._css_rules) |rules| return rules;

    const rules = try CSSRuleList.init(frame);
    self._css_rules = rules;

    if (self.getOwnerNode()) |owner| {
        if (owner.is(Element.Html.Style)) |style| {
            // Same cascade as the text StyleManager already parsed: no notify.
            const text = try style.asNode().getTextContentAlloc(frame.local_arena);
            try self.parseInto(text, frame);
        }
    }

    return rules;
}

fn getOwnerRule(self: *const CSSStyleSheet) ?*CSSRule {
    return self._owner_rule;
}

fn failedToParse(rule: []const u8, frame: *Frame) error{SyntaxError} {
    return frame.js.fail(error.SyntaxError, "Failed to parse the rule '{s}'.", .{rule});
}

// The one rule in `rule`'s text, for insertRule.
pub fn parseRule(rule: []const u8, frame: *Frame) !*CSSRule {
    var it = Parser.parseStylesheet(rule);
    const parsed_rule = it.next() orelse return failedToParse(rule, frame);

    if (it.next() != null) return failedToParse(rule, frame);

    return switch (parsed_rule) {
        .style => |s| try initStyleRule(s.selector, s.block, 0, frame),
        // Opaque placeholder for at-rules. The CSS engine doesn't apply
        // these (`@keyframes`, `@media`, ...) but JS-side reads must see
        // them via `cssRules` so CSS-in-JS libraries don't fall back to
        // per-render `<style>` injection. See #2459.
        .at_rule => |a| try CSSRule.initAtRule(atRuleTypeFor(a.keyword), a.text, frame),
    };
}

pub fn insertRule(self: *CSSStyleSheet, rule: []const u8, maybe_index: ?u32, frame: *Frame) !u32 {
    const requested_index = maybe_index orelse 0;
    const inserted = try parseRule(rule, frame);

    const rules = try self.getCssRules(frame);

    // Per spec, an index > rules.length should throw IndexSizeError. But because
    // we don't process @import and @font-face, indexes that code hard-codes can
    // be off. As a workaround, we clamp to the tail.
    // See #2214 (and the sibling #1970 / #1972 tolerance for at-rules).
    const length = rules.length();
    const index = if (requested_index > length) length else requested_index;
    if (index != requested_index) {
        log.debug(.not_implemented, "insertRule clamped index", .{});
    }
    try rules.insert(index, inserted, frame);
    if (self.ownerStyleManager(frame)) |style_manager| {
        style_manager.ruleInserted(self, inserted);
    }

    return index;
}

/// A style rule from source: its declarations, and the rules nested in its
/// block (CSS Nesting) as child rules. `depth` caps the nesting like
/// StyleManager's cap on the cascade side.
pub fn initStyleRule(selector: []const u8, block: []const u8, depth: u8, frame: *Frame) CSSError!*CSSRule {
    const style_rule = try CSSStyleRule.init(frame);
    try style_rule.setSelectorText(selector, frame);

    const style_props = try style_rule.getStyle(frame);
    const style = style_props.asCSSStyleDeclaration();
    try style.replaceStyleBlock(block, frame);

    if (depth >= StyleManager.MAX_AT_RULE_NESTING or std.mem.findScalar(u8, block, '{') == null) {
        return style_rule._proto;
    }
    var it = Parser.parseStyleBlock(block);
    while (it.nextItem()) |item| {
        const nested: *CSSRule = switch (item) {
            .declaration => continue,
            .rule => |r| try initStyleRule(r.selector, r.block, depth + 1, frame),
            .at_rule => |a| try CSSRule.initAtRule(atRuleTypeFor(a.keyword), a.text, frame),
        };
        // Created on the first nested rule: `_rules` stays null without one.
        const rules = try style_rule.getCssRules(frame);
        try rules.insert(rules.length(), nested, frame);
    }
    return style_rule._proto;
}

/// Map an at-rule keyword (without `@`) to the matching `CSSRule.Type`
/// variant. Vendor prefixes are stripped before matching
/// (`-webkit-keyframes` -> `keyframes`). Unrecognized keywords fall back
/// to `.unknown`: which maps to 0 for rule.type.
pub fn atRuleTypeFor(keyword_with_prefix: []const u8) CSSRule.Type {
    var keyword = keyword_with_prefix;
    inline for (.{ "-webkit-", "-moz-", "-ms-", "-o-" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(keyword, prefix)) {
            keyword = keyword[prefix.len..];
            break;
        }
    }

    const eql = std.ascii.eqlIgnoreCase;
    if (eql(keyword, "media")) return .media;
    if (eql(keyword, "keyframes")) return .keyframes;
    if (eql(keyword, "supports")) return .supports;
    if (eql(keyword, "font-face")) return .font_face;
    if (eql(keyword, "import")) return .import;
    if (eql(keyword, "charset")) return .charset;
    if (eql(keyword, "namespace")) return .namespace;
    if (eql(keyword, "page")) return .frame;
    if (eql(keyword, "counter-style")) return .counter_style;
    if (eql(keyword, "font-feature-values")) return .font_feature_values;
    if (eql(keyword, "viewport")) return .viewport;
    if (eql(keyword, "document")) return .document;
    if (eql(keyword, "layer")) return .layer;
    return .unknown;
}

fn deleteRule(self: *CSSStyleSheet, index: u32, frame: *Frame) !void {
    const rules = try self.getCssRules(frame);
    if (index >= rules.length()) {
        if (rules.length() == 0) {
            return frame.js.fail(error.IndexSizeError, "Style sheet is empty (length 0).", .{});
        }
        const max = @as(i64, rules.length()) - 1;
        return frame.js.fail(error.IndexSizeError, "The index provided ({d}) is larger than the maximum index ({d}).", .{ index, max });
    }
    try rules.remove(index);

    // Notify StyleManager that rules have changed
    if (self.ownerStyleManager(frame)) |style_manager| {
        style_manager.sheetModified();
    }
}

pub fn replace(self: *CSSStyleSheet, text: []const u8, frame: *Frame) CSSError!js.Promise {
    try self.replaceSync(text, frame);
    return frame.js.local.?.resolvePromise(self);
}

pub fn replaceSync(self: *CSSStyleSheet, text: []const u8, frame: *Frame) CSSError!void {
    const rules = try self.getCssRules(frame);
    rules.clear();
    try self.parseInto(text, frame);
    if (self.ownerStyleManager(frame)) |style_manager| {
        style_manager.sheetModified();
    }
}

fn parseInto(self: *CSSStyleSheet, text: []const u8, frame: *Frame) CSSError!void {
    const rules = try self.getCssRules(frame);
    var it = Parser.parseStylesheet(text);
    var index: u32 = 0;
    while (it.next()) |parsed_rule| {
        const inserted: *CSSRule = switch (parsed_rule) {
            .style => |s| try initStyleRule(s.selector, s.block, 0, frame),
            .at_rule => |a| try CSSRule.initAtRule(atRuleTypeFor(a.keyword), a.text, frame),
        };

        try rules.insert(index, inserted, frame);
        index += 1;
    }
}

// The legacy addRule(selector, style, index): "selector { style }" appended
// unless an index is given. It always returns -1.
fn addRule(self: *CSSStyleSheet, selector: ?[]const u8, style: ?[]const u8, index: ?u32, frame: *Frame) !i32 {
    const rule = try std.fmt.allocPrint(frame.local_arena, "{s} {{ {s} }}", .{ selector orelse "undefined", style orelse "undefined" });
    const at = index orelse (try self.getCssRules(frame)).length();
    _ = try self.insertRule(rule, at, frame);
    return -1;
}

fn removeRule(self: *CSSStyleSheet, index: ?u32, frame: *Frame) !void {
    return self.deleteRule(index orelse 0, frame);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CSSStyleSheet);

    pub const Meta = struct {
        pub const name = "CSSStyleSheet";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(CSSStyleSheet.init, .{});

    pub const ownerRule = bridge.accessor(CSSStyleSheet.getOwnerRule, null, .{});
    pub const cssRules = bridge.accessor(CSSStyleSheet.getCssRules, null, .{});
    pub const rules = bridge.accessor(CSSStyleSheet.getCssRules, null, .{});
    pub const addRule = bridge.function(CSSStyleSheet.addRule, .{ .length = 0 });
    pub const deleteRule = bridge.function(CSSStyleSheet.deleteRule, .{});
    pub const insertRule = bridge.function(CSSStyleSheet.insertRule, .{});
    pub const removeRule = bridge.function(CSSStyleSheet.removeRule, .{ .length = 0 });
    pub const replace = bridge.function(CSSStyleSheet.replace, .{});
    pub const replaceSync = bridge.function(CSSStyleSheet.replaceSync, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: CSSStyleSheet" {
    testing.silenceLog(&.{.js});
    try testing.htmlRunner("css/stylesheet.html", .{});
}

test "WebApi: layer @-rule cascade" {
    try testing.htmlRunner("css/layer_at_rule_cascade.html", .{});
}

test "WebApi: layer order cascade" {
    try testing.htmlRunner("css/layer_order_cascade.html", .{});
}

test "WebApi: CSS nesting" {
    try testing.htmlRunner("css/nesting.html", .{});
}
