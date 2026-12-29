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

// https://w3c.github.io/trusted-types/dist/spec/
//
// Policies and the trusted values they make. No CSP enforces them, so a sink
// takes a plain string as readily as a trusted value (whose string it reads).
//
// In Chrome, eval() compiles a TrustedScript: Blink marks its template
// "code-like" (ObjectTemplate::SetCodeLike), and V8 stringifies such an
// object for eval() and Function() wherever string code generation is
// allowed. Without that, eval() hands a TrustedScript back unchanged, and
// scripts that pass their eval input through a policy whenever `trustedTypes`
// exists break: Cloudflare Turnstile gets an object where it expects a
// function, and throws. So `trustedTypes` is exposed only where the linked
// V8 lets us mark TrustedScript (see Snapshot.codeLikeSupported).
pub fn exposed() bool {
    return js.codeLikeSupported();
}

const std = @import("std");
const lp = @import("lightpanda");
const js = @import("../js/js.zig");

const Execution = js.Execution;

pub fn registerTypes() []const type {
    return &.{
        TrustedHTML,
        TrustedScript,
        TrustedScriptURL,
        TrustedTypePolicy,
        TrustedTypePolicyFactory,
    };
}

const html_ns = "http://www.w3.org/1999/xhtml";
const svg_ns = "http://www.w3.org/2000/svg";
const xlink_ns = "http://www.w3.org/1999/xlink";

const Kind = enum {
    html,
    script,
    script_url,

    fn interfaceName(self: Kind) []const u8 {
        return switch (self) {
            .html => "TrustedHTML",
            .script => "TrustedScript",
            .script_url => "TrustedScriptURL",
        };
    }

    fn member(self: Kind) []const u8 {
        return switch (self) {
            .html => "createHTML",
            .script => "createScript",
            .script_url => "createScriptURL",
        };
    }
};

fn TrustedValue(comptime kind: Kind) type {
    return struct {
        _value: []const u8,

        const Self = @This();

        fn toString(self: *const Self) []const u8 {
            return self._value;
        }

        pub const JsApi = struct {
            pub const bridge = js.Bridge(Self);

            pub const Meta = struct {
                pub const name = kind.interfaceName();
                pub var class_id: bridge.ClassId = undefined;
                // eval(trustedScript) compiles its string
                pub const code_like = kind == .script;
            };

            pub const toJSON = bridge.function(Self.toString, .{});
            pub const toString = bridge.function(Self.toString, .{});
        };
    };
}

pub const TrustedHTML = TrustedValue(.html);
pub const TrustedScript = TrustedValue(.script);
pub const TrustedScriptURL = TrustedValue(.script_url);

pub const TrustedTypePolicy = struct {
    _name: []const u8,
    _create_html: ?js.Function.Global = null,
    _create_script: ?js.Function.Global = null,
    _create_script_url: ?js.Function.Global = null,

    fn getName(self: *const TrustedTypePolicy) []const u8 {
        return self._name;
    }

    fn createHTML(self: *const TrustedTypePolicy, input: []const u8, args: js.Variadic(js.Value), exec: *const Execution) !*TrustedHTML {
        // -Dapi_trace: the whole markup, to rebuild a layout test outside the page.
        if (comptime lp.build_config.api_trace) std.debug.print("API-HTML {f}\n", .{std.json.fmt(input, .{})});
        const value = try self.run(.html, self._create_html, input, args.values, exec);
        return exec._factory.create(TrustedHTML{ ._value = value });
    }

    fn createScript(self: *const TrustedTypePolicy, input: []const u8, args: js.Variadic(js.Value), exec: *const Execution) !*TrustedScript {
        const value = try self.run(.script, self._create_script, input, args.values, exec);
        return exec._factory.create(TrustedScript{ ._value = value });
    }

    fn createScriptURL(self: *const TrustedTypePolicy, input: []const u8, args: js.Variadic(js.Value), exec: *const Execution) !*TrustedScriptURL {
        const value = try self.run(.script_url, self._create_script_url, input, args.values, exec);
        return exec._factory.create(TrustedScriptURL{ ._value = value });
    }

    // Calls the policy's callback with the input and any extra arguments; a
    // null or undefined result is the empty string.
    fn run(self: *const TrustedTypePolicy, comptime kind: Kind, callback: ?js.Function.Global, input: []const u8, extra: []const js.Value, exec: *const Execution) ![]const u8 {
        const global = callback orelse {
            return exec.js.fail(error.TypeError, "Policy {s}'s TrustedTypePolicyOptions did not specify a '{s}' member.", .{ self._name, comptime kind.member() });
        };
        const local = exec.js.local.?;
        const args = try exec.call_arena.alloc(js.Value, extra.len + 1);
        args[0] = .{ .local = local, .handle = (try local.newString(input)).toValue().handle };
        @memcpy(args[1..], extra);

        const result = try global.local(local).callRethrow(js.Value, args);
        if (result.isNullOrUndefined()) {
            return "";
        }
        return exec.page_arena.dupe(u8, try result.toStringSlice());
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(TrustedTypePolicy);

        pub const Meta = struct {
            pub const name = "TrustedTypePolicy";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const name = bridge.accessor(TrustedTypePolicy.getName, null, .{});
        pub const createHTML = bridge.function(TrustedTypePolicy.createHTML, .{});
        pub const createScript = bridge.function(TrustedTypePolicy.createScript, .{});
        pub const createScriptURL = bridge.function(TrustedTypePolicy.createScriptURL, .{});
    };
};

pub const TrustedTypePolicyFactory = struct {
    _default_policy: ?*TrustedTypePolicy = null,
    _empty_html: ?*TrustedHTML = null,
    _empty_script: ?*TrustedScript = null,

    fn getEmptyHTML(self: *TrustedTypePolicyFactory, exec: *const Execution) !*TrustedHTML {
        if (self._empty_html == null) {
            self._empty_html = try exec._factory.create(TrustedHTML{ ._value = "" });
        }
        return self._empty_html.?;
    }

    fn getEmptyScript(self: *TrustedTypePolicyFactory, exec: *const Execution) !*TrustedScript {
        if (self._empty_script == null) {
            self._empty_script = try exec._factory.create(TrustedScript{ ._value = "" });
        }
        return self._empty_script.?;
    }

    fn getDefaultPolicy(self: *const TrustedTypePolicyFactory) ?*TrustedTypePolicy {
        return self._default_policy;
    }

    // Without a CSP trusted-types directive any name is allowed, repeats
    // included, except a second "default".
    fn createPolicy(self: *TrustedTypePolicyFactory, policy_name: []const u8, options: ?js.Value, exec: *const Execution) !*TrustedTypePolicy {
        const is_default = std.mem.eql(u8, policy_name, "default");
        if (is_default and self._default_policy != null) {
            return exec.js.fail(error.TypeError, "Policy with name \"default\" already exists.", .{});
        }

        var policy: TrustedTypePolicy = .{ ._name = try exec.page_arena.dupe(u8, policy_name) };
        if (options) |value| {
            if (!value.isNullOrUndefined()) {
                if (!value.isObject()) {
                    return exec.js.fail(error.TypeError, "The provided value is not of type 'TrustedTypePolicyOptions'.", .{});
                }
                const obj = value.toObject();
                // Dictionary members are read in lexicographic order.
                policy._create_html = try readCallback(obj, "createHTML", exec);
                policy._create_script = try readCallback(obj, "createScript", exec);
                policy._create_script_url = try readCallback(obj, "createScriptURL", exec);
            }
        }

        const created = try exec._factory.create(policy);
        if (is_default) {
            self._default_policy = created;
        }
        return created;
    }

    fn readCallback(obj: js.Object, comptime member: []const u8, exec: *const Execution) !?js.Function.Global {
        const value = try obj.get(member);
        if (value.isUndefined()) {
            return null;
        }
        if (!value.isFunction()) {
            return exec.js.fail(error.TypeError, "Failed to execute 'createPolicy' on 'TrustedTypePolicyFactory': Failed to read the '" ++ member ++ "' property from 'TrustedTypePolicyOptions': The given value is not a function.", .{});
        }
        return try (try value.toZig(js.Function)).persist();
    }

    fn isHTML(_: *const TrustedTypePolicyFactory, value: js.Value) bool {
        return isA(*TrustedHTML, value);
    }

    fn isScript(_: *const TrustedTypePolicyFactory, value: js.Value) bool {
        return isA(*TrustedScript, value);
    }

    fn isScriptURL(_: *const TrustedTypePolicyFactory, value: js.Value) bool {
        return isA(*TrustedScriptURL, value);
    }

    fn isA(comptime T: type, value: js.Value) bool {
        if (!value.isObject()) {
            return false;
        }
        _ = value.toZig(T) catch return false;
        return true;
    }

    fn getAttributeType(_: *const TrustedTypePolicyFactory, tag_name: []const u8, attribute: []const u8, element_ns: ?[]const u8, attribute_ns: ?[]const u8, exec: *const Execution) !?[]const u8 {
        const kind = attributeKind(
            try lowered(exec, tag_name),
            try lowered(exec, attribute),
            namespaceOrHtml(element_ns),
            attribute_ns orelse "",
        ) orelse return null;
        return kind.interfaceName();
    }

    fn getPropertyType(_: *const TrustedTypePolicyFactory, tag_name: []const u8, property: []const u8, element_ns: ?[]const u8, exec: *const Execution) !?[]const u8 {
        const kind = propertyKind(try lowered(exec, tag_name), property, namespaceOrHtml(element_ns)) orelse return null;
        return kind.interfaceName();
    }

    // The table for HTML elements; other namespaces have none.
    fn getTypeMapping(_: *const TrustedTypePolicyFactory, namespace: ?[]const u8, exec: *const Execution) !?js.Object {
        if (!std.mem.eql(u8, namespaceOrHtml(namespace), html_ns)) {
            return null;
        }
        const local = exec.js.local.?;
        const mapping = local.newObject();
        try setEntry(local, mapping, "embed", &.{.{ "src", .script_url }}, &.{.{ "src", .script_url }});
        try setEntry(local, mapping, "iframe", &.{.{ "srcdoc", .html }}, &.{.{ "srcdoc", .html }});
        try setEntry(local, mapping, "object", &.{ .{ "codebase", .script_url }, .{ "data", .script_url } }, &.{ .{ "codeBase", .script_url }, .{ "data", .script_url } });
        try setEntry(local, mapping, "script", &.{ .{ "src", .script_url }, .{ "href", .script_url } }, &.{
            .{ "innerText", .script },
            .{ "src", .script_url },
            .{ "text", .script },
            .{ "textContent", .script },
            .{ "href", .script_url },
        });

        const any = local.newObject();
        const handlers = local.newObject();
        for (event_handlers) |handler| {
            _ = try handlers.set(handler, Kind.script.interfaceName(), .{});
        }
        _ = try any.set("attributes", handlers, .{});
        const properties = local.newObject();
        _ = try properties.set("innerHTML", Kind.html.interfaceName(), .{});
        _ = try properties.set("outerHTML", Kind.html.interfaceName(), .{});
        _ = try any.set("properties", properties, .{});
        _ = try mapping.set("*", any, .{});
        return mapping;
    }

    const Entry = struct { []const u8, Kind };

    fn setEntry(local: *const js.Local, mapping: js.Object, comptime tag: []const u8, attributes: []const Entry, properties: []const Entry) !void {
        const entry = local.newObject();
        const attrs = local.newObject();
        for (attributes) |a| {
            _ = try attrs.set(a[0], a[1].interfaceName(), .{});
        }
        const props = local.newObject();
        for (properties) |p| {
            _ = try props.set(p[0], p[1].interfaceName(), .{});
        }
        _ = try entry.set("attributes", attrs, .{});
        _ = try entry.set("properties", props, .{});
        _ = try mapping.set(tag, entry, .{});
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(TrustedTypePolicyFactory);

        pub const Meta = struct {
            pub const name = "TrustedTypePolicyFactory";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const emptyHTML = bridge.accessor(TrustedTypePolicyFactory.getEmptyHTML, null, .{});
        pub const emptyScript = bridge.accessor(TrustedTypePolicyFactory.getEmptyScript, null, .{});
        pub const defaultPolicy = bridge.accessor(TrustedTypePolicyFactory.getDefaultPolicy, null, .{});
        pub const createPolicy = bridge.function(TrustedTypePolicyFactory.createPolicy, .{});
        pub const getAttributeType = bridge.function(TrustedTypePolicyFactory.getAttributeType, .{});
        pub const getPropertyType = bridge.function(TrustedTypePolicyFactory.getPropertyType, .{});
        pub const getTypeMapping = bridge.function(TrustedTypePolicyFactory.getTypeMapping, .{});
        pub const isHTML = bridge.function(TrustedTypePolicyFactory.isHTML, .{});
        pub const isScript = bridge.function(TrustedTypePolicyFactory.isScript, .{});
        pub const isScriptURL = bridge.function(TrustedTypePolicyFactory.isScriptURL, .{});
    };
};

fn namespaceOrHtml(namespace: ?[]const u8) []const u8 {
    const ns = namespace orelse return html_ns;
    return if (ns.len == 0) html_ns else ns;
}

fn lowered(exec: *const Execution, value: []const u8) ![]const u8 {
    return std.ascii.allocLowerString(exec.call_arena, value);
}

fn isEventHandler(attribute: []const u8) bool {
    return event_handler_set.has(attribute);
}

// Event handlers are script on any element; the rest only on the elements of
// one namespace.
fn attributeKind(tag: []const u8, attribute: []const u8, element_ns: []const u8, attribute_ns: []const u8) ?Kind {
    if (attribute_ns.len != 0) {
        if (std.mem.eql(u8, element_ns, svg_ns) and std.mem.eql(u8, attribute_ns, xlink_ns) and std.mem.eql(u8, tag, "script") and std.mem.eql(u8, attribute, "href")) {
            return .script_url;
        }
        return null;
    }
    if (isEventHandler(attribute)) {
        return .script;
    }
    if (std.mem.eql(u8, element_ns, svg_ns)) {
        if (std.mem.eql(u8, tag, "script") and std.mem.eql(u8, attribute, "href")) {
            return .script_url;
        }
        return null;
    }
    if (!std.mem.eql(u8, element_ns, html_ns)) {
        return null;
    }
    const html_attributes = std.StaticStringMap(Kind).initComptime(.{
        .{ "iframe srcdoc", .html },
        .{ "script src", .script_url },
        .{ "embed src", .script_url },
        .{ "object data", .script_url },
        .{ "object codebase", .script_url },
    });
    return lookupPair(html_attributes, tag, attribute);
}

fn propertyKind(tag: []const u8, property: []const u8, element_ns: []const u8) ?Kind {
    if (std.mem.eql(u8, property, "innerHTML") or std.mem.eql(u8, property, "outerHTML")) {
        return .html;
    }
    if (std.mem.eql(u8, element_ns, svg_ns)) {
        if (std.mem.eql(u8, tag, "script") and std.mem.eql(u8, property, "href")) {
            return .script_url;
        }
        return null;
    }
    if (!std.mem.eql(u8, element_ns, html_ns)) {
        return null;
    }
    const html_properties = std.StaticStringMap(Kind).initComptime(.{
        .{ "iframe srcdoc", .html },
        .{ "script innerText", .script },
        .{ "script text", .script },
        .{ "script textContent", .script },
        .{ "script src", .script_url },
        .{ "embed src", .script_url },
        .{ "object codeBase", .script_url },
        .{ "object data", .script_url },
    });
    return lookupPair(html_properties, tag, property);
}

fn lookupPair(map: anytype, tag: []const u8, name: []const u8) ?Kind {
    var buf: [64]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{s} {s}", .{ tag, name }) catch return null;
    return map.get(key);
}

const event_handler_set = blk: {
    @setEvalBranchQuota(100_000);
    var entries: [event_handlers.len]struct { []const u8 } = undefined;
    for (event_handlers, 0..) |handler, i| {
        entries[i] = .{handler};
    }
    break :blk std.StaticStringMap(void).initComptime(entries);
};

// The event handler content attributes Chrome maps to TrustedScript (its
// getTypeMapping()["*"].attributes, in its order).
const event_handlers = [_][]const u8{
    "onabort",                       "onabortpayment",                 "onactivate",                         "onactive",                    "onaddsourcebuffer",            "onaddstream",
    "onaddtrack",                    "onadvertisementreceived",        "onafterprint",                       "onanimationcancel",           "onanimationend",               "onanimationiteration",
    "onanimationstart",              "onappinstalled",                 "onaudioend",                         "onaudioprocess",              "onaudiostart",                 "onautofill",
    "onauxclick",                    "onbackgroundfetchabort",         "onbackgroundfetchclick",             "onbackgroundfetchfail",       "onbackgroundfetchsuccess",     "onbeforecopy",
    "onbeforecreatepolicy",          "onbeforecut",                    "onbeforefilter",                     "onbeforeinput",               "onbeforeinstallprompt",        "onbeforematch",
    "onbeforepaste",                 "onbeforeprint",                  "onbeforetoggle",                     "onbeforeunload",              "onbeforexrselect",             "onbegin",
    "onbeginevent",                  "onbitrateinfochange",            "onblocked",                          "onblur",                      "onboundary",                   "onbufferedamountlow",
    "oncancel",                      "oncanmakepayment",               "oncanplay",                          "oncanplaythrough",            "oncapturedmousechange",        "oncapturehandlechange",
    "onchange",                      "oncharacterboundsupdate",        "oncharacteristicvaluechanged",       "onchargingchange",            "onchargingtimechange",         "onclick",
    "onclipboardchange",             "onclose",                        "onclosing",                          "oncommand",                   "oncomplete",                   "oncompositionend",
    "oncompositionstart",            "oncompositionupdate",            "onconfigurationchange",              "onconnect",                   "onconnecting",                 "onconnectionavailable",
    "onconnectionstatechange",       "oncontentdelete",                "oncontentvisibilityautostatechange", "oncontextlost",               "oncontextmenu",                "oncontextoverflow",
    "oncontextrestored",             "oncontrollerchange",             "oncookiechange",                     "oncopy",                      "oncuechange",                  "oncurrententrychange",
    "oncurrentscreenchange",         "oncut",                          "ondataavailable",                    "ondatachannel",               "ondblclick",                   "ondequeue",
    "ondevicechange",                "ondevicemotion",                 "ondeviceorientation",                "ondeviceorientationabsolute", "ondischargingtimechange",      "ondisconnect",
    "ondispose",                     "ondomactivate",                  "ondomcontentloaded",                 "ondomfocusin",                "ondomfocusout",                "ondownloadprogress",
    "ondrag",                        "ondragend",                      "ondragenter",                        "ondragleave",                 "ondragover",                   "ondragstart",
    "ondrop",                        "ondurationchange",               "onelementgeometryupdate",            "onemptied",                   "onencrypted",                  "onend",
    "onended",                       "onendevent",                     "onenter",                            "onenterpictureinpicture",     "onerror",                      "onexit",
    "onfetch",                       "onfinish",                       "onfocus",                            "onfocusin",                   "onfocusout",                   "onformdata",
    "onframeratechange",             "onfreeze",                       "onfullscreenchange",                 "onfullscreenerror",           "ongamepadconnected",           "ongamepaddisconnected",
    "ongamepadrawinputchanged",      "ongatheringstatechange",         "ongattserverdisconnected",           "ongeometrychange",            "ongestureflingstart",          "ongesturelongpress",
    "ongestureshowpress",            "ongesturetap",                   "ongesturetapdown",                   "ongesturetapunconfirmed",     "ongotpointercapture",          "onhashchange",
    "onhdrheadroomchange",           "onicecandidate",                 "onicecandidateerror",                "oniceconnectionstatechange",  "onicegatheringstatechange",    "oninactive",
    "oninput",                       "oninputreport",                  "oninputsourceschange",               "oninstall",                   "oninstallresult",              "oninterest",
    "oninterfacerequest",            "oninvalid",                      "onjobstatechange",                   "onkeydown",                   "onkeyframerequest",            "onkeypress",
    "onkeystatuseschange",           "onkeyup",                        "onlanguagechange",                   "onleavepictureinpicture",     "onlevelchange",                "onload",
    "onloadeddata",                  "onloadedmetadata",               "onloadend",                          "onloading",                   "onloadingdone",                "onloadingerror",
    "onloadstart",                   "onlocation",                     "onloseinterest",                     "onlostpointercapture",        "onmanagedconfigurationchange", "onmark",
    "onmessage",                     "onmessageerror",                 "onmidimessage",                      "onmousedown",                 "onmouseenter",                 "onmouseleave",
    "onmousemove",                   "onmouseout",                     "onmouseover",                        "onmouseup",                   "onmousewheel",                 "onmove",
    "onmute",                        "onnavigate",                     "onnavigateerror",                    "onnavigatesuccess",           "onnegotiationneeded",          "onnomatch",
    "onnotificationclick",           "onnotificationclose",            "onoffline",                          "ononline",                    "onopen",                       "onorientationchange",
    "onoverscrollcancel",            "onoverscrollchanging",           "onoverscrollend",                    "onoverscrollstart",           "onpagehide",                   "onpagereveal",
    "onpageshow",                    "onpageswap",                     "onpaint",                            "onpaste",                     "onpause",                      "onpayerdetailchange",
    "onpaymentmethodchange",         "onpaymentrequest",               "onperiodicsync",                     "onplay",                      "onplaying",                    "onpointercancel",
    "onpointerdown",                 "onpointerenter",                 "onpointerleave",                     "onpointerlockchange",         "onpointerlockerror",           "onpointermove",
    "onpointerout",                  "onpointerover",                  "onpointerrawupdate",                 "onpointerup",                 "onpopoverhide",                "onpopovershow",
    "onpopstate",                    "onprerenderingchange",           "onprioritychange",                   "onprocessorerror",            "onprogress",                   "onpromptaction",
    "onpromptdismiss",               "onpush",                         "onpushsubscriptionchange",           "onquotaoverflow",             "onratechange",                 "onreading",
    "onreadingerror",                "onreadystatechange",             "onredraw",                           "onreflectionchange",          "onrejectionhandled",           "onrelease",
    "onremove",                      "onremovesourcebuffer",           "onremovestream",                     "onremovetrack",               "onrepeat",                     "onrepeatevent",
    "onreset",                       "onresize",                       "onresourcetimingbufferfull",         "onresult",                    "onresume",                     "onrtcsenderencodedsource",
    "onrtctransform",                "onsamplebufferfull",             "onscreenschange",                    "onscroll",                    "onscrollend",                  "onscrollsnapchange",
    "onscrollsnapchanging",          "onsearch",                       "onsecuritypolicyviolation",          "onseeked",                    "onseeking",                    "onselect",
    "onselectedcandidatepairchange", "onselectend",                    "onselectionchange",                  "onselectstart",               "onshippingaddresschange",      "onshippingoptionchange",
    "onshow",                        "onsignalingstatechange",         "onsinkchange",                       "onslotchange",                "onsoundend",                   "onsoundstart",
    "onsourceclose",                 "onsourceended",                  "onsourceopen",                       "onspeechend",                 "onspeechstart",                "onsqueeze",
    "onsqueezeend",                  "onsqueezestart",                 "onstalled",                          "onstart",                     "onstatechange",                "onstop",
    "onstorage",                     "onstream",                       "onsubmit",                           "onsuccess",                   "onsuspend",                    "onsync",
    "onterminate",                   "ontextformatupdate",             "ontextinput",                        "ontextupdate",                "ontimeout",                    "ontimeupdate",
    "ontimezonechange",              "ontoggle",                       "ontonechange",                       "ontoolactivated",             "ontoolcancel",                 "ontoolchange",
    "ontouchcancel",                 "ontouchend",                     "ontouchmove",                        "ontouchstart",                "ontrack",                      "ontransitioncancel",
    "ontransitionend",               "ontransitionrun",                "ontransitionstart",                  "ontypechange",                "onuareplaceend",               "onuareplacestart",
    "onunbounded",                   "onuncapturederror",              "onunhandledrejection",               "onunload",                    "onunmute",                     "onupdate",
    "onupdateend",                   "onupdatefound",                  "onupdatestart",                      "onupgradeneeded",             "onvalidationstatuschange",     "onversionchange",
    "onvisibilitychange",            "onvisibilitymaskchange",         "onvoiceschanged",                    "onvolumechange",              "onwaiting",                    "onwaitingforkey",
    "onwebglcontextcreationerror",   "onwebglcontextlost",             "onwebglcontextrestored",             "onwebkitanimationend",        "onwebkitanimationiteration",   "onwebkitanimationstart",
    "onwebkitbeforetextinserted",    "onwebkiteditablecontentchanged", "onwebkitfullscreenchange",           "onwebkitfullscreenerror",     "onwebkitspeechchange",         "onwebkittransitionend",
    "onwebkitvisibilitychange",      "onwheel",                        "onwritablechange",                   "onwrite",                     "onwriteend",                   "onwritestart",
    "onzoomlevelchange",
};

const testing = @import("../../testing.zig");
test "WebApi: TrustedTypes" {
    if (!exposed()) return error.SkipZigTest;
    try testing.htmlRunner("trusted_types.html", .{});
}

test "WebApi: TrustedTypes hidden" {
    if (exposed()) return error.SkipZigTest;
    try testing.htmlRunner("trusted_types_hidden.html", .{});
}
