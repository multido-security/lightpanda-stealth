#!/usr/bin/env python3
# Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as
# published by the Free Software Foundation, either version 3 of the
# License, or (at your option) any later version.
"""Generates src/browser/webapi/generated_interfaces.zig from a capture of
Chrome's window globals: every interface Chrome exposes on window that no
hand-written file under src/browser/webapi defines, with Chrome's parent
chain, prototype members (in order, with their kind, setter and length),
constants, statics and toStringTag. No instance of most of them can exist, so
their members are V8 no-op callbacks behind the receiver check. The Event
subclasses in EVENTS are the exception: their constructors read the init
dictionary as Chrome does, and their getters return what it held.

It also writes the order of Chrome's window properties, which Snapshot.zig
and Context.zig use to lay out the global object the same way.

Usage: build_tools/gen_interfaces.py [--capture IFSHAPE_JSON]
With --capture, build_tools/chrome_globals.json is refreshed from a capture
of the ifshape probe (one entry per own property of window, in Chrome's
order). Without it, the checked-in build_tools/chrome_globals.json is used.
"""

import json
import os
import re
import subprocess
import sys

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
WEBAPI = os.path.join(ROOT, "src", "browser", "webapi")
OUT = os.path.join(WEBAPI, "generated_interfaces.zig")
DATA = os.path.join(ROOT, "build_tools", "chrome_globals.json")

EVENT_ZIG = os.path.join(WEBAPI, "Event.zig")

# Generated files that must not count as hand-written definitions.
GENERATED = {OUT}

# Interfaces left out: implemented elsewhere, or by another change.
SKIP = {"InputDeviceCapabilities"}

# Hand-written interfaces whose Meta.name the source scan can't read: they're
# built by a type function or take their name from a parameter.
DEFINED_ELSEWHERE = {
    # canvas/webgl/objects.zig
    "WebGLBuffer", "WebGLFramebuffer", "WebGLProgram", "WebGLRenderbuffer", "WebGLShader",
    "WebGLTexture", "WebGLUniformLocation", "WebGLVertexArrayObject",
    # TrustedTypes.zig
    "TrustedHTML", "TrustedScript", "TrustedScriptURL",
    # webcodecs/encoded_chunk.zig
    "EncodedAudioChunk", "EncodedVideoChunk",
    # css/TypedOM.zig
    "CSSMathSum", "CSSMathProduct", "CSSMathNegate", "CSSMathMin", "CSSMathMax", "CSSMathInvert",
    # NavigatorFeatures.zig
    "HID", "Serial", "USB",
}

# V8's own globals that Chrome lists before Blink's, and the ones V8 adds to
# every new context after the snapshot (after which Blink installs the rest).
FIRST_BLINK_GLOBAL = "console"
V8_CONTEXT_GLOBALS = ["Temporal", "WebAssembly"]

# Web IDL namespaces of constants only, which the capture doesn't describe:
# WebGPU's flags, as Chrome has them.
CONSTANT_NAMESPACES = {
    "GPUBufferUsage": [("MAP_READ", 1), ("MAP_WRITE", 2), ("COPY_SRC", 4), ("COPY_DST", 8), ("INDEX", 16),
                       ("VERTEX", 32), ("UNIFORM", 64), ("STORAGE", 128), ("INDIRECT", 256), ("QUERY_RESOLVE", 512)],
    "GPUColorWrite": [("RED", 1), ("GREEN", 2), ("BLUE", 4), ("ALPHA", 8), ("ALL", 15)],
    "GPUMapMode": [("READ", 1), ("WRITE", 2)],
    "GPUShaderStage": [("VERTEX", 1), ("FRAGMENT", 2), ("COMPUTE", 4)],
    "GPUTextureUsage": [("COPY_SRC", 1), ("COPY_DST", 2), ("TEXTURE_BINDING", 4), ("STORAGE_BINDING", 8),
                        ("RENDER_ATTACHMENT", 16), ("TRANSIENT_ATTACHMENT", 32)],
}

NAN = float("nan")

# The Event subclasses page script can construct, with the members of their
# init dictionaries in the order Chrome reads them: a parent dictionary's
# members first, then each dictionary's own in lexicographic order. A member is
# (name, IDL type) or (name, IDL type, default); one without a default is
# required, nullable (null by default) or a sequence (empty by default). None
# marks a constructor that takes only the event type. A list ends at the first
# required member that nothing here can supply, since Chrome throws there for
# want of an instance and so does Lightpanda. Recorded from Chrome 155.
EVENTS = {
    "AnimationEvent": [
        ("animation", "Animation?"),
        ("animationName", "DOMString", ""),
        ("elapsedTime", "double", 0),
        ("pseudoElement", "DOMString", ""),
    ],
    "AudioProcessingEvent": [
        ("inputBuffer", "required AudioBuffer"),
        ("outputBuffer", "required AudioBuffer"),
        ("playbackTime", "required double"),
    ],
    "BeforeInstallPromptEvent": [
        ("platforms", "sequence<DOMString>"),
    ],
    "BlobEvent": [
        ("data", "required Blob"),
        ("timecode", "double", NAN),
    ],
    "CharacterBoundsUpdateEvent": [
        ("rangeEnd", "unsigned long", 0),
        ("rangeStart", "unsigned long", 0),
    ],
    "ClipboardEvent": [
        ("clipboardData", "DataTransfer?"),
    ],
    "CommandEvent": [
        ("command", "DOMString", ""),
        ("source", "Element?"),
    ],
    "ContentVisibilityAutoStateChangeEvent": [
        ("skipped", "boolean", False),
    ],
    "DocumentPictureInPictureEvent": [
        ("window", "required Window"),
    ],
    "FontFaceSetLoadEvent": [
        ("fontfaces", "sequence<FontFace>"),
    ],
    "GPUUncapturedErrorEvent": [
        ("error", "required GPUError"),
    ],
    "HIDConnectionEvent": [
        ("device", "required HIDDevice"),
    ],
    "InterestEvent": [
        ("source", "Element?"),
    ],
    "MIDIConnectionEvent": [
        ("port", "MIDIPort?"),
    ],
    "MIDIMessageEvent": [
        ("data", "Uint8Array?"),
    ],
    "MediaEncryptedEvent": [
        ("initData", "ArrayBuffer?"),
        ("initDataType", "DOMString", ""),
    ],
    "MediaKeyMessageEvent": [
        ("message", "required ArrayBuffer"),
        ("messageType", "required MediaKeyMessageType"),
    ],
    "MediaStreamEvent": [
        ("stream", "MediaStream?"),
    ],
    "MediaStreamTrackEvent": [
        ("track", "required MediaStreamTrack"),
    ],
    "PageRevealEvent": [
        ("viewTransition", "ViewTransition?"),
    ],
    "PageSwapEvent": [
        ("activation", "NavigationActivation?"),
        ("viewTransition", "ViewTransition?"),
    ],
    "PictureInPictureEvent": [
        ("pictureInPictureWindow", "required PictureInPictureWindow"),
    ],
    "PresentationConnectionAvailableEvent": [
        ("connection", "required PresentationConnection"),
    ],
    "PresentationConnectionCloseEvent": [
        ("message", "DOMString", ""),
        ("reason", "required PresentationConnectionCloseReason"),
    ],
    "RTCDTMFToneChangeEvent": [
        ("tone", "DOMString", ""),
    ],
    "RTCDataChannelEvent": [
        ("channel", "required RTCDataChannel"),
    ],
    "RTCErrorEvent": [
        ("error", "required RTCError"),
    ],
    "RTCPeerConnectionIceErrorEvent": [
        ("address", "DOMString?"),
        ("errorCode", "required unsigned short"),
        ("errorText", "DOMString", ""),
        ("hostCandidate", "DOMString", ""),
        ("port", "unsigned short?"),
        ("url", "DOMString", ""),
    ],
    "RTCTrackEvent": [
        ("receiver", "required RTCRtpReceiver"),
        ("streams", "sequence<MediaStream>"),
        ("track", "required MediaStreamTrack"),
    ],
    "SecurityPolicyViolationEvent": [
        ("blockedURI", "DOMString", ""),
        ("columnNumber", "long", 0),
        ("disposition", "SecurityPolicyViolationEventDisposition", "enforce"),
        ("documentURI", "DOMString", ""),
        ("effectiveDirective", "DOMString", ""),
        ("lineNumber", "long", 0),
        ("originalPolicy", "DOMString", ""),
        ("referrer", "DOMString", ""),
        ("sample", "DOMString", ""),
        ("sourceFile", "DOMString", ""),
        ("statusCode", "unsigned short", 0),
        ("violatedDirective", "DOMString", ""),
    ],
    "SensorErrorEvent": [
        ("error", "required DOMException"),
    ],
    "SpeechRecognitionErrorEvent": [
        ("error", "DOMString", ""),
        ("message", "DOMString", ""),
    ],
    "SpeechRecognitionEvent": [
        ("resultIndex", "unsigned long", 0),
        ("results", "SpeechRecognitionResultList?"),
    ],
    "SpeechSynthesisEvent": [
        ("charIndex", "unsigned long", 0),
        ("charLength", "unsigned long", 0),
        ("elapsedTime", "float", 0),
        ("name", "DOMString", ""),
        ("utterance", "required SpeechSynthesisUtterance"),
    ],
    "SpeechSynthesisErrorEvent": [
        ("error", "required SpeechSynthesisErrorCode"),
    ],
    "TextFormatUpdateEvent": [
        ("textFormats", "sequence<TextFormat>"),
    ],
    "TextUpdateEvent": [
        ("selectionEnd", "unsigned long", 0),
        ("selectionStart", "unsigned long", 0),
        ("text", "DOMString", ""),
        ("updateRangeEnd", "unsigned long", 0),
        ("updateRangeStart", "unsigned long", 0),
    ],
    "TrackEvent": [
        ("track", "(AudioTrack or TextTrack or VideoTrack)?"),
    ],
    "TransitionEvent": [
        ("animation", "Animation?"),
        ("elapsedTime", "double", 0),
        ("propertyName", "DOMString", ""),
        ("pseudoElement", "DOMString", ""),
    ],
    "USBConnectionEvent": [
        ("device", "required USBDevice"),
    ],
    "VirtualKeyboardGeometryChangeEvent": None,
    "WebGLContextEvent": [
        ("statusMessage", "DOMString", ""),
    ],
    "WindowControlsOverlayGeometryChangeEvent": [
        ("titlebarAreaRect", "required DOMRect"),
        ("visible", "required boolean"),
    ],
    "XRInputSourceEvent": [
        ("frame", "required XRFrame"),
    ],
    "XRInputSourcesChangeEvent": [
        ("added", "required sequence<XRInputSource>"),
        ("removed", "required sequence<XRInputSource>"),
        ("session", "required XRSession"),
    ],
    "XRLayerEvent": [
        ("layer", "required XRLayer"),
    ],
    "XRReferenceSpaceEvent": [
        ("referenceSpace", "required XRReferenceSpace"),
    ],
    "XRSessionEvent": [
        ("session", "required XRSession"),
    ],
    "XRVisibilityMaskChangeEvent": [
        ("eye", "required XREye"),
        ("index", "required unsigned long"),
        ("indices", "required Uint32Array"),
        ("session", "required XRSession"),
    ],
}

# The enumerations those dictionaries use.
ENUMS = {
    "MediaKeyMessageType": ["license-request", "license-renewal", "license-release", "individualization-request"],
    "PresentationConnectionCloseReason": ["error", "closed", "wentaway"],
    "SecurityPolicyViolationEventDisposition": ["enforce", "report"],
    "SpeechSynthesisErrorCode": ["canceled", "interrupted", "audio-busy", "audio-hardware", "network",
                                 "synthesis-unavailable", "synthesis-failed", "language-unavailable",
                                 "voice-unavailable", "text-too-long", "invalid-argument", "not-allowed"],
    "XREye": ["none", "left", "right"],
}

# Members of those events that don't return the dictionary member of their
# name: "null" and "false" are constant getters, ("rejected", name, message)
# returns a promise rejected with that DOMException, ("array", member) is a
# method returning a new array of a sequence member's items.
EVENT_MEMBERS = {
    "AnimationEvent": {"pseudoTarget": "null"},
    "BeforeInstallPromptEvent": {
        "userChoice": ("rejected", "InvalidStateError",
                       "Failed to read the 'userChoice' property from 'BeforeInstallPromptEvent': userChoice cannot be accessed on this event."),
        "prompt": ("rejected", "InvalidStateError",
                   "Failed to execute 'prompt' on 'BeforeInstallPromptEvent': The prompt() method cannot be called."),
    },
    "TextFormatUpdateEvent": {"getTextFormats": ("array", "textFormats")},
    "TransitionEvent": {"pseudoTarget": "null"},
    "WindowControlsOverlayGeometryChangeEvent": {"titlebarAreaRect": "null", "visible": "false"},
}

# Events whose bubbles, cancelable and composed Chrome fixes, whatever the
# dictionary said.
EVENT_FLAGS = {
    "GPUUncapturedErrorEvent": (False, True, False),
    "SecurityPolicyViolationEvent": (True, False, True),
    "SpeechSynthesisErrorEvent": (False, False, False),
    "SpeechSynthesisEvent": (False, False, False),
}

REALS = {"double": ".double", "float": ".float", "unrestricted double": ".unrestricted_double"}
INTEGERS = {"long": "i32", "unsigned long": "u32", "short": "i16", "unsigned short": "u16"}
BUFFERS = {"ArrayBuffer", "Uint8Array", "Uint32Array", "Float32Array"}

ZIG_KEYWORDS = {
    "addrspace", "align", "allowzero", "and", "anyframe", "anytype", "asm", "break", "callconv",
    "catch", "comptime", "const", "continue", "defer", "else", "enum", "errdefer", "error", "export",
    "extern", "fn", "for", "if", "inline", "linksection", "noalias", "noinline", "nosuspend", "opaque",
    "or", "orelse", "packed", "pub", "resume", "return", "struct", "suspend", "switch", "test",
    "threadlocal", "try", "union", "unreachable", "var", "volatile", "while", "type", "null",
    "undefined", "true", "false", "bool", "void", "anyerror", "noreturn", "isize", "usize",
}
# Decls the bindings treat specially.
RESERVED_DECLS = {"bridge", "Meta", "constructor", "callable", "Proto", "JsApi"}


def ident(name):
    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name) and name not in ZIG_KEYWORDS and not re.fullmatch(r"[iuf][0-9]+", name):
        return name
    return '@"' + name + '"'


def compact_member(name, d):
    k = d["k"]
    if k == "f":
        return [name, "f", d["len"]]
    if k == "v":
        return [name, "v", d.get("v")]
    return [name, k]


def refresh_data(capture_path):
    entries = json.load(open(capture_path))
    entries.sort(key=lambda e: e["idx"])
    order = [e["name"] for e in entries]
    interfaces = {}
    globals_ = {}
    for e in entries:
        if not e.get("iface"):
            globals_[e["name"]] = e.get("global")
            continue
        interfaces[e["name"]] = {
            "fnName": e["fnName"],
            "parent": e["parent"],
            "len": e["len"],
            "ctor": e["ctor"],
            "tag": e.get("tag"),
            "proto": [compact_member(n, d) for n, d in e["proto"]],
            "statics": [compact_member(n, d) for n, d in e["statics"]],
            "symbols": [s for s in e["protoSymbols"] if s != "Symbol(Symbol.toStringTag)"],
        }
    data = {"order": order, "globals": globals_, "interfaces": interfaces}
    with open(DATA, "w") as f:
        json.dump(data, f, indent=0, separators=(",", ":"))
        f.write("\n")
    return data


# Every interface a hand-written file defines: its Zig type, as an import
# expression relative to webapi/.
def scan_sources():
    found = {}
    aliases = set()
    for dirpath, _, files in os.walk(WEBAPI):
        for fn in files:
            if not fn.endswith(".zig"):
                continue
            path = os.path.join(dirpath, fn)
            if path in GENERATED:
                continue
            lines = open(path).read().split("\n")
            for i, line in enumerate(lines):
                m = re.match(r"\s*pub const (name|global_alias|constructor_alias) = \"([A-Za-z0-9_]+)\";", line)
                if not m:
                    continue
                if m.group(1) != "name":
                    aliases.add(m.group(2))
                    continue
                found.setdefault(m.group(2), type_expr(path, lines, i))
    return found, aliases


def type_expr(path, lines, i):
    rel = os.path.relpath(path, WEBAPI)
    j = i
    while j >= 0 and not re.match(r"\s*pub const JsApi = struct", lines[j]):
        j -= 1
    if j < 0:
        return None
    indent = len(lines[j]) - len(lines[j].lstrip())
    if indent == 0:
        return '@import("%s")' % rel
    k = j - 1
    while k >= 0:
        m = re.match(r"(\s*)(?:pub )?const ([A-Za-z0-9_]+) = struct", lines[k])
        if m and len(m.group(1)) == indent - 4:
            return '@import("%s").%s' % (rel, m.group(2))
        k -= 1
    return None


def required_args(entry):
    m = re.search(r"(\d+) arguments? required", entry["ctor"])
    return int(m.group(1)) if m else 0


def parse_member(m):
    idl = m[1]
    required = idl.startswith("required ")
    if required:
        idl = idl[len("required "):]
    nullable = idl.endswith("?")
    return {"name": m[0], "idl": idl.rstrip("?"), "required": required, "nullable": nullable,
            "default": m[2] if len(m) > 2 else None}


def snake(name):
    s = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1_\2", name)
    s = re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", s)
    return s.lower()


def zig_number(v):
    if isinstance(v, float) and v != v:
        return "std.math.nan(f64)"
    return repr(v) if isinstance(v, float) else str(v or 0)


# An event's field for a dictionary member, and the InitDictionary call that
# reads it. type_of gives an interface's Zig type, or None when no instance
# of it can exist here.
def member_zig(m, type_of):
    n, idl, d = m["name"], m["idl"], m["default"]
    flags = [f for f, on in ((".required = true", m["required"]), (".nullable = true", m["nullable"])) if on]
    f = ".{ " + ", ".join(flags) + " }" if flags else ".{}"
    if idl == "DOMString":
        if m["nullable"]:
            return "?[]const u8 = null", 'dict.nullableString("%s", %s)' % (n, f)
        lit = json.dumps(d or "")
        return "[]const u8 = %s" % lit, 'dict.string("%s", %s, %s)' % (n, lit, f)
    if idl == "boolean":
        lit = "true" if d else "false"
        return "bool = %s" % lit, 'dict.boolean("%s", %s, %s)' % (n, lit, f)
    if idl in REALS:
        lit = zig_number(d)
        return "f64 = %s" % lit, 'dict.real("%s", %s, %s, %s)' % (n, lit, REALS[idl], f)
    if idl in INTEGERS:
        t = INTEGERS[idl]
        if m["nullable"]:
            return "?%s = null" % t, 'dict.nullableInteger(%s, "%s", %s)' % (t, n, f)
        lit = zig_number(d)
        return "%s = %s" % (t, lit), 'dict.integer(%s, "%s", %s, %s)' % (t, n, lit, f)
    if idl in ENUMS:
        lit = json.dumps(d or "")
        values = ", ".join(json.dumps(v) for v in ENUMS[idl])
        return "[]const u8 = %s" % lit, 'dict.enumeration("%s", %s, &.{ %s }, "%s", %s)' % (n, lit, values, idl, f)
    held = "?js.Value.Global = null"
    if idl in BUFFERS:
        return held, 'dict.buffer("%s", "%s", %s)' % (n, idl, f)
    if idl.startswith("sequence<"):
        elem = idl[len("sequence<"):-1]
        if elem == "DOMString":
            return held, 'dict.stringSequence("%s", %s)' % (n, f)
        return held, 'dict.interfaceSequence("%s", %s, "%s", %s)' % (n, type_of(elem) or "null", elem, f)
    if idl.startswith("("):
        types = [t for t in (type_of(x) for x in idl[1:-1].split(" or ")) if t]
        return held, 'dict.oneOf("%s", &.{%s}, "%s", %s)' % (n, " " + ", ".join(types) + " " if types else "", idl, f)
    return held, 'dict.interface("%s", %s, "%s", %s)' % (n, type_of(idl) or "null", idl, f)


# Whether every required member can be supplied: one that takes an
# interface no instance of which exists here can't.
def constructible(members, type_of):
    for m in members:
        idl = m["idl"]
        if not m["required"] or idl in ENUMS or idl in REALS or idl in INTEGERS or idl in BUFFERS:
            continue
        if idl in ("DOMString", "boolean") or idl.startswith("sequence<"):
            continue
        if type_of(idl) is None:
            return False
    return True


def emit_event_code(out, name, ev):
    if ev["children"]:
        out.append("")
        out.append("    pub const Type = union(enum) {")
        out.append("        generic,")
        for c in ev["children"]:
            out.append("        %s: *%s," % (snake(c), c))
        out.append("    };")
    out.append("")
    if ev["type_only"]:
        out.append("    pub fn init(typ: []const u8, exec: *js.Execution) !*%s {" % name)
        out.append("        var dict: InitDictionary = .empty(exec);")
        out.append("        return dict.create(%s, typ);" % name)
        out.append("    }")
        return
    out.append("    pub fn init(typ: []const u8, init_value: %s, exec: *js.Execution) !*%s {" % (
        "js.Value" if ev["required"] else "?js.Value", name))
    out.append('        var dict: InitDictionary = try .open(exec, init_value, "%sInit", %s);' % (
        name, "true" if ev["required"] else "false"))
    out.append("        const event = try dict.create(%s, typ);" % name)
    out.append("        errdefer dict.destroy(event);")
    own_dict = name + "Init"
    for dict_name, target, members in ev["groups"]:
        if dict_name != own_dict:
            out.append('        dict.name = "%s";' % dict_name)
        elif len(ev["groups"]) > 1:
            out.append('        dict.name = "%s";' % own_dict)
        for m, reader in members:
            out.append("        %s._%s = try %s;" % (target, m["name"], reader))
    if name in EVENT_FLAGS:
        flags = ", ".join(".%s = %s" % (f, "true" if on else "false")
                          for f, on in zip(("bubbles", "cancelable", "composed"), EVENT_FLAGS[name]))
        out.append("        InitDictionary.setFlags(event, .{ %s });" % flags)
    out.append("        return event;")
    out.append("    }")
    if ev["holds_values"]:
        out.append("")
        out.append("    pub fn deinit(self: *%s, _: *Page) void {" % name)
        out.append("        InitDictionary.release(self);")
        out.append("    }")


# The real binding of an event's prototype member, or None to keep the stub.
def event_member(name, ev, mname, kind):
    override = EVENT_MEMBERS.get(name, {}).get(mname)
    if kind == "g":
        if override == "null":
            return "bridge.accessor(InitDictionary.Constant(%s, @as(?bool, null)).get, null, .{})" % name
        if override == "false":
            return "bridge.accessor(InitDictionary.Constant(%s, false).get, null, .{})" % name
        if isinstance(override, tuple) and override[0] == "rejected":
            return "bridge.accessor(InitDictionary.Rejected(%s, %s, %s).call, null, .{})" % (
                name, json.dumps(override[1]), json.dumps(override[2]))
        m = ev["own"].get(mname)
        if m is None:
            print("warning: %s.%s: no dictionary member, left a stub" % (name, mname), file=sys.stderr)
            return None
        getter = "frozenArray" if m["idl"].startswith("sequence<") else "get"
        return 'bridge.accessor(InitDictionary.Field(%s, "_%s").%s, null, .{})' % (name, mname, getter)
    if kind == "f" and override:
        if override[0] == "rejected":
            return "bridge.function(InitDictionary.Rejected(%s, %s, %s).call, .{})" % (
                name, json.dumps(override[1]), json.dumps(override[2]))
        if override[0] == "array":
            return 'bridge.function(InitDictionary.Field(%s, "_%s").array, .{})' % (name, override[1])
    return None


def emit_interface(out, name, entry, zig_parent, alias, event=None):
    proto = [m for m in entry["proto"] if m[0] != "constructor"]
    names = [m[0] for m in entry["proto"]]
    constructor_after = None
    ci = names.index("constructor") if "constructor" in names else -1
    if 0 < ci < len(names) - 1:
        constructor_after = names[ci - 1]
    elif ci == 0 and len(names) > 1:
        constructor_after = ""

    out.append("pub const %s = struct {" % name)
    if zig_parent:
        out.append("    _proto: *%s," % zig_parent)
        if event:
            out.extend("    _%s: %s," % (m["name"], field) for m, field in event["fields"])
            if event["children"]:
                out.append("    _type: Type = .generic,")
        out.append("")
        out.append("    pub const Proto = %s;" % zig_parent)
    else:
        out.append("    _: u8 = 0,")
    if event:
        emit_event_code(out, name, event)
    out.append("")
    out.append("    pub const JsApi = struct {")
    out.append("        pub const bridge = js.Bridge(%s);" % name)
    out.append("")
    out.append("        pub const Meta = struct {")
    out.append('            pub const name = "%s";' % name)
    if alias:
        out.append('            pub const global_alias = "%s";' % alias)
    if entry["tag"] != name:
        out.append('            pub const class_string = "%s";' % entry["tag"])
    if constructor_after:
        out.append('            pub const constructor_after = "%s";' % constructor_after)
    out.append("            pub var class_id: bridge.ClassId = undefined;")
    out.append("        };")

    required = required_args(entry)
    if event:
        out.append("")
        out.append("        pub const constructor = bridge.constructor(%s.init, .{});" % name)
    elif required > 0:
        out.append("")
        out.append("        pub const constructor = bridge.stubConstructor(%d);" % required)

    decls = set()
    body = []
    for m in proto:
        mname, kind = m[0], m[1]
        decl = ident(mname)
        if mname in RESERVED_DECLS:
            raise SystemExit("%s.%s: reserved decl name" % (name, mname))
        decls.add(mname)
        real = event_member(name, event, mname, kind) if event and event["constructible"] else None
        if real:
            body.append("        pub const %s = %s;" % (decl, real))
        elif kind == "g":
            body.append("        pub const %s = bridge.stubAccessor(.{});" % decl)
        elif kind == "gs":
            body.append("        pub const %s = bridge.stubAccessor(.{ .setter = true });" % decl)
        elif kind == "f":
            body.append("        pub const %s = bridge.stubFunction(%d, .{});" % (decl, m[2]))
        elif kind == "v":
            body.append("        pub const %s = bridge.property(%s, .{ .template = true });" % (decl, zig_value(m[2])))
        else:
            raise SystemExit("%s.%s: unknown member kind %s" % (name, mname, kind))
    for m in entry["statics"]:
        mname, kind = m[0], m[1]
        if kind == "v":
            if mname not in decls:
                raise SystemExit("%s.%s: a constant only on the interface object" % (name, mname))
            continue
        decl_name = mname if mname not in decls else mname + "_static"
        decls.add(decl_name)
        js_name = "" if decl_name == mname else ', .js_name = "%s"' % mname
        if kind == "f":
            body.append("        pub const %s = bridge.stubFunction(%d, .{ .static = true%s });" % (ident(decl_name), m[2], js_name))
        elif kind == "g":
            if js_name:
                raise SystemExit("%s.%s: static accessor clashes with a prototype member" % (name, mname))
            body.append("        pub const %s = bridge.stubAccessor(.{ .static = true });" % ident(decl_name))
        else:
            raise SystemExit("%s.%s: unknown static kind %s" % (name, mname, kind))
    for s in entry["symbols"]:
        if s == "Symbol(Symbol.iterator)":
            body.append("        pub const symbol_iterator = bridge.stubIterator(.{});")
        elif s == "Symbol(Symbol.asyncIterator)":
            body.append("        pub const symbol_async_iterator = bridge.stubIterator(.{ .async = true });")
        else:
            raise SystemExit("%s: unknown symbol %s" % (name, s))
    if body:
        out.append("")
        out.extend(body)
    out.append("    };")
    out.append("};")
    out.append("")


def zig_value(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        return repr(v)
    if isinstance(v, str):
        return json.dumps(v)
    raise SystemExit("unsupported constant %r" % (v,))


def zig_string_list(out, decl, names, comment):
    out.extend("// " + c for c in comment)
    out.append("pub const %s = [_][]const u8{" % decl)
    for n in names:
        out.append('    "%s",' % n)
    out.append("};")
    out.append("")


def main():
    args = sys.argv[1:]
    if args[:1] == ["--capture"]:
        data = refresh_data(args[1])
    else:
        data = json.load(open(DATA))

    existing, existing_aliases = scan_sources()
    interfaces = data["interfaces"]

    # Interface names (not aliases) Chrome has that nothing hand-written defines.
    # V8's builtins come first; Blink's start at console.
    blink_order = data["order"][data["order"].index(FIRST_BLINK_GLOBAL):]
    wanted = []
    alias_of = {}
    for n in blink_order:
        e = interfaces.get(n)
        if e is None:
            continue
        if e["fnName"] != n:
            alias_of.setdefault(e["fnName"], n)
            continue
        if n in existing or n in existing_aliases or n in DEFINED_ELSEWHERE or n in SKIP:
            continue
        wanted.append(n)

    generated = set(wanted)
    parents = {}
    for n in wanted:
        p = interfaces[n]["parent"]
        if p is None:
            parents[n] = None
        elif p in generated:
            parents[n] = p
        elif p in existing and existing[p]:
            parents[n] = existing[p]
        else:
            raise SystemExit("%s: parent %s is neither hand-written nor generated" % (n, p))

    # Aliases of hand-written interfaces belong in their own Meta.
    for target, alias in alias_of.items():
        if target not in generated and alias not in existing_aliases:
            print("warning: %s needs Meta.global_alias = \"%s\"" % (target, alias), file=sys.stderr)

    order = data["order"]
    start = order.index(FIRST_BLINK_GLOBAL)
    v8_indexes = [order.index(n) for n in V8_CONTEXT_GLOBALS]
    head = [n for n in order[start:min(v8_indexes)] if n not in V8_CONTEXT_GLOBALS]
    tail = order[max(v8_indexes) + 1:]

    # Hand-written types, imported under their file's basename.
    imports = {}

    def import_alias(expr):
        m = re.fullmatch(r'@import\("([^"]+)"\)(?:\.([A-Za-z0-9_]+))?', expr)
        alias = os.path.splitext(os.path.basename(m.group(1)))[0]
        if alias in generated or alias in ("std", "js", "Page") or imports.get(alias, m.group(1)) != m.group(1):
            raise SystemExit("import alias %s clashes" % alias)
        imports[alias] = m.group(1)
        return alias + ("." + m.group(2) if m.group(2) else "")

    for n in wanted:
        expr = parents[n]
        if expr is None or expr in generated:
            continue
        parents[n] = import_alias(expr)

    # Interfaces the event dictionaries take: a hand-written one, or None when
    # no instance can exist (generated, or not implemented at all).
    def type_of(iface):
        expr = existing.get(iface)
        return import_alias(expr) if expr else None

    missing = [n for n in EVENTS if n not in generated]
    if missing:
        raise SystemExit("EVENTS has interfaces that aren't generated: %s" % ", ".join(missing))
    events = {}
    for n in wanted:
        if n not in EVENTS:
            continue
        chain = []
        parent = interfaces[n]["parent"]
        if parent != "Event":
            if parent not in EVENTS:
                raise SystemExit("%s: parent %s is not in EVENTS" % (n, parent))
            chain.append((parent + "Init", "event._proto", [parse_member(m) for m in EVENTS[parent]]))
        own = [parse_member(m) for m in EVENTS[n] or []]
        chain.append((n + "Init", "event", own))
        all_members = [m for _, _, ms in chain for m in ms]
        fields = [(m, member_zig(m, type_of)[0]) for m in own]
        events[n] = {
            "type_only": EVENTS[n] is None,
            "required": any(m["required"] for m in all_members),
            "own": {m["name"]: m for m in own},
            "fields": fields,
            "groups": [(d, t, [(m, member_zig(m, type_of)[1]) for m in ms]) for d, t, ms in chain],
            "children": [c for c in wanted if c in EVENTS and interfaces[c]["parent"] == n],
            "holds_values": any(f.startswith("?js.Value.Global") for _, f in fields),
            "constructible": constructible(all_members, type_of),
        }
    if events:
        imports["InitDictionary"] = "event/InitDictionary.zig"
    needs_std = any("std.math" in f for e in events.values() for _, f in e["fields"])
    needs_page = any(e["holds_values"] for e in events.values())

    out = [
        "// GENERATED by build_tools/gen_interfaces.py from a capture of Chrome's window",
        "// globals (build_tools/chrome_globals.json). Do not edit.",
        "",
        "// Interfaces that Chrome exposes on window and no hand-written file defines.",
        "// No instance of most of them can exist: V8's receiver check throws before",
        "// any of their member callbacks runs. The events page script can construct",
        "// read their init dictionary as Chrome does and keep what it held.",
        "",
    ] + (['const std = @import("std");'] if needs_std else []) + [
        'const js = @import("../js/js.zig");',
    ] + (['const Page = @import("../Page.zig");'] if needs_page else []) + [
        "",
    ] + ['const %s = @import("%s");' % (a, imports[a]) for a in sorted(imports, key=lambda a: imports[a])] + [
        "",
        "pub fn registerTypes() []const type {",
        "    return &.{",
    ]
    for n in wanted:
        out.append("        %s," % n)
    out.append("    };")
    out.append("}")
    out.append("")

    zig_string_list(out, "window_globals", head, [
        "Chrome's own properties of window from console on, up to the ones V8 adds",
        "to each new context (Temporal, WebAssembly). Snapshot.zig lays the window",
        "global out in this order.",
    ])
    zig_string_list(out, "late_window_globals", tail, [
        "The ones Chrome installs after V8 has added Temporal and WebAssembly to a",
        "new context. Context.zig moves them after those, in this order.",
    ])

    out.append("// Web IDL namespaces that hold only constants.")
    out.append("pub const ConstantNamespace = struct {")
    out.append("    name: []const u8,")
    out.append("    constants: []const Constant,")
    out.append("")
    out.append("    pub const Constant = struct { []const u8, u32 };")
    out.append("};")
    out.append("")
    out.append("pub const constant_namespaces = [_]ConstantNamespace{")
    for ns in [n for n in order if n in CONSTANT_NAMESPACES]:
        consts = ", ".join('.{ "%s", %d }' % c for c in CONSTANT_NAMESPACES[ns])
        out.append('    .{ .name = "%s", .constants = &.{ %s } },' % (ns, consts))
    out.append("};")
    out.append("")

    for n in wanted:
        emit_interface(out, n, interfaces[n], parents[n], alias_of.get(n), events.get(n))

    with open(OUT, "w") as f:
        f.write("\n".join(out).rstrip("\n") + "\n")
    subprocess.run(["zig", "fmt", OUT], check=True, stdout=subprocess.DEVNULL)
    write_event_types(sorted(n for n in events if interfaces[n]["parent"] == "Event"))
    print("generated %d interfaces into %s, %d of them events (%d constructible)" % (
        len(wanted), os.path.relpath(OUT, ROOT), len(events), sum(e["constructible"] for e in events.values())))


EVENT_TYPES_MARKER = "    // Generated by build_tools/gen_interfaces.py, up to the end of the union.\n"


# The generated events' variants of Event.Type, after the marker in Event.zig.
def write_event_types(names):
    src = open(EVENT_ZIG).read()
    start = src.index(EVENT_TYPES_MARKER) + len(EVENT_TYPES_MARKER)
    end = src.index("};\n", start)
    lines = "".join('    %s: *@import("generated_interfaces.zig").%s,\n' % (snake(n), n) for n in names)
    with open(EVENT_ZIG, "w") as f:
        f.write(src[:start] + lines + src[end:])


if __name__ == "__main__":
    main()
